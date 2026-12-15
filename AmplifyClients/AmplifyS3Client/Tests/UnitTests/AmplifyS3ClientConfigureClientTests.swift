//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import SmithyHTTPAPI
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
    ///    - both clients' resolver is Amplify's recording one, so the closure's resolver was wrapped after it ran too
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
        XCTAssertTrue(client.s3Client.config.awsCredentialIdentityResolver is RecordingCredentialIdentityResolver)
        XCTAssertTrue(copy.config.awsCredentialIdentityResolver is RecordingCredentialIdentityResolver)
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

    /// S3 Express session auth is off by the time `configureClient` runs, whatever the environment says, and
    /// `configureClient` can turn it back on, for the base client and its copies.
    ///
    /// - Given: the machine's AWS settings hidden, `AWS_S3_DISABLE_EXPRESS_SESSION_AUTH` set to false, and the live SDK
    ///   configuration
    /// - When:
    ///    - one client is created with a `configureClient` that records the setting, and one with a `configureClient`
    ///      that sets it to false, and each builds a client for another region
    /// - Then:
    ///    - the first closure saw session auth off, and the first client and its copy keep it off
    ///    - the second client and its copy have it on
    ///
    func testSessionAuthIsOffWhenConfigureClientRunsAndItCanTurnItBackOn() throws {
        hideTheMachinesAWSSettings(for: self)
        setEnvironment(["AWS_S3_DISABLE_EXPRESS_SESSION_AUTH": "false"], for: self)
        func makeClient(_ configureClient: @escaping AmplifyS3ClientSDKConfigurationProvider) throws -> AmplifyS3Client {
            var dependencies = ClientDependencies.test()
            dependencies.makeConfiguration = ClientDependencies.live.makeConfiguration
            return try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: configureClient), dependencies: dependencies)
        }
        var seen: Bool?
        let recorded = try makeClient { seen = $0.disableS3ExpressSessionAuth }
        let turnedOn = try makeClient { $0.disableS3ExpressSessionAuth = false }

        XCTAssertEqual(seen, true)
        for (client, disabled) in [(recorded, true), (turnedOn, false)] {
            let copy = try XCTUnwrap(
                client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
            )
            XCTAssertEqual(client.s3Client.config.disableS3ExpressSessionAuth, disabled)
            XCTAssertEqual(copy.config.disableS3ExpressSessionAuth, disabled)
        }
    }

    /// `configureClient` must not change the region or the signing region, or turn on acceleration.
    ///
    /// - Given: closures that set another region or signing region, clear either, or turn on acceleration, and ones
    ///   that set the signing region to the region or turn acceleration off
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - the first five throw `.validation` pointing at the client's own setting, and the last two succeed
    ///
    func testItMustNotChangeTheRegionTheSigningRegionOrAcceleration() {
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
                { $0.signingRegion = "eu-west-1" },
                "configureClient changed the signing region from \"us-east-1\" to \"eu-west-1\".",
                "Set AmplifyS3ClientConfiguration.region instead."
            ),
            (
                { $0.signingRegion = nil },
                "configureClient changed the signing region from \"us-east-1\" to \"nil\".",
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
        XCTAssertNoThrow(try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { $0.signingRegion = "us-east-1" })))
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

    /// A failing request is retried as `retryStrategyOptions` says, whatever `maxAttempts` says.
    ///
    /// - Given: an engine that answers every request with a retryable 503, and a backoff with no delay
    /// - When:
    ///    - a client whose `configureClient` sets 2 retries in `retryStrategyOptions` and `maxAttempts` to 1 sends a
    ///      HeadObject, and so does one whose `configureClient` sets 0 retries
    /// - Then:
    ///    - the first sends 3 requests, and the second 1
    ///
    func testARequestIsRetriedAsRetryStrategyOptionsSay() async throws {
        let engine = CapturingHTTPClient(respond: { _ in
            HTTPResponse(headers: Headers(["Content-Length": "0"]), body: .noStream, statusCode: .serviceUnavailable)
        })
        func requestsSent(_ configureClient: @escaping AmplifyS3ClientSDKConfigurationProvider) async throws -> Int {
            let before = engine.requests.count
            let client = try AmplifyS3Client.test(
                options: AmplifyS3ClientOptions(configureClient: configureClient),
                dependencies: .test(engine: engine)
            )
            _ = try? await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            return engine.requests.count - before
        }
        let retried = try await requestsSent { configuration in
            configuration.retryStrategyOptions = RetryStrategyOptions(backoffStrategy: NoBackoff(), maxRetriesBase: 2)
            configuration.maxAttempts = 1
        }
        let notRetried = try await requestsSent { configuration in
            configuration.retryStrategyOptions = RetryStrategyOptions(backoffStrategy: NoBackoff(), maxRetriesBase: 0)
        }
        XCTAssertEqual(retried, 3)
        XCTAssertEqual(notRetried, 1)
    }

    /// Endpoint URLs from the environment are ignored unless `configureClient` opts back in, and its `endpoint` wins.
    ///
    /// - Given: the machine's AWS settings hidden, then `AWS_ENDPOINT_URL_S3` and `AWS_ENDPOINT_URL` set to another
    ///   host and `AWS_IGNORE_CONFIGURED_ENDPOINT_URLS` set to false, and the live SDK configuration
    /// - When:
    ///    - a client without `configureClient` sends a HeadObject through `s3Client` and through its copy for another
    ///      region, and presigns a GET with `s3Client`'s configuration
    ///    - a client whose `configureClient` sets `ignoreConfiguredEndpointURLs` to false, and one whose
    ///      `configureClient` sets `endpoint`, each send a HeadObject
    /// - Then:
    ///    - the first client's requests and URL go to S3, each in its own region
    ///    - the second client's request goes to the environment's host, and the third's to its `endpoint`
    ///
    func testEndpointURLsFromTheEnvironmentAreIgnoredUnlessTheAppOptsIn() async throws {
        hideTheMachinesAWSSettings(for: self)
        setEnvironment([
            "AWS_ENDPOINT_URL_S3": "https://configured.example.com",
            "AWS_ENDPOINT_URL": "https://configured.example.com",
            "AWS_IGNORE_CONFIGURED_ENDPOINT_URLS": "false"
        ], for: self)
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        func makeClient(_ configureClient: AmplifyS3ClientSDKConfigurationProvider? = nil) throws -> AmplifyS3Client {
            var dependencies = ClientDependencies.test(engine: engine)
            dependencies.makeConfiguration = ClientDependencies.live.makeConfiguration
            return try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: configureClient), dependencies: dependencies)
        }
        let head = HeadObjectInput(bucket: "my-app-bucket", key: "a.txt")

        let client = try makeClient()
        let copy = try XCTUnwrap(
            client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
        )
        _ = try await client.s3Client.headObject(input: head)
        _ = try await copy.headObject(input: head)
        let url = try await GetObjectInput(bucket: "my-app-bucket", key: "a.txt")
            .presignURL(config: client.s3Client.config, expiration: 60)
        _ = try await makeClient { $0.ignoreConfiguredEndpointURLs = false }.s3Client.headObject(input: head)
        _ = try await makeClient { $0.endpoint = "https://s3.example.com" }.s3Client.headObject(input: head)

        XCTAssertEqual(engine.requests.map(\.host), [
            "my-app-bucket.s3.us-east-1.amazonaws.com",
            "my-app-bucket.s3.eu-west-1.amazonaws.com",
            "my-app-bucket.configured.example.com",
            "my-app-bucket.s3.example.com"
        ])
        XCTAssertEqual(url?.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
    }
}

/// A retry backoff with no delay, so retries run at once.
private struct NoBackoff: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval {
        0
    }
}
