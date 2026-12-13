//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AmplifyFoundationBridge
@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSCognitoAuthPlugin
import AWSPluginsCore
import Foundation
import InternalAmplifyCredentials

/// The V2 storage suites' Gen1 backend: its bucket and region, and the guest's Cognito credentials and identity ID.
struct S3IntegrationEnvironment: Sendable {
    /// Copied into `testconfiguration/` by the build; the name has no `.json`.
    static let configurationResource = "AWSS3StoragePluginTests-amplifyconfiguration"

    let clientConfiguration: AmplifyS3ClientConfiguration
    let credentialsProvider: SDKToFoundationCredentialsAdapter
    /// The guest's identity ID. Guests can only reach `public/`, so a path must put it under `makePrefix()`.
    let identityIdProvider: AmplifyS3ClientIdentityIdProvider
    /// A customer-managed KMS key on which the test role has `kms:GenerateDataKey` and `kms:Decrypt`, which a multipart
    /// upload with the key needs. Only backend (a) has one, so the Gen1 backend's is `nil`, and the tests that need it
    /// skip.
    let customerManagedKeyId: String?

    /// Configures Amplify once per process; later calls return the same environment, or throw the same error.
    static func shared() throws -> S3IntegrationEnvironment {
        try loaded.get()
    }

    /// A prefix no other test or run uses, in the guest-accessible `public/` area.
    static func makePrefix() -> String {
        "public/s3-client-integ/\(UUID().uuidString)/"
    }

    private static let loaded = Result { try load() }

    private static func load() throws -> S3IntegrationEnvironment {
        let file = try Gen1Configuration.load(configurationResource)
        try Amplify.add(plugin: AWSCognitoAuthPlugin())
        // Auth only: the storage section is for the V2 plugin, which this app does not add.
        try Amplify.configure(AmplifyConfiguration(auth: file.auth))
        let storage = file.storage.plugins.awsS3StoragePlugin
        return S3IntegrationEnvironment(
            clientConfiguration: AmplifyS3ClientConfiguration(region: storage.region, bucket: storage.bucket),
            credentialsProvider: SDKToFoundationCredentialsAdapter(
                resolver: AWSAuthService().getCredentialIdentityResolver()
            ),
            identityIdProvider: { try await guestIdentityId() },
            customerManagedKeyId: nil
        )
    }

    /// The identity ID of the Cognito plugin's session, which is a guest's: the harness never signs in.
    private static func guestIdentityId() async throws -> String {
        guard let session = try await Amplify.Auth.fetchAuthSession() as? AuthCognitoIdentityProvider else {
            throw S3IntegrationError.noCognitoSession
        }
        return try session.getIdentityId().get()
    }
}

/// The parts of a Gen1 `amplifyconfiguration.json` the suites read.
private struct Gen1Configuration: Decodable {
    struct Storage: Decodable {
        struct Plugins: Decodable {
            let awsS3StoragePlugin: S3Plugin
        }

        struct S3Plugin: Decodable {
            let bucket: String
            let region: String
        }

        let plugins: Plugins
    }

    let auth: AuthCategoryConfiguration
    let storage: Storage

    static func load(_ resource: String) throws -> Gen1Configuration {
        guard let url = Bundle(for: BundleToken.self).url(
            forResource: resource,
            withExtension: "json",
            subdirectory: "testconfiguration"
        ) else {
            throw S3IntegrationError.missingConfiguration("testconfiguration/\(resource).json")
        }
        return try JSONDecoder().decode(Gen1Configuration.self, from: Data(contentsOf: url))
    }
}

/// A harness failure. It names a missing file, never its contents.
enum S3IntegrationError: Error, CustomStringConvertible {
    case missingConfiguration(String)
    case noCognitoSession

    var description: String {
        switch self {
        case .missingConfiguration(let file):
            "\(file) is not in the test bundle; see S3ClientHostApp/README.md."
        case .noCognitoSession:
            "Amplify.Auth.fetchAuthSession() did not return a Cognito session."
        }
    }
}

private final class BundleToken {}
