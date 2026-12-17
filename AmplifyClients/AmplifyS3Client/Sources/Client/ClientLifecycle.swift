//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Whether a client is open, and its leases of the coordinators of the scopes it transfers in. It leases a scope on the
/// client's first transfer or `listTransfers` there, and holds the lease until `close()`, or until the client is
/// released.
///
/// It is lock-guarded rather than an actor because its callers can't await: the transfer APIs lease and submit under
/// its lock and return their `S3Operation` synchronously, and a released client lets go of its leases in `deinit`. The
/// registry is lock-guarded for the same reason.
///
/// - `close()` marks the client and its context closed and takes its leases under the lock, then releases them outside
///   it, in one teardown task that every call waits for. From then on the client leases nothing.
/// - A client released without `close()` marks its context closed and releases its leases as it deinitializes: the
///   mark takes only the context's lock, and each lease releases itself, which only takes the registry's. Nothing is
///   unregistered: the registry holds the client's context weakly. A transfer the client started keeps the context
///   alive (D16), so the mark keeps transfers found in a store from taking it.
///
/// - Note: `@unchecked Sendable`: `leases` and `teardown` are only touched while holding `lock`.
final class ClientLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [TransferScope: CoordinatorLease] = [:]
    /// Set by the first `close()`: the task that releases the leases. The client is closed once it is set.
    private var teardown: Task<Void, Never>?
    private let registry: CoordinatorRegistry
    private let environment: CoordinatorEnvironment
    /// The client's context, which each new lease binds.
    private let context: ServiceContext
    private let willRelease: (@Sendable () async -> Void)?

    /// - Parameter willRelease: Runs in the teardown task before it releases the leases; tests hold the teardown there.
    init(
        registry: CoordinatorRegistry,
        environment: CoordinatorEnvironment,
        context: ServiceContext,
        willRelease: (@Sendable () async -> Void)? = nil
    ) {
        self.registry = registry
        self.environment = environment
        self.context = context
        self.willRelease = willRelease
    }

    deinit {
        context.markClosed()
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
    /// no lease of it; a new lease binds the client's context to the coordinator first. Once the client is closed it
    /// leases nothing, runs nothing and returns `nil`.
    ///
    /// The transfer APIs yield `.submit` in `body`, so neither a release nor `close()` can come between the lease and
    /// the submit: the submit reaches the coordinator before the drain any release sends. So `body` must only build
    /// values and yield. The lock order is this lock, then the registry's.
    func withCoordinator<Value>(for scope: TransferScope, _ body: (TransferCoordinator) -> Value) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard teardown == nil else {
            return nil
        }
        return body(leasedCoordinator(for: scope))
    }

    /// A lease of `scope`'s coordinator of the call's own, taken under this lifecycle's lock after the client's own
    /// lease, as `withCoordinator` takes it; `nil`, with nothing leased, once the client is closed. The call holds it
    /// until it returns, so a `close()` meanwhile, which releases the client's lease, can't let the coordinator drain
    /// under it (§5.4).
    func leaseForCall(_ scope: TransferScope) -> CoordinatorLease? {
        lock.lock()
        defer { lock.unlock() }
        guard teardown == nil else {
            return nil
        }
        _ = leasedCoordinator(for: scope)
        // The client's lease keeps the entry live, so this one is of the same coordinator.
        return registry.lease(scope, make: makeCoordinator(for: scope))
    }

    /// `scope`'s coordinator, leased by this client, and bound to its context, on its first use of the scope. Call it
    /// holding `lock`.
    private func leasedCoordinator(for scope: TransferScope) -> TransferCoordinator {
        if let lease = leases[scope] {
            return lease.coordinator
        }
        let lease = registry.lease(scope, make: makeCoordinator(for: scope))
        leases[scope] = lease
        lease.coordinator.inbox.yield(.bind(context))
        return lease.coordinator
    }

    /// What the registry builds `scope`'s coordinator with, a successor given its predecessor's signal.
    private func makeCoordinator(for scope: TransferScope) -> (InvalidationSignal?) -> TransferCoordinator {
        let registry = registry
        let environment = environment
        return { predecessor in
            TransferCoordinator(scope: scope, environment: environment, predecessor: predecessor, registry: registry)
        }
    }

    /// Closes the client, and returns once its leases are released. Concurrent calls share one teardown; a call after
    /// it has finished returns at once. It waits for no transfer and no coordinator: a scope's last release sends its
    /// coordinator `.drain`, and the coordinator drains once nothing keeps it (`drainIfIdle`).
    func close() async {
        await closing().value
    }

    /// The teardown task, which the first call starts after it marks the client and its context closed and takes its
    /// leases. The context stays registered and bound, weakly, while it lives, so coordinators skip it as closed for
    /// the transfers they found in their stores.
    private func closing() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let teardown {
            return teardown
        }
        context.markClosed()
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
