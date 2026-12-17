//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import Foundation
import SmithyHTTPAPI
import SmithyRetries
import SmithyRetriesAPI
import XCTest

/// Static credentials for tests.
struct TestCredentials: AWSCredentials {
    let accessKeyId: String
    let secretAccessKey = "secret"
}

/// Resolves `TestCredentials` with its access key ID.
struct TestCredentialsProvider: AWSCredentialsProvider {
    var accessKeyId = "AKIDEXAMPLE"

    func resolve() async throws -> AWSCredentials {
        TestCredentials(accessKeyId: accessKeyId)
    }
}

/// An error a test makes a dependency throw.
struct FixtureError: Error {}

extension ClientDependencies {
    /// A fresh registry, a base directory no other test uses, an engine that answers every request with
    /// `CapturingHTTPClient.Stop`, and an SDK configuration that ignores the developer's AWS config files and
    /// environment, so nothing reaches the network, Application Support or another test. Transfers run on a fake
    /// transport and a manual clock, with in-memory stores and a jitter of one half, in an app's bundle.
    static func test(
        registry: CoordinatorRegistry = CoordinatorRegistry(),
        baseDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        engine: (any HTTPClient)? = CapturingHTTPClient(),
        serviceClientOverride: ServiceClientCache.Override? = nil,
        transport: any TransferTransport = FakeTransport(),
        clock: any TransferClock = ManualTransferClock(),
        random: @escaping @Sendable () -> Double = { 0.5 },
        makeStore: @escaping @Sendable (TransferScope, URL) -> any TransferStore = { _, _ in InMemoryTransferStore() },
        bundle: BundleFacts = .app,
        fileProtection: DownloadDestination.ProtectionClasses = .system
    ) -> ClientDependencies {
        var dependencies = ClientDependencies.live
        dependencies.registry = registry
        dependencies.baseDirectory = baseDirectory
        dependencies.baseHTTPClientEngine = engine
        dependencies.makeConfiguration = makeHermeticConfiguration
        dependencies.serviceClientOverride = serviceClientOverride
        dependencies.transport = transport
        dependencies.clock = clock
        dependencies.random = random
        dependencies.makeStore = makeStore
        dependencies.bundle = bundle
        dependencies.fileProtection = fileProtection
        return dependencies
    }

    /// The live configuration, with every value the SDK would otherwise read from the shared AWS files or the
    /// environment given explicitly. The SDK still opens those files on each request, as it looks for an endpoint,
    /// though it uses none of their values, so an `AWS_CONFIG_FILE` or `AWS_SHARED_CREDENTIALS_FILE` set to an empty
    /// path fails every request.
    static func makeHermeticConfiguration(
        credentials: FoundationToSDKCredentialsAdapter,
        region: String,
        engine: (any HTTPClient)?
    ) throws -> S3Client.S3ClientConfig {
        try S3Client.S3ClientConfig(
            appID: "",
            awsCredentialIdentityResolver: credentials,
            awsRetryMode: .standard,
            requestChecksumCalculation: .whenSupported,
            responseChecksumValidation: .whenSupported,
            ignoreConfiguredEndpointURLs: true,
            region: region,
            signingRegion: region,
            disableS3ExpressSessionAuth: true,
            retryStrategyOptions: RetryStrategyOptions(backoffStrategy: ExponentialBackoffStrategy(), maxRetriesBase: 2),
            httpClientEngine: engine
        )
    }
}

extension AmplifyS3ClientConfiguration {
    /// `my-app-bucket` in `us-east-1`.
    static let test = AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket")
}

extension AmplifyS3Client {
    /// A client built through the designated initializer, with `TestCredentialsProvider` unless told otherwise.
    static func test(
        configuration: AmplifyS3ClientConfiguration = .test,
        options: AmplifyS3ClientOptions = AmplifyS3ClientOptions(),
        dependencies: ClientDependencies = .test(),
        credentialsProvider: any AWSCredentialsProvider = TestCredentialsProvider()
    ) throws -> AmplifyS3Client {
        try AmplifyS3Client(
            credentialsProvider: credentialsProvider,
            clientConfiguration: configuration,
            options: options,
            dependencies: dependencies
        )
    }
}

/// The user-agent tokens Amplify appends to every SDK request.
enum AmplifyUserAgent {
    static let library = "lib/\(AmplifyMetadata.platformName)#\(AmplifyMetadata.version)"
    static let client = "md/amplify-s3#\(AmplifyMetadata.version)"
}

/// Fails unless `userAgent` ends with Amplify's library and client tokens, each present exactly once.
/// The host app's `AmplifyS3ClientSmokeTests.swift` has a copy; change both together.
func assertAmplifyTokensOnce(_ userAgent: String?, file: StaticString = #filePath, line: UInt = #line) {
    guard let userAgent else {
        return XCTFail("The request has no User-Agent", file: file, line: line)
    }
    let tokens = userAgent.split(separator: " ").map(String.init)
    XCTAssertEqual(Array(tokens.suffix(2)), [AmplifyUserAgent.library, AmplifyUserAgent.client], file: file, line: line)
    XCTAssertEqual(tokens.count(where: { $0 == AmplifyUserAgent.library }), 1, file: file, line: line)
    XCTAssertEqual(tokens.count(where: { $0 == AmplifyUserAgent.client }), 1, file: file, line: line)
}

/// Fails unless `error` is `S3Error.validation` with `description`, and `suggestion` if one is given.
func assertValidation(
    _ error: Error,
    _ description: String,
    suggestion: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .validation(let actualDescription, let actualSuggestion, _) = error as? S3Error else {
        return XCTFail("Unexpected error: \(error)", file: file, line: line)
    }
    XCTAssertEqual(actualDescription, description, file: file, line: line)
    if let suggestion {
        XCTAssertEqual(actualSuggestion, suggestion, file: file, line: line)
    }
}

/// A new empty directory, removed when the test ends.
func makeTemporaryDirectory(for test: XCTestCase) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory
}

extension TransferScope {
    /// The scope of a client with no `cacheIdentifier`. Tests only: sources name the identifier in every scope.
    init(bucket: String, region: String) {
        self.init(bucket: bucket, region: region, cacheIdentifier: nil)
    }
}

/// Sets each variable, or unsets it if its value is `nil`, until `test` ends, when each gets its previous value back.
func setEnvironment(_ variables: [String: String?], for test: XCTestCase) {
    for (name, value) in variables {
        let previous = ProcessInfo.processInfo.environment[name]
        if let value {
            setenv(name, value, 1)
        } else {
            unsetenv(name)
        }
        test.addTeardownBlock {
            if let previous {
                setenv(name, previous, 1)
            } else {
                unsetenv(name)
            }
        }
    }
}

/// Until `test` ends, hides the machine's AWS settings, which the live SDK configuration reads: every `AWS_`
/// environment variable is unset, and the shared config and credentials files are at a path that doesn't exist.
func hideTheMachinesAWSSettings(for test: XCTestCase) {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    var variables: [String: String?] = [:]
    for name in ProcessInfo.processInfo.environment.keys where name.hasPrefix("AWS_") {
        variables[name] = .some(nil)
    }
    variables["AWS_CONFIG_FILE"] = missing
    variables["AWS_SHARED_CREDENTIALS_FILE"] = missing
    setEnvironment(variables, for: test)
}
