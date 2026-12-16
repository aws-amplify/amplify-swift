//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundationBridge
import AWSS3
import Foundation
import SmithyHTTPAPI

/// What a client takes from its environment. Tests inject their own.
struct ClientDependencies: Sendable {
    /// The per-process registry the client registers its context in.
    var registry: CoordinatorRegistry
    /// Where transfer stores are kept; `nil` means `TransferStoreLocation.defaultBaseDirectory`: Application Support,
    /// or Caches on tvOS.
    /// Nothing is written there until a scope's first transfer, `listTransfers` call or background event.
    var baseDirectory: URL?
    /// The HTTP engine SDK clients start from; `nil` means the SDK's default.
    var baseHTTPClientEngine: (any HTTPClient)?
    /// Builds the base SDK configuration from the credentials, the region and the engine.
    var makeConfiguration: @Sendable (FoundationToSDKCredentialsAdapter, String, (any HTTPClient)?) throws
        -> S3Client.S3ClientConfig
    /// Answers every SDK client call in place of the SDK clients; `nil` means the SDK clients. Presigns sign with the
    /// SDK configuration, so they never reach it.
    var serviceClientOverride: ServiceClientCache.Override?

    static let live = ClientDependencies(
        registry: .shared,
        baseDirectory: nil,
        baseHTTPClientEngine: nil,
        makeConfiguration: { try S3ClientFactory.makeConfiguration(credentials: $0, region: $1, engine: $2) },
        serviceClientOverride: nil
    )
}
