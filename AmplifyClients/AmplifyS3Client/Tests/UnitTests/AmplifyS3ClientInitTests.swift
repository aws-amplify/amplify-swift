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
            progressStallTimeout: .seconds(30),
            cacheIdentifier: "user-a"
        )
        let client = try AmplifyS3Client.test(configuration: configuration, options: options)

        let settings = client.core.context.settings
        XCTAssertEqual(settings.configuration, configuration)
        XCTAssertEqual(settings.defaultURLExpiration, 60)
        XCTAssertTrue(settings.useAccelerateEndpoint)
        XCTAssertEqual(settings.multipartUploadThreshold, 0)
        XCTAssertEqual(settings.multipartUploadPartSize, ClientSettings.maximumPartSize)
        XCTAssertEqual(settings.progressStallTimeout, .seconds(30))
        XCTAssertEqual(settings.cacheIdentifier, "user-a")
        let identityID = try await XCTUnwrap(client.core.context.identityIDProvider)()
        XCTAssertEqual(identityID, "us-east-1:identity")
        XCTAssertEqual(client.s3Client.config.region, "eu-west-1")
        XCTAssertEqual(client.s3Client.config.signingRegion, "eu-west-1")
        XCTAssertNotEqual(client.s3Client.config.accelerate, true)
    }

    /// The public initializer creates a client with the live dependencies.
    ///
    /// - Given: a configuration and default options, with the machine's AWS settings hidden
    /// - When:
    ///    - the client is created through the public initializer
    /// - Then:
    ///    - it succeeds, `s3Client` targets the configured region with S3 Express session auth off, and its context is
    ///      registered in `CoordinatorRegistry.shared` for the default scope
    ///
    func testThePublicInitializerCreatesAClient() throws {
        hideTheMachinesAWSSettings(for: self)
        let client = try AmplifyS3Client(
            credentialsProvider: TestCredentialsProvider(),
            clientConfiguration: .test
        )
        XCTAssertEqual(client.s3Client.config.region, "us-east-1")
        XCTAssertEqual(client.s3Client.config.disableS3ExpressSessionAuth, true)
        let scope = TransferScope(bucket: "my-app-bucket", region: "us-east-1")
        XCTAssertTrue(CoordinatorRegistry.shared.contexts(for: scope).contains { $0 === client.core.context })
    }

    /// An invalid configuration is refused with a message naming the value.
    ///
    /// - Given: a region or bucket that is empty, blank or holds whitespace; a region with a character other than a
    ///   lowercase letter, a digit or a hyphen, such as a host name's period; a bucket with a character other than a
    ///   letter, a digit, a period, a hyphen or an underscore, such as an ARN's, or with fewer than 3 or more than 255
    ///   characters; and `buckets` entries with such a bucket name or region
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
        let regionNamed = { (region: String) in AmplifyS3ClientConfiguration(region: region, bucket: "my-app-bucket") }
        let bucketNamed = { (bucket: String) in AmplifyS3ClientConfiguration(region: "us-east-1", bucket: bucket) }
        let regionCharacters = { (region: String) in
            "The region \"\(region)\" contains a character other than a lowercase letter, a digit or a hyphen."
        }
        let bucketCharacters = { (bucket: String) in
            "The bucket \"\(bucket)\" contains a character other than a letter, a digit, a period, a hyphen or an underscore."
        }
        let bucketLength = { (bucket: String, length: Int) in
            "The bucket \"\(bucket)\" is \(length) characters long; it must be from 3 to 255 characters."
        }
        let bucketCharacterSuggestion = "Set AmplifyS3ClientConfiguration.bucket to the bucket's name or an access point alias."
        let bucketARN = "arn:aws:s3:::my-app-bucket"
        let accessPointARN = "arn:aws:s3:us-west-2:111122223333:accesspoint/my-access-point"
        let tooLong = String(repeating: "a", count: 256)
        let cases: [(AmplifyS3ClientConfiguration, String, String)] = [
            (AmplifyS3ClientConfiguration(region: "", bucket: "my-app-bucket"), "The region is empty or blank.", regionSuggestion),
            (AmplifyS3ClientConfiguration(region: " \n", bucket: "my-app-bucket"), "The region is empty or blank.", regionSuggestion),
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
            (regionNamed("us-east-1.example.com"), regionCharacters("us-east-1.example.com"), regionSuggestion),
            (regionNamed("US-EAST-1"), regionCharacters("US-EAST-1"), regionSuggestion),
            (regionNamed("eu_west_1"), regionCharacters("eu_west_1"), regionSuggestion),
            (AmplifyS3ClientConfiguration(region: "us-east-1", bucket: ""), "The bucket is empty or blank.", bucketSuggestion),
            (AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "  "), "The bucket is empty or blank.", bucketSuggestion),
            (
                AmplifyS3ClientConfiguration(region: "us-east-1", bucket: " my-app-bucket"),
                "The bucket \" my-app-bucket\" contains whitespace.",
                bucketSuggestion
            ),
            (bucketNamed("a/b"), bucketCharacters("a/b"), bucketCharacterSuggestion),
            (bucketNamed("bucket?x"), bucketCharacters("bucket?x"), bucketCharacterSuggestion),
            (bucketNamed(bucketARN), bucketCharacters(bucketARN), bucketCharacterSuggestion),
            (bucketNamed(accessPointARN), bucketCharacters(accessPointARN), bucketCharacterSuggestion),
            (bucketNamed("caf\u{E9}-uploads"), bucketCharacters("caf\u{E9}-uploads"), bucketCharacterSuggestion),
            (bucketNamed("ab"), bucketLength("ab", 2), bucketSuggestion),
            (bucketNamed(tooLong), bucketLength(tooLong, 256), bucketSuggestion),
            (photos("", "us-east-1"), "The bucket \"photos\" in buckets has an empty or blank bucket name.", entryNameSuggestion),
            (photos(" ", "us-east-1"), "The bucket \"photos\" in buckets has an empty or blank bucket name.", entryNameSuggestion),
            (
                photos("my photos", "us-east-1"),
                "The bucket \"photos\" in buckets has the bucket name \"my photos\", which contains whitespace.",
                entryNameSuggestion
            ),
            (
                photos("a/b", "us-east-1"),
                "The bucket \"photos\" in buckets has the bucket name \"a/b\", which contains a character other than a "
                    + "letter, a digit, a period, a hyphen or an underscore.",
                "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
            ),
            (
                photos("ab", "us-east-1"),
                "The bucket \"photos\" in buckets has the bucket name \"ab\", which is 2 characters long; it must be from 3 "
                    + "to 255 characters.",
                entryNameSuggestion
            ),
            (photos("my-photos", ""), "The bucket \"photos\" in buckets has an empty or blank region.", entryRegionSuggestion),
            (photos("my-photos", " "), "The bucket \"photos\" in buckets has an empty or blank region.", entryRegionSuggestion),
            (
                photos("my-photos", "eu-west-1\t"),
                "The bucket \"photos\" in buckets has the region \"eu-west-1\t\", which contains whitespace.",
                entryRegionSuggestion
            ),
            (
                photos("my-photos", "eu-west-1.example.com"),
                "The bucket \"photos\" in buckets has the region \"eu-west-1.example.com\", which contains a character "
                    + "other than a lowercase letter, a digit or a hyphen.",
                entryRegionSuggestion
            )
        ]
        for (configuration, description, suggestion) in cases {
            XCTAssertThrowsError(try AmplifyS3Client.test(configuration: configuration)) { error in
                assertValidation(error, description, suggestion: suggestion)
            }
        }
    }

    /// Bucket names and regions at the edges of the rules are accepted.
    ///
    /// - Given: bucket names of 3 and 255 characters, a name from before March 2018 with uppercase letters and an
    ///   underscore, a dotted name, a directory bucket's name and an access point alias, and regions in the GovCloud
    ///   and China partitions
    /// - When:
    ///    - a client is created with each name as its default bucket, and one with each name in a `buckets` entry
    /// - Then:
    ///    - none throws
    ///
    func testBucketNamesAndRegionsAtTheEdgesAreAccepted() {
        let names = [
            "abc",
            String(repeating: "a", count: 255),
            "My.Legacy_Bucket",
            "my.dotted.bucket",
            "my-app-bucket--use1-az4--x-s3",
            "my-access-point-hrzrlukc5m36ft7okagglf3gmwluquse1b-s3alias"
        ]
        for name in names {
            let asDefault = AmplifyS3ClientConfiguration(region: "us-gov-west-1", bucket: name)
            let asEntry = AmplifyS3ClientConfiguration(
                region: "us-east-1",
                bucket: "my-app-bucket",
                buckets: ["photos": S3BucketInfo(bucketName: name, region: "cn-northwest-1")]
            )
            XCTAssertNoThrow(try AmplifyS3Client.test(configuration: asDefault), name)
            XCTAssertNoThrow(try AmplifyS3Client.test(configuration: asEntry), name)
        }
    }

    /// Invalid options are refused with a message naming the value.
    ///
    /// - Given: an expiry, threshold, part size or stall timeout outside its range, and an empty `cacheIdentifier`
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - each throws `.validation` naming the option and its value, and suggesting a valid one
    ///
    func testInvalidOptionsAreRefused() {
        let expiry = { (value: String) in
            "defaultURLExpiration is \(value) seconds; it must be from 1 to 9223372036854775808 seconds."
        }
        let expirySuggestion = "Pass a number of seconds, such as 900 for 15 minutes."
        let threshold = { (value: Int64) in "multipartUploadThreshold is \(value) bytes; it must be from 0 to 5 GiB." }
        let thresholdSuggestion = "Pass a threshold from 0 to 5368709120 bytes, the largest single upload; larger uploads "
            + "use multipart upload."
        let partSize = { (value: Int64) in "multipartUploadPartSize is \(value) bytes; it must be from 5 MiB to 5 GiB." }
        let partSizeSuggestion = "Pass a part size from 5242880 to 5368709120 bytes; the default is 5 MiB."
        let stall = { (value: String) in "progressStallTimeout is \(value) seconds; it must be finite and greater than 0." }
        let stallSuggestion = "Pass .seconds(_:) with a positive number of seconds, or .disabled to turn the stall timeout off."
        let cacheIdentifierSuggestion = "Pass a non-empty identifier, such as the user's identity ID, or nil to share the "
            + "transfers of the bucket's clients that have none."
        let cases: [(AmplifyS3ClientOptions, String, String)] = [
            (AmplifyS3ClientOptions(defaultURLExpiration: 0), expiry("0.0"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: 0.999), expiry("0.999"), expirySuggestion),
            (AmplifyS3ClientOptions(defaultURLExpiration: -1), expiry("-1.0"), expirySuggestion),
            (
                AmplifyS3ClientOptions(defaultURLExpiration: TimeInterval(Int64.max).nextUp),
                expiry("9.223372036854778e+18"),
                expirySuggestion
            ),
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
            (AmplifyS3ClientOptions(progressStallTimeout: .seconds(.infinity)), stall("inf"), stallSuggestion),
            (AmplifyS3ClientOptions(cacheIdentifier: ""), "cacheIdentifier is empty.", cacheIdentifierSuggestion)
        ]
        for (options, description, suggestion) in cases {
            XCTAssertThrowsError(try AmplifyS3Client.test(options: options)) { error in
                assertValidation(error, description, suggestion: suggestion)
            }
        }
    }

    /// Values at the edges of each range are accepted.
    ///
    /// - Given: the smallest and largest expiry, threshold and part size, a tiny stall timeout, `.disabled`, and a
    ///   `cacheIdentifier` of one character and one holding "|" and a NUL
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - none throws, and the bounds are 1 and 2^63 seconds, 5 MiB and 5 GiB
    ///
    func testValuesAtTheEdgesAreAccepted() {
        XCTAssertEqual(ClientSettings.minimumPartSize, 5_242_880)
        XCTAssertEqual(ClientSettings.maximumPartSize, 5_368_709_120)
        XCTAssertEqual(ClientSettings.maximumSingleUploadSize, 5_368_709_120)
        XCTAssertEqual(ClientSettings.urlExpirationRange.lowerBound, 1)
        XCTAssertEqual(UInt64(ClientSettings.urlExpirationRange.upperBound), 1 << 63)
        let options = [
            AmplifyS3ClientOptions(defaultURLExpiration: 1),
            AmplifyS3ClientOptions(defaultURLExpiration: 604_801),
            AmplifyS3ClientOptions(defaultURLExpiration: TimeInterval(Int64.max)),
            AmplifyS3ClientOptions(multipartUploadThreshold: 0),
            AmplifyS3ClientOptions(multipartUploadThreshold: 5_368_709_120),
            AmplifyS3ClientOptions(multipartUploadPartSize: 5_242_880),
            AmplifyS3ClientOptions(multipartUploadPartSize: 5_368_709_120),
            AmplifyS3ClientOptions(progressStallTimeout: .seconds(0.001)),
            AmplifyS3ClientOptions(progressStallTimeout: .disabled),
            AmplifyS3ClientOptions(cacheIdentifier: "a"),
            AmplifyS3ClientOptions(cacheIdentifier: "user|a\u{0}")
        ]
        for option in options {
            XCTAssertNoThrow(try AmplifyS3Client.test(options: option))
        }
    }

    /// The first invalid value is the one reported: the configuration's before the options', and `buckets` by name.
    ///
    /// - Given: an empty region with an invalid expiry, and five fresh `buckets` of 20 invalid entries each, the one
    ///   whose name sorts first inserted last
    /// - When:
    ///    - each client is created
    /// - Then:
    ///    - the first reports the region, and each of the others the entry whose name sorts first, so the report
    ///      doesn't follow the dictionary's order
    ///
    func testTheFirstInvalidValueIsReported() {
        XCTAssertThrowsError(
            try AmplifyS3Client.test(
                configuration: AmplifyS3ClientConfiguration(region: "", bucket: "my-app-bucket"),
                options: AmplifyS3ClientOptions(defaultURLExpiration: 0)
            )
        ) { error in
            assertValidation(error, "The region is empty or blank.")
        }
        // 20 entries, so a report in the dictionary's order names "bucket-00" only about 1 time in 20.
        let names = (1 ..< 20).map { String(format: "bucket-%02d", $0) } + ["bucket-00"]
        for _ in 0 ..< 5 {
            var buckets: [String: S3BucketInfo] = [:]
            for name in names {
                buckets[name] = S3BucketInfo(bucketName: "", region: "us-east-1")
            }
            let configuration = AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket", buckets: buckets)
            XCTAssertThrowsError(try AmplifyS3Client.test(configuration: configuration)) { error in
                assertValidation(error, "The bucket \"bucket-00\" in buckets has an empty or blank bucket name.")
            }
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
            assertValidation(error, "The region is empty or blank.")
        }
        XCTAssertEqual(builds.value, 0)
        XCTAssertEqual(registry.contextEntryCount, 0)
    }

    /// An invalid option is refused before any SDK work too.
    ///
    /// - Given: an invalid `defaultURLExpiration`, a `configureClient` that counts its runs, and a dependency that
    ///   counts SDK configurations
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - it throws `.validation`, no SDK configuration was built, and `configureClient` never ran
    ///
    func testAnInvalidOptionIsRefusedBeforeAnySDKWork() {
        let builds = Counter()
        let runs = Counter()
        var dependencies = ClientDependencies.test()
        dependencies.makeConfiguration = { credentials, region, engine in
            builds.increment()
            return try ClientDependencies.makeHermeticConfiguration(credentials: credentials, region: region, engine: engine)
        }
        let options = AmplifyS3ClientOptions(defaultURLExpiration: 0, configureClient: { _ in runs.increment() })
        XCTAssertThrowsError(try AmplifyS3Client.test(options: options, dependencies: dependencies)) { error in
            assertValidation(error, "defaultURLExpiration is 0.0 seconds; it must be from 1 to 9223372036854775808 seconds.")
        }
        XCTAssertEqual(builds.value, 0)
        XCTAssertEqual(runs.value, 0)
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
        XCTAssertEqual(registry.contextEntryCount, 0)
    }

    /// Creating a client writes nothing and sends nothing.
    ///
    /// - Given: an empty base directory and an engine that records requests
    /// - When:
    ///    - a client is created, and the test waits a tenth of a second, so a task the client started would run
    /// - Then:
    ///    - the directory stays empty and the engine sent nothing
    ///
    func testCreatingAClientWritesAndSendsNothing() async throws {
        let directory = try makeTemporaryDirectory(for: self)
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(dependencies: .test(baseDirectory: directory, engine: engine))
        try await Task.sleep(nanoseconds: 100_000_000)
        withExtendedLifetime(client) {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// The live SDK configuration ignores the endpoint URLs the shared AWS config files and the environment set.
    ///
    /// - Given: the live SDK configuration builder, with the machine's AWS settings hidden
    /// - When:
    ///    - a client is created, and builds its client for another region
    /// - Then:
    ///    - `ignoreConfiguredEndpointURLs` is true on `s3Client` and on the copy
    ///
    func testTheLiveConfigurationIgnoresConfiguredEndpointURLs() throws {
        hideTheMachinesAWSSettings(for: self)
        var dependencies = ClientDependencies.test()
        dependencies.makeConfiguration = ClientDependencies.live.makeConfiguration
        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let copy = try XCTUnwrap(
            client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
        )
        XCTAssertEqual(client.s3Client.config.ignoreConfiguredEndpointURLs, true)
        XCTAssertEqual(copy.config.ignoreConfiguredEndpointURLs, true)
    }

    /// A client registers its context under its `cacheIdentifier`, apart from the clients with another or none.
    ///
    /// - Given: one registry, and a configuration of `my-app-bucket` in us-east-1 with a `buckets` entry
    /// - When:
    ///    - a client with the `cacheIdentifier` "user-a" and a client with none are created from it
    /// - Then:
    ///    - for the default bucket and for the entry, each scope's contexts hold only its own client's context
    ///
    func testAClientRegistersUnderItsCacheIdentifier() throws {
        let registry = CoordinatorRegistry()
        let configuration = AmplifyS3ClientConfiguration(
            region: "us-east-1",
            bucket: "my-app-bucket",
            buckets: ["photos": S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")]
        )
        let userA = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"),
            dependencies: .test(registry: registry)
        )
        let shared = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(registry: registry))

        for (bucket, region) in [("my-app-bucket", "us-east-1"), ("my-photos", "eu-west-1")] {
            let userAScope = TransferScope(bucket: bucket, region: region, cacheIdentifier: "user-a")
            let sharedScope = TransferScope(bucket: bucket, region: region, cacheIdentifier: nil)
            XCTAssertEqual(
                registry.contexts(for: userAScope).map(ObjectIdentifier.init),
                [ObjectIdentifier(userA.core.context)],
                bucket
            )
            XCTAssertEqual(
                registry.contexts(for: sharedScope).map(ObjectIdentifier.init),
                [ObjectIdentifier(shared.core.context)],
                bucket
            )
        }
    }

    /// The live SDK configuration signs with the app's credentials provider.
    ///
    /// - Given: the live SDK configuration builder, with the machine's AWS settings hidden, and a credentials provider
    ///   with its own access key ID
    /// - When:
    ///    - `s3Client` and the client for another region each send a HeadObject
    /// - Then:
    ///    - both requests are signed with the provider's access key ID
    ///
    func testTheLiveConfigurationSignsWithTheAppsCredentials() async throws {
        hideTheMachinesAWSSettings(for: self)
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        var dependencies = ClientDependencies.test(engine: engine)
        dependencies.makeConfiguration = ClientDependencies.live.makeConfiguration
        let client = try AmplifyS3Client(
            credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDAPPPROVIDER"),
            clientConfiguration: .test,
            options: AmplifyS3ClientOptions(),
            dependencies: dependencies
        )
        let copy = try XCTUnwrap(
            client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) as? S3Client
        )
        let head = HeadObjectInput(bucket: "my-app-bucket", key: "a.txt")
        _ = try await client.s3Client.headObject(input: head)
        _ = try await copy.headObject(input: head)

        let authorizations = engine.requests.map { $0.headers.value(for: "Authorization") ?? "" }
        XCTAssertEqual(authorizations.count, 2)
        for authorization in authorizations {
            XCTAssertTrue(authorization.contains("Credential=AKIDAPPPROVIDER/"), authorization)
        }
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
