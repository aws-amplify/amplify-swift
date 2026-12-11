//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import SmithyRetriesAPI
import XCTest

final class AmplifyS3ClientConfigureClientTests: XCTestCase {

    /// `configureClient` runs once, after the region, signing region and credentials are set.
    ///
    /// - Given: a `configureClient` that records what it sees
    /// - When:
    ///    - the client is created, and builds a client for another region
    /// - Then:
    ///    - the closure ran once and saw the configured region as both region and signing region, and Amplify's
    ///      credentials resolver
    ///
    func testItRunsOnceWithTheRegionAndCredentialsSet() throws {
        var runs = 0
        var region: String?
        var signingRegion: String?
        var resolverIsAmplifys = false
        let options = AmplifyS3ClientOptions(configureClient: { configuration in
            runs += 1
            region = configuration.region
            signingRegion = configuration.signingRegion
            resolverIsAmplifys = configuration.awsCredentialIdentityResolver is FoundationToSDKCredentialsAdapter
        })
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-west-1", bucket: "my-app-bucket"),
            options: options
        )
        _ = client.core.context.clients.client(for: ServiceClientCache.Key(region: "us-west-2", accelerate: false))

        XCTAssertEqual(runs, 1)
        XCTAssertEqual(region, "eu-west-1")
        XCTAssertEqual(signingRegion, "eu-west-1")
        XCTAssertTrue(resolverIsAmplifys)
    }

    /// `configureClient`'s changes win, and the clients for other regions keep them.
    ///
    /// - Given: a `configureClient` that sets its own credentials, path-style addressing and an HTTP engine
    /// - When:
    ///    - `s3Client` and the client for another region each send a HeadObject
    /// - Then:
    ///    - both requests are signed with the closure's credentials and use path-style addresses, each in its own
    ///      region, and both carry Amplify's tokens once, so the closure's engine was wrapped after it ran
    ///
    func testItsChangesWinAndCopiesKeepThem() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let options = AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.awsCredentialIdentityResolver = FoundationToSDKCredentialsAdapter(
                provider: TestCredentialsProvider(accessKeyId: "AKIDOVERRIDE")
            )
            configuration.forcePathStyle = true
            configuration.httpClientEngine = engine
        })
        let client = try AmplifyS3Client.test(options: options, dependencies: .test(engine: nil))
        let copy = try XCTUnwrap(
            client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
        )
        XCTAssertTrue(client.s3Client.config.httpClientEngine is UserAgentClientEngine)
        XCTAssertEqual(copy.config.forcePathStyle, true)
        XCTAssertEqual(copy.config.region, "eu-west-1")
        XCTAssertEqual(copy.config.signingRegion, "eu-west-1")

        _ = try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        _ = try await copy.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.host), ["s3.us-east-1.amazonaws.com", "s3.eu-west-1.amazonaws.com"])
        XCTAssertEqual(requests.map(\.path), ["/my-app-bucket/a.txt", "/my-app-bucket/a.txt"])
        for (request, region) in zip(requests, ["us-east-1", "eu-west-1"]) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("Credential=AKIDOVERRIDE/"), authorization)
            XCTAssertTrue(authorization.contains("/\(region)/s3/aws4_request"), authorization)
            assertAmplifyTokensOnce(request.headers.value(for: "User-Agent"))
        }
    }

    /// `configureClient` must not change the region or turn on acceleration.
    ///
    /// - Given: closures that set another region, clear the region, or turn on acceleration, and one that turns it off
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - the first three throw `.validation` pointing at the client's own setting, and the last succeeds
    ///
    func testItMustNotChangeTheRegionOrAcceleration() {
        let changes: [(AmplifyS3ClientSDKConfigurationProvider, String, String)] = [
            (
                { $0.region = "eu-west-1" },
                "configureClient changed the region from \"us-east-1\" to \"eu-west-1\".",
                "Set AmplifyS3ClientConfiguration.region instead."
            ),
            (
                { $0.region = nil },
                "configureClient changed the region from \"us-east-1\" to \"nil\".",
                "Set AmplifyS3ClientConfiguration.region instead."
            ),
            (
                { $0.accelerate = true },
                "configureClient turned on S3 Transfer Acceleration.",
                "Set AmplifyS3ClientOptions.useAccelerateEndpoint to accelerate uploads, downloads and URLs. For an "
                    + "accelerated S3Client, create one from a copy of s3Client.config with accelerate set to true."
            )
        ]
        for (change, description, suggestion) in changes {
            XCTAssertThrowsError(try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: change))) { error in
                assertValidation(error, description, suggestion: suggestion)
            }
        }
        XCTAssertNoThrow(try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { $0.accelerate = false })))
    }

    /// Retries change through `retryStrategyOptions`, not through `maxAttempts`.
    ///
    /// - Given: one `configureClient` that raises `maxAttempts`, and one that sets `retryStrategyOptions`
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - `maxAttempts` leaves the retries as they were, and `retryStrategyOptions` changes them, as the
    ///      `configureClient` documentation says
    ///
    func testRetriesChangeOnlyThroughRetryStrategyOptions() throws {
        let baseline = try AmplifyS3Client.test().s3Client.config.retryStrategyOptions.maxRetriesBase
        let throughMaxAttempts = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { $0.maxAttempts = baseline + 5 })
        )
        let throughOptions = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.retryStrategyOptions = RetryStrategyOptions(
                backoffStrategy: configuration.retryStrategyOptions.backoffStrategy,
                maxRetriesBase: baseline + 7
            )
        }))
        XCTAssertEqual(throughMaxAttempts.s3Client.config.retryStrategyOptions.maxRetriesBase, baseline)
        XCTAssertEqual(throughOptions.s3Client.config.retryStrategyOptions.maxRetriesBase, baseline + 7)
    }
}
