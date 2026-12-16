//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// One lease of a scope's coordinator. While any lease of the scope is held its coordinator can't drain; the last
/// release lets it. A lease releases itself when it deinitializes, and that only takes the registry's lock.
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

    deinit {
        registry.release(scope, leaseID: id)
    }
}
