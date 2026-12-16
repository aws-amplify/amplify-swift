//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A client's leases of the coordinators of the scopes it transfers in. It leases a scope on the client's first use of
/// it, and holds the lease until the client is released.
///
/// It is lock-guarded rather than an actor because its callers can't await: the transfer APIs lease and submit under
/// its lock and return their `S3Operation` synchronously, and a released client lets go of its leases in `deinit`. The
/// registry is lock-guarded for the same reason.
///
/// - Note: `@unchecked Sendable`: `leases` is only touched while holding `lock`.
final class ClientLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [TransferScope: CoordinatorLease] = [:]
    private let registry: CoordinatorRegistry
    private let environment: CoordinatorEnvironment

    init(registry: CoordinatorRegistry, environment: CoordinatorEnvironment) {
        self.registry = registry
        self.environment = environment
    }

    /// Runs `body` with `scope`'s coordinator under this lifecycle's lock, after leasing the scope if this client holds
    /// no lease of it; a new lease binds `context` to the coordinator first.
    ///
    /// The transfer APIs yield `.submit` in `body`, so a release can't come between the lease and the submit: the
    /// submit reaches the coordinator before the drain any release sends. So `body` must only build values and yield.
    /// The lock order is this lock, then the registry's.
    func withCoordinator<Value>(
        for scope: TransferScope,
        context: ServiceContext,
        _ body: (TransferCoordinator) -> Value
    ) -> Value {
        lock.lock()
        defer { lock.unlock() }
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

    /// The scopes this client holds a lease of.
    var leasedScopes: Set<TransferScope> {
        lock.lock()
        defer { lock.unlock() }
        return Set(leases.keys)
    }
}
