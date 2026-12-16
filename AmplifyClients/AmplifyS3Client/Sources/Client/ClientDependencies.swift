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
    /// The per-process registry the client registers its context in and leases its coordinators from.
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
    /// Runs transfer tasks: `LiveTransport`, on URLSession. A coordinator uses the transport of the client whose lease
    /// built it.
    var transport: any TransferTransport
    /// The clock transfers are scheduled by.
    var clock: any TransferClock
    /// A random value in `0 ..< 1`, for retry backoff jitter.
    var random: @Sendable () -> Double
    /// Builds a scope's transfer store in a base directory; it opens nothing until its first call.
    var makeStore: @Sendable (TransferScope, URL) -> any TransferStore
    /// The process's main bundle: in an app extension, transfers fail without opening a session.
    var bundle: BundleFacts
    /// How a download's move reads and sets protection classes: the file system's, unless a test gives its own.
    var fileProtection = DownloadDestination.ProtectionClasses.system

    static let live = ClientDependencies(
        registry: .shared,
        baseDirectory: nil,
        baseHTTPClientEngine: nil,
        makeConfiguration: { try S3ClientFactory.makeConfiguration(credentials: $0, region: $1, engine: $2) },
        serviceClientOverride: nil,
        transport: LiveTransport(),
        clock: LiveTransferClock(),
        random: { Double.random(in: 0 ..< 1) },
        makeStore: { SQLiteTransferStore(scope: $0, baseDirectory: $1) },
        bundle: .main
    )
}
