//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

extension AmplifyS3Client {
    /// `handleBackgroundEvents(identifier:)` with `dependencies`; tests give `lookup` in place of the store lookup,
    /// which waits out a lock on the store for longer than `bucketInfo(forBackgroundSessionIdentifier:)` does, and the
    /// platform's kind of session (§5.10).
    ///
    /// 1. An identifier that isn't this client's prefix followed by 16 lowercase hex characters is another's,
    ///    `.unrecognized` at once, with no lookup; so is every identifier where transfers run on a default session, as
    ///    on macOS and visionOS, which gets no such events.
    /// 2. The call's bound counts from here, before the lookup, on the clock of the dependencies, which the scope's
    ///    coordinator shares. `lookup` gives the scope the identifier names: the registry's, with no file read, if a
    ///    coordinator or a live client context has it, else its store's. None, for a scope the registry doesn't have
    ///    whose store is missing or can't be read now, gives `.deferred`: the identifier is a client's, whose events
    ///    wait for a later call.
    /// 3. The call leases the scope's coordinator for its whole wait: the live one, or a new one no client is bound to.
    ///    It binds no context itself: the coordinator's transfers take a registered client's, at once or once one
    ///    registers.
    /// 4. The coordinator reattaches, creating the store if it is missing, and opens its session, then waits for the
    ///    end of the session's events and the work they started, all within the bound, and flushes its writer. A store
    ///    it couldn't read is read again; one whose records it still can't reach opens no session and gives
    ///    `.deferred`, unless the session is open or opening already, as does a session that can't open. See
    ///    `TransferCoordinator.handleBackgroundEvents(startedAt:)`.
    /// 5. The lease goes, so a coordinator nothing else holds drains.
    static func handleBackgroundEvents(
        identifier: String,
        dependencies: ClientDependencies,
        lookup: @Sendable (String, ClientDependencies) async -> TransferScope? = TransferStoreLookup.backgroundEventsScope,
        usesBackgroundSession: Bool = TransferSessionConfiguration.usesBackgroundSession
    ) async -> S3BackgroundEventsResult {
        guard usesBackgroundSession, TransferStoreLookup.hash16(of: identifier) != nil else {
            return .unrecognized
        }
        let start = dependencies.clock.now()
        guard let scope = await lookup(identifier, dependencies) else {
            AmplifyLogging.logger(for: "AmplifyS3Client").debug(
                "A background session's events are not handled: its identifier names no bucket of this process's clients or transfers, "
                    + "nor a transfer store that can be read now."
            )
            return .deferred
        }
        let registry = dependencies.registry
        let environment = CoordinatorEnvironment(dependencies)
        let lease = registry.lease(scope) { predecessor in
            TransferCoordinator(scope: scope, environment: environment, predecessor: predecessor, registry: registry)
        }
        defer { lease.release() }
        return await lease.coordinator.handleBackgroundEvents(startedAt: start)
    }
}
