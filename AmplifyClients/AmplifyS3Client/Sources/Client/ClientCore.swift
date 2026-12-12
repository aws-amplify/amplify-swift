//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The state behind one `AmplifyS3Client`.
final class ClientCore: Sendable {
    let context: ServiceContext
    let lifecycle: ClientLifecycle

    init(context: ServiceContext, lifecycle: ClientLifecycle) {
        self.context = context
        self.lifecycle = lifecycle
    }

    /// Runs `body` with `scope`'s coordinator, leasing it on this client's first use of the scope; see
    /// `ClientLifecycle.withCoordinator`. The transfer APIs submit through it.
    func withCoordinator<Value>(for scope: TransferScope, _ body: (TransferCoordinator) -> Value) -> Value {
        lifecycle.withCoordinator(for: scope, context: context, body)
    }
}

/// What one client's operations and transfers work with: its settings, SDK clients and identity ID provider.
final class ServiceContext: Sendable {
    let settings: ClientSettings
    let clients: ServiceClientCache
    let identityIdProvider: AmplifyS3ClientIdentityIdProvider?

    init(settings: ClientSettings, clients: ServiceClientCache, identityIdProvider: AmplifyS3ClientIdentityIdProvider?) {
        self.settings = settings
        self.clients = clients
        self.identityIdProvider = identityIdProvider
    }
}
