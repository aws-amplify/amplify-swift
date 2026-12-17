//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Whether a client is open, and its leases of the coordinators of the scopes it transfers in. It leases a scope on the
/// client's first transfer there, and holds the lease until `close()`, or until the client is released.
///
/// It is lock-guarded rather than an actor because its callers can't await: the transfer APIs lease and submit under
/// its lock and return their `S3Operation` synchronously, and a released client lets go of its leases in `deinit`. The
/// registry is lock-guarded for the same reason.
///
/// - `close()` marks the client closed and takes its leases under the lock, then releases them outside it, in one
///   teardown task that every call waits for. From then on the client leases nothing.
/// - A client released without `close()` releases its leases as it deinitializes: each lease releases itself, which
///   only takes the registry's lock. Nothing is unregistered: the registry holds the client's context weakly.
///
/// - Note: `@unchecked Sendable`: `leases` and `teardown` are only touched while holding `lock`.
final class ClientLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [TransferScope: CoordinatorLease] = [:]
    /// Set by the first `close()`: the task that releases the leases. The client is closed once it is set.
    private var teardown: Task<Void, Never>?
    private let registry: CoordinatorRegistry
    private let environment: CoordinatorEnvironment
    private let willRelease: (@Sendable () async -> Void)?

    /// - Parameter willRelease: Runs in the teardown task before it releases the leases; tests hold the teardown there.
    init(
        registry: CoordinatorRegistry,
        environment: CoordinatorEnvironment,
        willRelease: (@Sendable () async -> Void)? = nil
    ) {
        self.registry = registry
        self.environment = environment
        self.willRelease = willRelease
    }

    /// What every API fails with after `close()`.
    static let closedClient = S3Error.configuration(
        "This AmplifyS3Client is closed.",
        "Create a new AmplifyS3Client, and use it instead of this one."
    )

    /// Whether `close()` has been called.
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return teardown != nil
    }

    /// - Throws: `closedClient` once `close()` has been called.
    func checkOpen() throws {
        if isClosed {
            throw Self.closedClient
        }
    }

    /// Runs `body` with `scope`'s coordinator under this lifecycle's lock, after leasing the scope if this client holds
    /// no lease of it; a new lease binds `context` to the coordinator first. Once the client is closed it leases
    /// nothing, runs nothing and returns `nil`.
    ///
    /// The transfer APIs yield `.submit` in `body`, so neither a release nor `close()` can come between the lease and
    /// the submit: the submit reaches the coordinator before the drain any release sends. So `body` must only build
    /// values and yield. The lock order is this lock, then the registry's.
    func withCoordinator<Value>(
        for scope: TransferScope,
        context: ServiceContext,
        _ body: (TransferCoordinator) -> Value
    ) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard teardown == nil else {
            return nil
        }
        if let lease = leases[scope] {
            return body(lease.coordinator)
        }
        let registry = registry
        let environment = environment
        let lease = registry.lease(scope) { predecessor in
            TransferCoordinator(scope: scope, environment: environment, predecessor: predecessor, registry: registry)
        }
        leases[scope] = lease
        lease.coordinator.inbox.yield(.bind(context))
        return body(lease.coordinator)
    }

    /// Closes the client, and returns once its leases are released. Concurrent calls share one teardown; a call after
    /// it has finished returns at once. It waits for no transfer and no coordinator: a scope's last release sends its
    /// coordinator `.drain`, and the coordinator drains once nothing keeps it (`drainIfIdle`).
    func close() async {
        await closing().value
    }

    /// The teardown task, which the first call starts after it marks the client closed and takes its leases.
    private func closing() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let teardown {
            return teardown
        }
        let released = Array(leases.values)
        leases = [:]
        // The task releases them, so they're released outside this lock.
        let willRelease = willRelease
        let teardown = Task {
            await willRelease?()
            for lease in released {
                lease.release()
            }
        }
        self.teardown = teardown
        return teardown
    }

    /// The scopes this client holds a lease of.
    var leasedScopes: Set<TransferScope> {
        lock.lock()
        defer { lock.unlock() }
        return Set(leases.keys)
    }
}
