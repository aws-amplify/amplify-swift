//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class AmplifyS3ClientInitTests: XCTestCase {

    private let regionSuggestion = "Set AmplifyS3ClientConfiguration.region to the bucket's region, such as \"us-east-1\"."
    private let bucketSuggestion = "Set AmplifyS3ClientConfiguration.bucket to the bucket's name."
    private let entryNameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
    private let entryRegionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."

    /// A valid configuration and options create a client that keeps them.
    ///
    /// - Given: a default bucket, a second bucket, an identity ID provider and options away from their defaults
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - its settings hold the configuration and option values, it keeps the provider, and `s3Client` targets the
    ///      default region without acceleration
    ///
    func testAValidConfigurationCreatesAClient() async throws {
        let configuration = AmplifyS3ClientConfiguration(
            region: "eu-west-1",
            bucket: "my-app-bucket",
            buckets: ["photos": S3BucketInfo(bucketName: "my-photos", region: "us-west-2")]
        )
        let options = AmplifyS3ClientOptions(
            identityIDProvider: { "us-east-1:identity" },
            defaultURLExpiration: 60,
            useAccelerateEndpoint: true,
            multipartUploadThreshold: 0,
            multipartUploadPartSize: ClientSettings.maximumPartSize,
            progressStallTimeout: .seconds(30)
        )
        let client = try AmplifyS3Client.test(configuration: configuration, options: options)

        let settings = client.core.context.settings
        XCTAssertEqual(settings.configuration, configuration)
        XCTAssertEqual(settings.defaultURLExpiration, 60)
        XCTAssertTrue(settings.useAccelerateEndpoint)
        XCTAssertEqual(settings.multipartUploadThreshold, 0)
        XCTAssertEqual(settings.multipartUploadPartSize, ClientSettings.maximumPartSize)
        XCTAssertEqual(settings.progressStallTimeout, .seconds(30))
        let identityID = try await XCTUnwrap(client.core.context.identityIDProvider)()
        XCTAssertEqual(identityID, "us-east-1:identity")
        XCTAssertEqual(client.s3Client.config.region, "eu-west-1")
        XCTAssertEqual(client.s3Client.config.signingRegion, "eu-west-1")
        XCTAssertNotEqual(client.s3Client.config.accelerate, true)
    }

    /// The public initializer creates a client with the live dependencies.
    ///
    /// - Given: a configuration and default options
    /// - When:
    ///    - the client is created through the public initializer
    /// - Then:
    ///    - it succeeds, `s3Client` targets the configured region, and its context is registered in
    ///      `CoordinatorRegistry.shared` for the default scope
    ///
    func testThePublicInitializerCreatesAClient() throws {
        let client = try AmplifyS3Client(
            credentialsProvider: TestCredentialsProvider(),
            clientConfiguration: .test
        )
        XCTAssertEqual(client.s3Client.config.region, "us-east-1")
        let scope = TransferScope(bucket: "my-app-bucket", region: "us-east-1")
        XCTAssertTrue(CoordinatorRegistry.shared.contexts(for: scope).contains { $0 === client.core.context })
    }

    /// An invalid configuration is refused with a message naming the value.
    ///
    /// - Given: an empty, blank or whitespace-holding region or bucket, and `buckets` entries with such a bucket name or
    ///   region
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - each throws `.validation` saying what is wrong, and suggesting what to set
    ///
    func testAnInvalidConfigurationIsRefused() {
        let photos = { (bucketName: String, region: String) in
            AmplifyS3ClientConfiguration(
                region: "us-east-1",
                bucket: "my-app-bucket",
                buckets: ["photos": S3BucketInfo(bucketName: bucketName, region: region)]
            )
        }
        let cases: [(AmplifyS3ClientConfiguration, String, String)] = [
            (AmplifyS3ClientConfiguration(region: "", bucket: "my-app-bucket"), "The region is empty.", regionSuggestion),
            (AmplifyS3ClientConfiguration(region: " \n", bucket: "my-app-bucket"), "The region is empty.", regionSuggestion),
            (
                AmplifyS3ClientConfiguration(region: "us-east-1 ", bucket: "my-app-bucket"),
                "The region \"us-east-1 \" contains whitespace.",
                regionSuggestion
            ),
            (
                AmplifyS3ClientConfiguration(region: "us east 1", bucket: "my-app-bucket"),
                "The region \"us east 1\" contains whitespace.",
                regionSuggestion
            ),
            (AmplifyS3ClientConfiguration(region: "us-east-1", bucket: ""), "The bucket is empty.", bucketSuggestion),
            (AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "  "), "The bucket is empty.", bucketSuggestion),
            (
                AmplifyS3ClientConfiguration(region: "us-east-1", bucket: " my-app-bucket"),
                "The bucket \" my-app-bucket\" contains whitespace.",
                bucketSuggestion
            ),
            (photos("", "us-east-1"), "The bucket \"photos\" in buckets has an empty bucket name.", entryNameSuggestion),
            (photos(" ", "us-east-1"), "The bucket \"photos\" in buckets has an empty bucket name.", entryNameSuggestion),
            (
                photos("my photos", "us-east-1"),
                "The bucket \"photos\" in buckets has the bucket name \"my photos\", which contains whitespace.",
                entryNameSuggestion
            ),
            (photos("my-photos", ""), "The bucket \"photos\" in buckets has an empty region.", entryRegionSuggestion),
            (photos("my-photos", " "), "The bucket \"photos\" in buckets has an empty region.", entryRegionSuggestion),
            (
                photos("my-photos", "eu-west-1\t"),
                "The bucket \"photos\" in buckets has the region \"eu-west-1\t\", which contains whitespace.",
                entryRegionSuggestion
            )
        ]
        for (configuration, description, suggestion) in cases {
            XCTAssertThrowsError(try AmplifyS3Client.test(configuration: configuration)) { error in
                assertValidation(error, description, suggestion: suggestion)
            }
        }
    }

    /// Invalid options are refused with a message naming the value.
    ///
    /// - Given: an expiry, threshold, part size or stall timeout outside its range
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - each throws `.validation` naming the option and its value, and suggesting a valid one
    ///
    func testInvalidOptionsAreRefused() {
        let expiry = { (value: String) in
            "defaultURLExpiration is \(value) seconds; it must be from 1 to 9223372036854775807 seconds."
        }
        let expirySuggestion = "Pass a number of seconds, such as 900 for 15 minutes."
        let threshold = { (value: Int64) in "multipartUploadThreshold is \(value) bytes; it must be from 0 to 5 GiB." }
        let thresholdSuggestion = "Pass a threshold from 0 to 5368709120 bytes, the largest single upload; larger uploads "
            + "use multipart upload."
        let partSize = { (value: Int64) in "multipartUploadPartSize is \(value) bytes; it must be from 5 MiB to 5 GiB." }
        let partSizeSuggestion = "Pass a part size from 5242880 to 5368709120 bytes; the default is 5 MiB."
        let stall = { (value: String) in "progressStallTimeout is \(value) seconds; it must be finite and greater than 0." }
        let stallSuggestion = "Pass .seconds(_:) with a positive number of seconds, or .disabled to turn the stall timeout off."
        let cases: [(AmplifyS3ClientOptions, String, String)] = [
            (AmplifyS3ClientOptions(defaultURLExpiration: 0), expiry("0.0"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: 0.999), expiry("0.999"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: -1), expiry("-1.0"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: 1e20), expiry("1e+20"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: .nan), expiry("nan"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: .infinity), expiry("inf"), expirySuggestion),
            (AmplifyS3ClientOptions(multipartUploadThreshold: -1), threshold(-1), thresholdSuggestion),
            (AmplifyS3ClientOptions(multipartUploadThreshold: 5_368_709_121), threshold(5_368_709_121), thresholdSuggestion),
            (AmplifyS3ClientOptions(multipartUploadPartSize: 0), partSize(0), partSizeSuggestion),
            (AmplifyS3ClientOptions(multipartUploadPartSize: 5_242_879), partSize(5_242_879), partSizeSuggestion),
            (AmplifyS3ClientOptions(multipartUploadPartSize: 5_368_709_121), partSize(5_368_709_121), partSizeSuggestion),
            (AmplifyS3ClientOptions(progressStallTimeout: .seconds(0)), stall("0.0"), stallSuggestion),
            (AmplifyS3ClientOptions(progressStallTimeout: .seconds(-5)), stall("-5.0"), stallSuggestion),
            (AmplifyS3ClientOptions(progressStallTimeout: .seconds(.nan)), stall("nan"), stallSuggestion),
            (AmplifyS3ClientOptions(progressStallTimeout: .seconds(.infinity)), stall("inf"), stallSuggestion)
        ]
        for (options, description, suggestion) in cases {
            XCTAssertThrowsError(try AmplifyS3Client.test(options: options)) { error in
                assertValidation(error, description, suggestion: suggestion)
            }
        }
    }

    /// Values at the edges of each range are accepted.
    ///
    /// - Given: the smallest and largest expiry, threshold and part size, a tiny stall timeout, and `.disabled`
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - none throws, and the bounds are 1 second, 5 MiB and 5 GiB
    ///
    func testValuesAtTheEdgesAreAccepted() {
        XCTAssertEqual(ClientSettings.minimumPartSize, 5_242_880)
        XCTAssertEqual(ClientSettings.maximumPartSize, 5_368_709_120)
        XCTAssertEqual(ClientSettings.maximumSingleUploadSize, 5_368_709_120)
        XCTAssertEqual(ClientSettings.urlExpirationRange.lowerBound, 1)
        let options = [
            AmplifyS3ClientOptions(defaultURLExpiration: 1),
            AmplifyS3ClientOptions(defaultURLExpiration: 604_801),
            AmplifyS3ClientOptions(defaultURLExpiration: TimeInterval(Int64.max)),
            AmplifyS3ClientOptions(multipartUploadThreshold: 0),
            AmplifyS3ClientOptions(multipartUploadThreshold: 5_368_709_120),
            AmplifyS3ClientOptions(multipartUploadPartSize: 5_242_880),
            AmplifyS3ClientOptions(multipartUploadPartSize: 5_368_709_120),
            AmplifyS3ClientOptions(progressStallTimeout: .seconds(0.001)),
            AmplifyS3ClientOptions(progressStallTimeout: .disabled)
        ]
        for option in options {
            XCTAssertNoThrow(try AmplifyS3Client.test(options: option))
        }
    }

    /// The first invalid value is the one reported: the configuration's before the options', and `buckets` by name.
    ///
    /// - Given: an empty region with an invalid expiry, and two invalid `buckets` entries
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - the first reports the region, and the second the entry whose name sorts first
    ///
    func testTheFirstInvalidValueIsReported() {
        XCTAssertThrowsError(
            try AmplifyS3Client.test(
                configuration: AmplifyS3ClientConfiguration(region: "", bucket: "my-app-bucket"),
                options: AmplifyS3ClientOptions(defaultURLExpiration: 0)
            )
        ) { error in
            assertValidation(error, "The region is empty.")
        }
        let configuration = AmplifyS3ClientConfiguration(
            region: "us-east-1",
            bucket: "my-app-bucket",
            buckets: [
                "zebra": S3BucketInfo(bucketName: "", region: "us-east-1"),
                "apple": S3BucketInfo(bucketName: "", region: "us-east-1")
            ]
        )
        XCTAssertThrowsError(try AmplifyS3Client.test(configuration: configuration)) { error in
            assertValidation(error, "The bucket \"apple\" in buckets has an empty bucket name.")
        }
    }

    /// An SDK configuration that cannot be built is a configuration error.
    ///
    /// - Given: a dependency that fails to build the SDK configuration
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - it throws `.configuration`, with the SDK's error underneath
    ///
    func testAnSDKConfigurationFailureIsAConfigurationError() {
        var dependencies = ClientDependencies.test()
        dependencies.makeConfiguration = { _, _, _ in throw FixtureError() }
        XCTAssertThrowsError(try AmplifyS3Client.test(dependencies: dependencies)) { error in
            guard case .configuration(let description, let suggestion, let underlying) = error as? S3Error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(description, "The S3 SDK client could not be configured.")
            XCTAssertEqual(suggestion, "Check the shared AWS config and credentials files, and any AWS_ environment variables.")
            XCTAssertTrue(underlying is FixtureError)
        }
    }

    /// Validation runs before any SDK work, and a refused client registers nothing.
    ///
    /// - Given: an empty region, and a dependency that counts SDK configurations
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - it throws `.validation`, no SDK configuration was built, and the registry has no entry
    ///
    func testValidationComesBeforeAnySDKWork() {
        let builds = Counter()
        let registry = CoordinatorRegistry()
        var dependencies = ClientDependencies.test(registry: registry)
        dependencies.makeConfiguration = { credentials, region, engine in
            builds.increment()
            return try ClientDependencies.makeHermeticConfiguration(credentials: credentials, region: region, engine: engine)
        }
        let configuration = AmplifyS3ClientConfiguration(region: "", bucket: "my-app-bucket")
        XCTAssertThrowsError(try AmplifyS3Client.test(configuration: configuration, dependencies: dependencies)) { error in
            assertValidation(error, "The region is empty.")
        }
        XCTAssertEqual(builds.value, 0)
        XCTAssertEqual(registry.entryCount, 0)
    }

    /// A client refused after its SDK configuration is built registers nothing.
    ///
    /// - Given: a `configureClient` that changes the region
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - it throws `.validation`, and the registry has no entry
    ///
    func testAClientRefusedLateRegistersNothing() {
        let registry = CoordinatorRegistry()
        let options = AmplifyS3ClientOptions(configureClient: { $0.region = "eu-west-1" })
        XCTAssertThrowsError(try AmplifyS3Client.test(options: options, dependencies: .test(registry: registry)))
        XCTAssertEqual(registry.entryCount, 0)
    }

    /// Creating a client writes nothing and sends nothing.
    ///
    /// - Given: an empty base directory and an engine that records requests
    /// - When:
    ///    - a client is created
    /// - Then:
    ///    - the directory stays empty and the engine sent nothing
    ///
    func testCreatingAClientWritesAndSendsNothing() throws {
        let directory = try makeTemporaryDirectory(for: self)
        let engine = CapturingHTTPClient()
        _ = try AmplifyS3Client.test(dependencies: .test(baseDirectory: directory, engine: engine))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// The live SDK configuration ignores the endpoint URLs the shared AWS config files and the environment set.
    ///
    /// - Given: the live SDK configuration builder
    /// - When:
    ///    - a client is created, and builds its client for another region
    /// - Then:
    ///    - `ignoreConfiguredEndpointURLs` is true on `s3Client` and on the copy
    ///
    func testTheLiveConfigurationIgnoresConfiguredEndpointURLs() throws {
        var dependencies = ClientDependencies.test()
        dependencies.makeConfiguration = ClientDependencies.live.makeConfiguration
        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let copy = try XCTUnwrap(
            client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
        )
        XCTAssertEqual(client.s3Client.config.ignoreConfiguredEndpointURLs, true)
        XCTAssertEqual(copy.config.ignoreConfiguredEndpointURLs, true)
    }
}

/// A thread-safe counter for closures the client calls.
///
/// - Note: `@unchecked Sendable`: `count` is only touched while holding `lock`.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    /// Adds one, and returns the count before it.
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count - 1
    }
}
