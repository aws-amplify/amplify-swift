//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

/// One client's SDK clients, one per region and acceleration setting, each built on first use.
///
/// The entry for the default region without acceleration is the public `s3Client`. The others copy its
/// configuration, so they share its credentials, its user-agent engine and the changes `configureClient` made.
///
/// Lock-guarded rather than an actor, so a lookup never suspends an operation; a build runs outside the lock.
final class ServiceClientCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let region: String
        let accelerate: Bool
    }

    /// Answers for every key in place of the SDK clients; tests use it to script S3.
    typealias Override = @Sendable (Key) -> any S3ServiceClient

    private let baseConfiguration: S3Client.S3ClientConfig
    private let override: Override?

    // `@unchecked Sendable`: `clients` is only touched while holding `lock`.
    private let lock = NSLock()
    private var clients: [Key: any S3ServiceClient]

    init(base: S3Client, region: String, override: Override? = nil) {
        self.baseConfiguration = base.config
        self.override = override
        self.clients = override == nil ? [Key(region: region, accelerate: false): base] : [:]
    }

    /// The client for `key`; every call for one key returns the same instance.
    func client(for key: Key) -> any S3ServiceClient {
        if let cached = withLock({ clients[key] }) {
            return cached
        }
        // Built outside the lock; if another caller stored one first, that one wins.
        let made: any S3ServiceClient = override?(key)
            ?? S3Client(config: S3ClientFactory.configuration(copying: baseConfiguration, for: key))
        return withLock {
            if let stored = clients[key] {
                return stored
            }
            clients[key] = made
            return made
        }
    }

    /// The SDK configuration of the client for `key`, built or not: a copy of the base configuration, so it keeps
    /// `configureClient`'s changes. Presigning signs with it, so an override never sees a presign.
    func configuration(for key: Key) -> S3Client.S3ClientConfig {
        S3ClientFactory.configuration(copying: baseConfiguration, for: key)
    }

    private func withLock<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
