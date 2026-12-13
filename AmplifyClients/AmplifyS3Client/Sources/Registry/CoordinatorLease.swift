//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// One lease of a scope's coordinator. While any lease of the scope is held its coordinator can't drain; the last
/// release lets it. A lease is released by `release()`, or else as it deinitializes; either only takes the registry's
/// lock, and a second release does nothing.
final class CoordinatorLease: Sendable {
    let scope: TransferScope
    let id: UInt64
    let coordinator: TransferCoordinator
    private let registry: CoordinatorRegistry

    init(scope: TransferScope, id: UInt64, coordinator: TransferCoordinator, registry: CoordinatorRegistry) {
        self.scope = scope
        self.id = id
        self.coordinator = coordinator
        self.registry = registry
    }

    /// Ends the lease now, as `close()` does; its `deinit` then does nothing.
    func release() {
        registry.release(scope, leaseID: id)
    }

    deinit {
        release()
    }
}
