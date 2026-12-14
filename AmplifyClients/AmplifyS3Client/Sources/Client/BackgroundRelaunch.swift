//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

extension AmplifyS3Client {
    /// `handleBackgroundEvents(identifier:)` with `dependencies`; tests give `lookup` in place of the store lookup, and
    /// the platform's kind of session (§5.10).
    ///
    /// 1. An identifier without this client's prefix is another's, `false` at once, V2's answer; so is every identifier
    ///    where transfers run on a default session, as on macOS and visionOS, which gets no such events.
    /// 2. `lookup` gives the scope the identifier names: the registry's, with no file read, if a coordinator or a live
    ///    client context has it, else its store's. None, for a malformed identifier, or a scope the registry doesn't
    ///    have whose store is missing or can't be read now, gives `false`.
    /// 3. The call leases the scope's coordinator for its whole wait: the live one, or a new one no client is bound to.
    ///    It binds no context itself: the coordinator's transfers take a registered client's, at once or once one
    ///    registers.
    /// 4. The coordinator reattaches, creating the store if it is missing, opens its session, waits, bounded, for the
    ///    end of the session's events and the work they started, and flushes its writer; a store whose records it can't
    ///    reach opens no session and gives `false`, unless the session is open or opening already. See
    ///    `TransferCoordinator.handleBackgroundEvents()`.
    /// 5. The lease goes, so a coordinator nothing else holds drains.
    static func handleBackgroundEvents(
        identifier: String,
        dependencies: ClientDependencies,
        lookup: @Sendable (String, ClientDependencies) async -> TransferScope? = TransferStoreLookup.scope,
        usesBackgroundSession: Bool = TransferSessionConfiguration.usesBackgroundSession
    ) async -> Bool {
        guard isBackgroundSessionIdentifier(identifier), usesBackgroundSession else {
            return false
        }
        guard let scope = await lookup(identifier, dependencies) else {
            AmplifyLogging.logger(for: "AmplifyS3Client").debug(
                "A background session's events are not handled: its identifier names no bucket of this process's clients or transfers, "
                    + "nor a transfer store that can be read now."
            )
            return false
        }
        let registry = dependencies.registry
        let environment = CoordinatorEnvironment(dependencies)
        let lease = registry.lease(scope) { predecessor in
            TransferCoordinator(scope: scope, environment: environment, predecessor: predecessor, registry: registry)
        }
        defer { lease.release() }
        return await lease.coordinator.handleBackgroundEvents()
    }
}
