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
import ClientRuntime
import Foundation
import SmithyHTTPAPI
import XCTest

/// How `getURL`'s 7-day warning starts in the shared sink, which also records other tests' warnings.
private let urlExpiryWarning = "warn AmplifyS3Client: The URL's expiry is "

/// How the warning for a `defaultURLExpiration` over 7 days starts in the shared sink.
private let defaultExpiryWarning = "warn AmplifyS3Client: defaultURLExpiration is "

final class GetURLTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in ap-south-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "ap-south-1")]
    )

    /// With the default options, the URL is a GET of the key on the default bucket, valid for 900 seconds, and nothing
    /// is sent.
    ///
    /// - Given: a client with the default options and static credentials, whose HTTP engine records requests
    /// - When:
    ///    - `getURL` is called for "photos/a b.jpg"
    /// - Then:
    ///    - the URL is an HTTPS URL for the key on the default bucket's host, with no port, signed with the access key
    ///      for us-east-1 and the `host` header only, with `X-Amz-Expires` 900, no session token and no
    ///      `response-content-encoding`, so a browser gets the object as S3 serves it
    ///    - `expiresAt` is 900 seconds after the start of a second within the call
    ///    - no request is sent
    ///
    func testTheDefaultURLIsValidFor900Seconds() async throws {
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let start = Date()
        let result = try await client.getURL(path: .fromString("photos/a b.jpg"))
        let end = Date()

        let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertNil(components.port)
        XCTAssertEqual(components.percentEncodedPath, "/photos/a%20b.jpg")
        let query = queryItems(of: result.url)
        XCTAssertEqual(query["X-Amz-Algorithm"], "AWS4-HMAC-SHA256")
        XCTAssertEqual(query["X-Amz-Credential"].map(credentialScope), "AKIDEXAMPLE/us-east-1/s3/aws4_request")
        XCTAssertEqual(query["X-Amz-SignedHeaders"], "host")
        XCTAssertEqual(query["X-Amz-Expires"], "900")
        XCTAssertNotNil(query["X-Amz-Signature"])
        XCTAssertNil(query["X-Amz-Security-Token"])
        XCTAssertNil(query["response-content-encoding"])
        assertExpiresAt(result, seconds: 900, from: start, to: end)
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// `expires` overrides the client's `defaultURLExpiration`, which applies when it is `nil`.
    ///
    /// - Given: a client whose `defaultURLExpiration` is 60 seconds
    /// - When:
    ///    - `getURL` is called with no expiry, and with 1, 3,600 and 604,800 seconds
    /// - Then:
    ///    - the URLs have `X-Amz-Expires` 60, 1, 3600 and 604800, and each `expiresAt` is that many seconds after the
    ///      start of a second within its call
    ///
    func testTheExpiryOptionOverridesTheDefault() async throws {
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(defaultURLExpiration: 60))
        let cases: [(TimeInterval?, TimeInterval)] = [(nil, 60), (1, 1), (3_600, 3_600), (604_800, 604_800)]
        for (expires, seconds) in cases {
            let start = Date()
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(expires: expires))
            let end = Date()

            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], String(Int(seconds)), "\(String(describing: expires))")
            assertExpiresAt(result, seconds: seconds, from: start, to: end)
        }
    }

    /// A fractional expiry is signed for its whole seconds, rounded down, so the URL never lasts longer than asked.
    ///
    /// - Given: a client whose `defaultURLExpiration` is 60.5 seconds
    /// - When:
    ///    - `getURL` is called with no expiry, and with 90.9, 1.999 and 604,800.9 seconds
    /// - Then:
    ///    - the URLs have `X-Amz-Expires` 60, 90, 1 and 604800, each `expiresAt` adds those whole seconds, and none
    ///      logs the 7-day warning: rounded down, the last is not over 7 days
    ///
    func testAFractionalExpirySignsItsWholeSeconds() async throws {
        let sink = RecordingLogSink.shared
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(defaultURLExpiration: 60.5))
        let cases: [(TimeInterval?, TimeInterval)] = [(nil, 60), (90.9, 90), (1.999, 1), (604_800.9, 604_800)]
        let linesBefore = sink.recorded.count
        for (expires, seconds) in cases {
            let start = Date()
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(expires: expires))
            let end = Date()

            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], String(Int(seconds)), "\(String(describing: expires))")
            assertExpiresAt(result, seconds: seconds, from: start, to: end)
        }
        XCTAssertFalse(sink.recorded.dropFirst(linesBefore).contains { $0.hasPrefix(urlExpiryWarning) })
    }

    /// `expiresAt` counts from the whole second just before signing: after the existence check, and before the
    /// credentials are asked for the URL. So S3, which counts from the second the URL is signed in, accepts the URL for
    /// longer when the credentials provider is slow to answer.
    ///
    /// - Given: a client whose HTTP engine holds the HEAD's answer until the test lets it go, and a second client, for a
    ///   bucket with a new name, whose credentials provider holds its answer the same way
    /// - When:
    ///    - the first presigns a GET with `validateObjectExistence`, and the second a GET
    ///    - once the HEAD is held and the credentials are asked, and then a new second has begun, the test notes the
    ///      time and lets both go
    /// - Then:
    ///    - the first `expiresAt` is at least 900 seconds after the start of the noted time's second, so it does not
    ///      count from before the HEAD
    ///    - the second is at most 900 seconds after the start of the second the credentials were asked in, so it does
    ///      not count from after signing, and its URL's `X-Amz-Date` plus 900 seconds is later, so S3 accepts it for
    ///      longer than `expiresAt` says
    ///
    func testExpiresAtCountsFromJustBeforeSigning() async throws {
        let headGate = Gate()
        let engine = CapturingHTTPClient(respond: { request in
            await headGate.wait()
            return try await CapturingHTTPClient.ok()(request)
        })
        let checking = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let credentialsGate = Gate()
        let credentials = ScriptedCredentialsProvider(gate: credentialsGate)
        let signing = try AmplifyS3Client.test(credentialsProvider: credentials)
        let checkingOptions = S3GetURLOptions(validateObjectExistence: true)
        let signingOptions = S3GetURLOptions(bucket: newBucket())
        let checked = Task { try await checking.getURL(path: .fromString("a.txt"), options: checkingOptions) }
        let signed = Task { try await signing.getURL(path: .fromString("a.txt"), options: signingOptions) }
        let held = await waitUntil { engine.requests.count == 1 && credentials.calls == 1 }
        XCTAssertTrue(held)
        let askedSecond = wholeSecond(of: Date())
        try await sleepIntoTheNextSecond()
        let released = Date()
        await headGate.open()
        await credentialsGate.open()
        let afterTheHead = try await checked.value
        let beforeSigning = try await signed.value

        XCTAssertGreaterThanOrEqual(afterTheHead.expiresAt, wholeSecond(of: released).addingTimeInterval(900))
        XCTAssertLessThanOrEqual(beforeSigning.expiresAt, askedSecond.addingTimeInterval(900))
        let signedAt = try XCTUnwrap(signingSecond(of: beforeSigning.url))
        XCTAssertGreaterThan(signedAt.addingTimeInterval(900), beforeSigning.expiresAt)
    }

    /// `expiresAt` is a whole second, no later than S3's cutoff: the URL's `X-Amz-Date`, the second it was signed in,
    /// plus the seconds it was signed for.
    ///
    /// - Given: a client, and a bucket with a new name, so no clock correction that the SDK keeps for a host applies
    /// - When:
    ///    - `getURL` presigns five GETs, each for 900 seconds
    /// - Then:
    ///    - each `expiresAt` is a whole number of seconds since 1970, and no later than its URL's `X-Amz-Date` plus 900
    ///      seconds, so S3 does not refuse the URL before `expiresAt`
    ///
    func testExpiresAtIsAWholeSecondNoLaterThanS3sCutoff() async throws {
        let client = try AmplifyS3Client.test()
        let options = S3GetURLOptions(bucket: newBucket())

        for index in 0 ..< 5 {
            let result = try await client.getURL(path: .fromString("a.txt"), options: options)

            let seconds = result.expiresAt.timeIntervalSince1970
            XCTAssertEqual(seconds, seconds.rounded(.down), "call \(index)")
            let signedAt = try XCTUnwrap(signingSecond(of: result.url))
            XCTAssertLessThanOrEqual(result.expiresAt, signedAt.addingTimeInterval(900), "call \(index)")
        }
    }

    /// An expiry outside 1 to 2^63 seconds is `.validation`, checked before anything else.
    ///
    /// - Given: a client whose credentials provider and identity ID provider count their calls, and whose HTTP engine
    ///   records requests
    /// - When:
    ///    - `getURL` is called with 0, 0.999, -1, a NaN, both infinities, the next value above 2^63 and 1e20
    ///      seconds, each for an identity path, a `fromOutputs` name that `buckets` does not have and
    ///      `validateObjectExistence`
    /// - Then:
    ///    - each throws `.validation` naming the expiry and the largest one accepted, 2^63, not the bucket
    ///    - nothing is sent or signed, and the identity ID provider is never called
    ///
    func testAnInvalidExpiryIsRefusedBeforeAnythingElse() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let cases: [(TimeInterval, String)] = [
            (0, "0.0"), (0.999, "0.999"), (-1, "-1.0"), (.nan, "nan"), (.infinity, "inf"), (-.infinity, "-inf"),
            (TimeInterval(Int64.max).nextUp, "9.223372036854778e+18"), (1e20, "1e+20")
        ]
        for (expires, text) in cases {
            let options = S3GetURLOptions(expires: expires, bucket: .fromOutputs(name: "videos"), validateObjectExistence: true)

            let error = try await failure {
                try await client.getURL(path: .fromIdentityID { "private/\($0)/a.txt" }, options: options)
            }

            assertValidation(
                error,
                "expires is \(text) seconds; it must be from 1 to 9223372036854775808 seconds.",
                suggestion: "Pass a number of seconds, such as 900 for 15 minutes, or nil to use defaultURLExpiration."
            )
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A path or bucket that fails before S3 is asked signs and sends nothing; the bucket is checked before the path.
    ///
    /// - Given: a client whose credentials provider counts its calls, whose identity ID provider counts its calls or is
    ///   missing, and whose HTTP engine records requests
    /// - When:
    ///    - `getURL` is called with the default expiry and `validateObjectExistence`, for an empty path, a key of 1,025
    ///      bytes, a `fromOutputs` name that `buckets` does not have, an identity path with that unknown name, and an
    ///      identity path with no identity ID provider
    /// - Then:
    ///    - each throws what the resolvers do: `.validation` for the paths and the buckets, `.configuration` without a
    ///      provider
    ///    - none sends a request or resolves credentials, and the counting identity ID provider is never called: the
    ///      bucket is checked before the path
    ///
    func testLocalFailuresSignAndSendNothing() async throws {
        let identityCalls = Counter()
        let counting: AmplifyS3ClientIdentityIDProvider = {
            identityCalls.increment()
            return "us-east-1:identity-1"
        }
        let identityPath = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        let unknownName = ExpectedS3Error(
            caseName: "validation",
            description: "No bucket named \"videos\" is in AmplifyS3ClientConfiguration.buckets.",
            suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
        )
        let cases: [(S3Path, S3Bucket?, AmplifyS3ClientIdentityIDProvider?, ExpectedS3Error)] = [
            (.fromString(""), nil, counting, ExpectedS3Error(
                caseName: "validation",
                description: "The path is empty.",
                suggestion: "Pass the object's key, such as \"public/photo.jpg\"."
            )),
            (.fromString(String(repeating: "a", count: 1_025)), nil, counting, ExpectedS3Error(
                caseName: "validation",
                description: "The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                suggestion: "Use a shorter path."
            )),
            (.fromString("a.txt"), .fromOutputs(name: "videos"), counting, unknownName),
            (identityPath, .fromOutputs(name: "videos"), counting, unknownName),
            (identityPath, nil, nil, ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            ))
        ]
        for (index, (path, bucket, identityIDProvider, expected)) in cases.enumerated() {
            let credentials = ScriptedCredentialsProvider()
            let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
            let client = try AmplifyS3Client.test(
                configuration: configuration,
                options: AmplifyS3ClientOptions(identityIDProvider: identityIDProvider),
                dependencies: .test(engine: engine),
                credentialsProvider: credentials
            )
            let options = S3GetURLOptions(bucket: bucket, validateObjectExistence: true)

            let error = try await failure { try await client.getURL(path: path, options: options) }

            assertS3Error(error, expected)
            XCTAssertTrue(engine.requests.isEmpty, "case \(index)")
            XCTAssertEqual(credentials.calls, 0, "case \(index)")
        }
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// An expiry above 7 days logs a warning that S3 refuses such URLs, and is signed anyway.
    ///
    /// - Given: a sink recording every log line; 604,801 seconds, the shortest expiry over 7 days; a random number of
    ///   seconds above that; and the largest expiry, 2^63 seconds, which is `TimeInterval(Int64.max)`
    /// - When:
    ///    - `getURL` is called with each, for a distinctive key
    /// - Then:
    ///    - each URL is signed for its seconds, the largest as 2^63, the value the signer gets
    ///    - each call logs one warning, naming its expiry and S3's 604,800-second limit, and no log line holds the key
    ///
    func testAnExpiryAboveSevenDaysWarnsAndIsSigned() async throws {
        let sink = RecordingLogSink.shared
        let client = try AmplifyS3Client.test()
        let key = "private/secret-\(UUID().uuidString).txt"
        let random = 604_801 + Int.random(in: 0 ..< 1_000_000)
        let cases: [(TimeInterval, String)] = [
            (604_801, "604801"),
            (TimeInterval(random), "\(random)"),
            (TimeInterval(Int64.max), "9223372036854775808")
        ]
        for (expires, seconds) in cases {
            let linesBefore = sink.recorded.count
            let result = try await client.getURL(path: .fromString(key), options: S3GetURLOptions(expires: expires))

            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], seconds)
            XCTAssertEqual(sink.recorded.dropFirst(linesBefore).filter { $0.hasPrefix(urlExpiryWarning) }, [
                "warn AmplifyS3Client: The URL's expiry is \(seconds) seconds, but S3 refuses a presigned URL that is "
                    + "valid for more than 604800 seconds (7 days)."
            ])
        }
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// The 7-day warning is logged only for a URL that is returned, so a call that throws logs none.
    ///
    /// - Given: an expiry of 8 days, 691,200 seconds, a sink recording every log line, and S3 answering a HEAD with a
    ///   bodiless 404
    /// - When:
    ///    - `getURL` is called with it for an empty path, for a `fromOutputs` name that `buckets` does not have, with
    ///      `validateObjectExistence` for a missing object, with a credentials provider that throws, and from a
    ///      cancelled task
    ///    - it is called once more, with nothing to fail
    /// - Then:
    ///    - each of the first calls throws, and logs no warning about the expiry
    ///    - the last returns a URL, and logs one
    ///
    func testTheSevenDayWarningIsLoggedOnlyForAURLThatIsReturned() async throws {
        let sink = RecordingLogSink.shared
        let expiryWarnings = { (offset: Int) in
            sink.recorded.dropFirst(offset).filter { $0.hasPrefix("warn AmplifyS3Client: The URL's expiry is 691200 ") }
        }
        let options = S3GetURLOptions(expires: 8 * 86_400)
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 404))
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: .noRetries,
            dependencies: .test(engine: engine)
        )
        let failingCredentials = try AmplifyS3Client.test(
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        let calls: [(AmplifyS3Client, S3Path, S3GetURLOptions)] = [
            (client, .fromString(""), options),
            (client, .fromString("a.txt"), S3GetURLOptions(expires: options.expires, bucket: .fromOutputs(name: "videos"))),
            (client, .fromString("a.txt"), S3GetURLOptions(expires: options.expires, validateObjectExistence: true)),
            (failingCredentials, .fromString("a.txt"), options)
        ]
        for (index, (caller, path, callOptions)) in calls.enumerated() {
            let linesBefore = sink.recorded.count

            _ = try await failure { try await caller.getURL(path: path, options: callOptions) }

            XCTAssertEqual(expiryWarnings(linesBefore), [], "case \(index)")
        }
        let cancelledBefore = sink.recorded.count
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.getURL(path: .fromString("a.txt"), options: options)
        }
        let cancellation = try await failure { try await cancelled.value }
        XCTAssertTrue(cancellation is CancellationError, "\(cancellation)")
        XCTAssertEqual(expiryWarnings(cancelledBefore), [])

        let signedBefore = sink.recorded.count
        let result = try await client.getURL(path: .fromString("a.txt"), options: options)

        XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], "691200")
        XCTAssertEqual(expiryWarnings(signedBefore), [
            "warn AmplifyS3Client: The URL's expiry is 691200 seconds, but S3 refuses a presigned URL that is valid for "
                + "more than 604800 seconds (7 days)."
        ])
    }

    /// A `defaultURLExpiration` above 7 days logs one warning when the client is created, and a URL signed with it
    /// still logs its own.
    ///
    /// - Given: a sink recording every log line
    /// - When:
    ///    - clients are created with a `defaultURLExpiration` of 604,801 seconds, 2^63 seconds, 604,800.9 seconds
    ///      and 604,800 seconds
    ///    - a client with 604,801 seconds is created with a `configureClient` that turns on acceleration
    ///    - the first client presigns a URL with its default
    /// - Then:
    ///    - creating each of the first two logs one warning, naming the option and its whole seconds, the largest as
    ///      2^63; creating the next two logs none, as rounded down neither is over 604,800 seconds
    ///    - the client with acceleration is refused, and logs no warning
    ///    - the URL logs only `getURL`'s own warning
    ///
    func testADefaultExpiryAboveSevenDaysWarnsWhenTheClientIsCreated() async throws {
        let sink = RecordingLogSink.shared
        let warnings = { (offset: Int) in
            sink.recorded.dropFirst(offset).filter { $0.hasPrefix(defaultExpiryWarning) || $0.hasPrefix(urlExpiryWarning) }
        }
        let warning = { (seconds: String) in
            "warn AmplifyS3Client: defaultURLExpiration is \(seconds) seconds, but S3 refuses a presigned URL that is "
                + "valid for more than 604800 seconds (7 days)."
        }
        let cases: [(TimeInterval, [String])] = [
            (604_801, [warning("604801")]),
            (TimeInterval(Int64.max), [warning("9223372036854775808")]),
            (604_800.9, []),
            (604_800, [])
        ]
        var clients: [AmplifyS3Client] = []
        for (expiry, expected) in cases {
            let linesBefore = sink.recorded.count
            let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(defaultURLExpiration: expiry))

            XCTAssertEqual(warnings(linesBefore), expected, "\(expiry)")
            clients.append(client)
        }

        let refusedBefore = sink.recorded.count
        XCTAssertThrowsError(try AmplifyS3Client.test(options: AmplifyS3ClientOptions(
            defaultURLExpiration: 604_801,
            configureClient: { $0.accelerate = true }
        ))) { error in
            assertValidation(error, "configureClient turned on S3 Transfer Acceleration.")
        }
        XCTAssertEqual(warnings(refusedBefore), [])

        let urlBefore = sink.recorded.count
        let result = try await clients[0].getURL(path: .fromString("a.txt"))

        XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], "604801")
        XCTAssertEqual(warnings(urlBefore), [
            "warn AmplifyS3Client: The URL's expiry is 604801 seconds, but S3 refuses a presigned URL that is valid for "
                + "more than 604800 seconds (7 days)."
        ])
    }

    /// A GET URL is presigned for GetObject and a PUT URL for PutObject.
    ///
    /// - Given: a client
    /// - When:
    ///    - `getURL` is called for "photos/a.jpg" with `.get` and with `.put`
    /// - Then:
    ///    - both are for the key on the default bucket's host, signed with the `host` header only, so any HTTP client
    ///      can use them, and with different signatures
    ///    - the GET URL has the `Bucket` and `Key` query items the SDK's GetObject presign adds; the PUT URL has only the
    ///      signature's items, as the SDK's PutObject presign adds no others
    ///
    func testAPutURLIsPresignedForPutObject() async throws {
        let client = try AmplifyS3Client.test()

        let get = try await client.getURL(path: .fromString("photos/a.jpg"), options: S3GetURLOptions(method: .get))
        let put = try await client.getURL(path: .fromString("photos/a.jpg"), options: S3GetURLOptions(method: .put))

        let signatureItems = [
            "X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date", "X-Amz-Expires", "X-Amz-Signature", "X-Amz-SignedHeaders"
        ]
        for result in [get, put] {
            let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
            XCTAssertEqual(components.percentEncodedPath, "/photos/a.jpg")
            XCTAssertEqual(queryItems(of: result.url)["X-Amz-SignedHeaders"], "host")
        }
        XCTAssertEqual(queryItems(of: get.url).keys.sorted(), (["Bucket", "Key"] + signatureItems).sorted())
        XCTAssertEqual(queryItems(of: get.url)["Bucket"], "my-app-bucket")
        XCTAssertEqual(queryItems(of: get.url)["Key"], "photos/a.jpg")
        XCTAssertEqual(queryItems(of: put.url).keys.sorted(), signatureItems.sorted())
        XCTAssertNotEqual(queryItems(of: get.url)["X-Amz-Signature"], queryItems(of: put.url)["X-Amz-Signature"])
    }

    /// A header that an HTTP interceptor set in `configureClient` adds before signing is signed into the URL, so only a
    /// request that sends it can use the URL.
    ///
    /// - Given: a client whose `configureClient` adds an interceptor that sets `x-amz-expected-bucket-owner` before
    ///   signing
    /// - When:
    ///    - `getURL` presigns a GET and a PUT
    /// - Then:
    ///    - each URL is signed with the `host` header and that one, not the `host` header alone
    ///
    func testAHeaderAConfigureClientInterceptorAddsIsSignedIntoTheURL() async throws {
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.addInterceptorProvider(ExpectedBucketOwnerInterceptorProvider())
        }))

        for method in [S3AccessMethod.get, .put] {
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(method: method))

            XCTAssertEqual(
                queryItems(of: result.url)["X-Amz-SignedHeaders"],
                "host;x-amz-expected-bucket-owner",
                "\(method)"
            )
        }
    }

    /// A key that ends in "/" is signed with it, so the URL is for that key, not the one without the "/".
    ///
    /// - Given: a client whose HTTP engine records requests
    /// - When:
    ///    - `getURL` presigns a GET and a PUT for "photos/"
    /// - Then:
    ///    - each URL is for "/photos/" on the default bucket's host, and the GET URL's `Key` query item is "photos/"
    ///    - no request is sent
    ///
    func testAKeyEndingInASlashIsSignedWithIt() async throws {
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        for method in [S3AccessMethod.get, .put] {
            let result = try await client.getURL(path: .fromString("photos/"), options: S3GetURLOptions(method: method))

            let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com", "\(method)")
            XCTAssertEqual(components.percentEncodedPath, "/photos/", "\(method)")
            if method == .get {
                XCTAssertEqual(queryItems(of: result.url)["Key"], "photos/")
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// `validateObjectExistence` sends one HeadObject for a GET URL, and none for a PUT URL.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose HTTP engine records requests and answers each with 200
    /// - When:
    ///    - `getURL` is called for "a.txt" with `validateObjectExistence`, for a GET and then for a PUT, and then for a
    ///      GET without it
    /// - Then:
    ///    - only the first sends a request: one HEAD of the key on the bucket's regional host, since a HEAD moves no
    ///      data
    ///    - all three URLs are presigned for the acceleration host
    ///
    func testValidateObjectExistenceSendsOneHeadForAGetOnly() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(engine: engine)
        )

        let results = [
            try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(validateObjectExistence: true)),
            try await client.getURL(
                path: .fromString("a.txt"),
                options: S3GetURLOptions(method: .put, validateObjectExistence: true)
            ),
            try await client.getURL(path: .fromString("a.txt"))
        ]

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.head])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt"
        ])
        XCTAssertEqual(results.map(\.url.host), Array(repeating: "my-app-bucket.s3-accelerate.amazonaws.com", count: 3))
    }

    /// A missing object is `.notFound` when `validateObjectExistence` checks it, and no URL is signed.
    ///
    /// - Given: S3 answering the HEAD with a bodiless 404 and a distinctive request ID, a credentials provider that
    ///   counts its calls, and a sink recording every log line
    /// - When:
    ///    - `getURL` is called with `validateObjectExistence` for a distinctive key
    /// - Then:
    ///    - it throws the mapper's `.notFound`, with status 404 and the SDK's `NotFound` code, after one request
    ///    - the credentials were asked once, for the HEAD, so no URL was signed
    ///    - one debug line says the check failed, with the case, status, code and request ID; no error text or log line
    ///      holds the key
    ///
    func testAMissingObjectIsNotFoundAndGetsNoURL() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let key = "private/secret-\(UUID().uuidString).txt"
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 404, headers: ["x-amz-request-id": requestId]))
        let client = try AmplifyS3Client.test(
            options: .noRetries,
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )

        let error = try await failure {
            try await client.getURL(path: .fromString(key), options: S3GetURLOptions(validateObjectExistence: true))
        }

        assertS3Error(error, ExpectedS3Error(
            caseName: "notFound",
            description: "The object or its bucket does not exist. S3 returned HTTP 404 NotFound.",
            suggestion: "Check the path, and the bucket's name and region.",
            statusCode: 404,
            s3ErrorCode: "NotFound"
        ))
        XCTAssertEqual(engine.requests.map(\.method), [.head])
        XCTAssertEqual(credentials.calls, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not check that the object exists: notFound, HTTP 404 NotFound, request \(requestId)."
        ])
        assertNoText(of: error, holds: key)
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// A bodiless 400 from the existence check, which S3 answers a HEAD with for an expired session token or an SSE-C
    /// object, is `.service` with no error code, not `.accessDenied` as a GET's `ExpiredToken` is, and no URL is signed.
    ///
    /// - Given: S3 answering the HEAD with a bodiless 400, no retries, and a credentials provider that counts its calls
    /// - When:
    ///    - `getURL` is called with `validateObjectExistence` for a distinctive key
    /// - Then:
    ///    - it throws `.service`, with status 400 and no error code, whose suggestion names expired credentials, another
    ///      region and SSE-C, after one request
    ///    - the credentials were asked once, for the HEAD, so no URL was signed, and no error text holds the key
    ///
    func testABodiless400FromTheCheckIsAServiceErrorWithNoCode() async throws {
        let key = "private/secret-\(UUID().uuidString).txt"
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 400))
        let client = try AmplifyS3Client.test(
            options: .noRetries,
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )

        let error = try await failure {
            try await client.getURL(path: .fromString(key), options: S3GetURLOptions(validateObjectExistence: true))
        }

        assertS3Error(error, ExpectedS3Error(
            caseName: "service",
            description: "S3 refused the request. S3 returned HTTP 400 with no error code.",
            suggestion: "S3 sent no error code (a HEAD response never has one); a 400 without one usually means expired "
                + "or invalid credentials, a request signed for another region, or an object encrypted with a "
                + "customer-provided key (SSE-C), which AmplifyS3Client can't read. Check the credentials provider, the "
                + "device clock, the bucket's region and the object's encryption.",
            statusCode: 400,
            s3ErrorCode: nil
        ))
        XCTAssertEqual(engine.requests.map(\.method), [.head])
        XCTAssertEqual(credentials.calls, 1)
        assertNoText(of: error, holds: key)
    }

    /// `validateObjectExistence` checks the bucket and key the URL is for, and an identity path asks for the identity
    /// ID once.
    ///
    /// - Given: a client whose default bucket is in us-east-1, with a `buckets` entry "archive" in ap-south-1, whose
    ///   identity ID provider answers "us-east-1:identity-1" and counts its calls, and whose HTTP engine records
    ///   requests and answers each with 200
    /// - When:
    ///    - `getURL` is called with `validateObjectExistence` for `fromIdentityID { "private/\($0)/a.txt" }` on the
    ///      "archive" bucket
    /// - Then:
    ///    - one HEAD is sent, to the "my-archive" host in ap-south-1 for the key with the identity ID, signed for
    ///      ap-south-1
    ///    - the URL is for the same host and key, signed for ap-south-1, and the identity ID provider was called once
    ///
    func testValidateObjectExistenceChecksTheURLsBucketAndKey() async throws {
        let identityCalls = Counter()
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine)
        )

        let result = try await client.getURL(
            path: .fromIdentityID { "private/\($0)/a.txt" },
            options: S3GetURLOptions(bucket: .fromOutputs(name: "archive"), validateObjectExistence: true)
        )

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.head])
        let head = try XCTUnwrap(requests.first?.destination.url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)
        })
        XCTAssertEqual(head.host, "my-archive.s3.ap-south-1.amazonaws.com")
        XCTAssertEqual(head.path, "/private/us-east-1:identity-1/a.txt")
        let authorization = requests.first?.headers.value(for: "Authorization") ?? ""
        XCTAssertTrue(authorization.contains("/ap-south-1/s3/aws4_request"), authorization)
        let url = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(url.host, "my-archive.s3.ap-south-1.amazonaws.com")
        XCTAssertEqual(url.path, "/private/us-east-1:identity-1/a.txt")
        XCTAssertEqual(
            queryItems(of: result.url)["X-Amz-Credential"].map(credentialScope),
            "AKIDEXAMPLE/ap-south-1/s3/aws4_request"
        )
        XCTAssertEqual(identityCalls.value, 1)
    }

    /// The existence check comes before the URL's endpoint is resolved, so with acceleration on, an endpoint the rules
    /// refuse only for acceleration fails after the HeadObject, and a missing object is `.notFound` first.
    ///
    /// - Given: a `fromBucketInfo` bucket "my.dotted.bucket", which acceleration can't address, and two clients with no
    ///   retries, whose HTTP engines answer the HEAD with a bodiless 404 and with 200
    /// - When:
    ///    - each presigns an accelerated GET with `validateObjectExistence`
    /// - Then:
    ///    - each sends one HEAD, path-style to the bucket's regional host, never accelerated
    ///    - the first throws `.notFound`, and the second the endpoint rules' `.configuration`
    ///
    func testTheExistenceCheckComesBeforeTheAcceleratedEndpoint() async throws {
        let dotted = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my.dotted.bucket", region: "us-east-1"))
        let options = S3GetURLOptions(bucket: dotted, validateObjectExistence: true, useAccelerateEndpoint: true)
        let missingEngine = CapturingHTTPClient(respond: S3Responses.respond(status: 404))
        let missing = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: missingEngine))
        let foundEngine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let found = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: foundEngine))

        let notFound = try await failure { try await missing.getURL(path: .fromString("a.txt"), options: options) }
        let refused = try await failure { try await found.getURL(path: .fromString("a.txt"), options: options) }

        for engine in [missingEngine, foundEngine] {
            XCTAssertEqual(engine.requests.map(\.method), [.head])
            XCTAssertEqual(engine.requests.map { $0.destination.url?.absoluteString }, [
                "https://s3.us-east-1.amazonaws.com/my.dotted.bucket/a.txt"
            ])
        }
        XCTAssertEqual((notFound as? S3Error)?.caseName, "notFound")
        assertS3Error(refused, ExpectedS3Error(
            caseName: "configuration",
            description: "No S3 endpoint fits this request: Path-style addressing cannot be used with S3 Accelerate.",
            suggestion: "Turn off useAccelerateEndpoint for this bucket: S3 Transfer Acceleration cannot be used with "
                + "path-style addressing or a bucket name that contains a dot."
        ))
    }

    /// The bucket option picks the host and signing region, and acceleration comes from the option or the client.
    ///
    /// - Given: a client whose default bucket is in us-east-1, with a `buckets` entry "archive" in ap-south-1, and a
    ///   second client with `useAccelerateEndpoint` on
    /// - When:
    ///    - the first presigns with no bucket, a `fromBucketInfo` bucket in eu-west-1, "archive", acceleration on, and
    ///      the eu-west-1 bucket with acceleration on; the second presigns with acceleration inherited and turned off
    /// - Then:
    ///    - each URL is for its bucket's regional host, or the acceleration host, and is signed for the bucket's region
    ///
    func testTheBucketAndAccelerationPickTheHost() async throws {
        let plain = try AmplifyS3Client.test(configuration: configuration)
        let accelerated = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true)
        )
        let photos = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1"))
        let cases: [(AmplifyS3Client, S3GetURLOptions, String, String)] = [
            (plain, S3GetURLOptions(), "my-app-bucket.s3.us-east-1.amazonaws.com", "us-east-1"),
            (plain, S3GetURLOptions(bucket: photos), "my-photos.s3.eu-west-1.amazonaws.com", "eu-west-1"),
            (plain, S3GetURLOptions(bucket: .fromOutputs(name: "archive")), "my-archive.s3.ap-south-1.amazonaws.com", "ap-south-1"),
            (plain, S3GetURLOptions(useAccelerateEndpoint: true), "my-app-bucket.s3-accelerate.amazonaws.com", "us-east-1"),
            (plain, S3GetURLOptions(bucket: photos, useAccelerateEndpoint: true), "my-photos.s3-accelerate.amazonaws.com", "eu-west-1"),
            (accelerated, S3GetURLOptions(), "my-app-bucket.s3-accelerate.amazonaws.com", "us-east-1"),
            (accelerated, S3GetURLOptions(useAccelerateEndpoint: false), "my-app-bucket.s3.us-east-1.amazonaws.com", "us-east-1")
        ]
        for (index, (client, options, host, region)) in cases.enumerated() {
            let result = try await client.getURL(path: .fromString("a.txt"), options: options)

            XCTAssertEqual(result.url.host, host, "case \(index)")
            XCTAssertEqual(
                queryItems(of: result.url)["X-Amz-Credential"].map(credentialScope),
                "AKIDEXAMPLE/\(region)/s3/aws4_request",
                "case \(index)"
            )
        }
    }

    /// A session token is re-encoded with `.alphanumerics`, as V2 does, so `+`, `/` and `=` stay escaped.
    ///
    /// - Given: temporary credentials whose session token holds `+`, `/` and `=`, and `-`, `_`, `.` and `~`, which the
    ///   signer leaves unescaped
    /// - When:
    ///    - `getURL` presigns a GET and a PUT
    /// - Then:
    ///    - each URL's `X-Amz-Security-Token` has every character but letters and digits percent-encoded, and decodes to
    ///      the token; the access key is the temporary one, and only the `host` header is signed
    ///
    func testASessionTokenIsReencodedWithAlphanumerics() async throws {
        let token = "IQoJb3+Jp/Z2l=uX-2_V.j~E=="
        let client = try AmplifyS3Client.test(credentialsProvider: TemporaryCredentialsProvider(sessionToken: token))

        for method in [S3AccessMethod.get, .put] {
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(method: method))

            XCTAssertEqual(
                percentEncodedQueryItem("X-Amz-Security-Token", of: result.url),
                "IQoJb3%2BJp%2FZ2l%3DuX%2D2%5FV%2Ej%7EE%3D%3D"
            )
            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Security-Token"], token)
            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Credential"].map(credentialScope), "ASIAEXAMPLE/us-east-1/s3/aws4_request")
            XCTAssertEqual(queryItems(of: result.url)["X-Amz-SignedHeaders"], "host")
        }
    }

    /// Credentials without a session token still give a URL; V2 throws for them.
    ///
    /// - Given: a client whose credentials have an access key and a secret but no session token
    /// - When:
    ///    - `getURL` presigns a GET and a PUT
    /// - Then:
    ///    - each URL is signed, with no `X-Amz-Security-Token`
    ///
    func testCredentialsWithoutASessionTokenStillGiveAURL() async throws {
        let client = try AmplifyS3Client.test(credentialsProvider: TestCredentialsProvider())

        for method in [S3AccessMethod.get, .put] {
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(method: method))

            XCTAssertNotNil(queryItems(of: result.url)["X-Amz-Signature"])
            XCTAssertNil(queryItems(of: result.url)["X-Amz-Security-Token"])
        }
    }

    /// The scheme's default port is removed, as V2 does; the SDK keeps one from an endpoint set in `configureClient`.
    ///
    /// - Given: a client whose `configureClient` sets the endpoint "https://s3.us-east-1.amazonaws.com:443"
    /// - When:
    ///    - the SDK presigns a GET with the client's configuration, and `getURL` presigns one
    /// - Then:
    ///    - the SDK's URL has port 443, so the configuration keeps `configureClient`'s endpoint
    ///    - the client's URL has the bucket's host, the key's path and the expiry, with no port
    ///
    func testTheDefaultPortIsRemoved() async throws {
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.endpoint = "https://s3.us-east-1.amazonaws.com:443"
        }))
        let sdkConfiguration = client.core.context.clients.configuration(for: ServiceClientCache.Key(
            region: "us-east-1",
            accelerate: false
        ))
        let sdkURL = try await GetObjectInput(bucket: "my-app-bucket", key: "a.txt")
            .presignURL(config: sdkConfiguration, expiration: 900)

        let result = try await client.getURL(path: .fromString("a.txt"))

        XCTAssertEqual(sdkURL?.port, 443)
        let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        XCTAssertNil(components.port)
        XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(components.percentEncodedPath, "/a.txt")
        XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], "900")
    }

    /// A port other than the scheme's default is kept, so a URL for a `configureClient` endpoint on one, such as a
    /// local S3-compatible server's, goes to that port.
    ///
    /// - Given: a client whose `configureClient` sets the endpoint "http://localhost:4566" and path-style addressing
    /// - When:
    ///    - `getURL` presigns a GET and a PUT for "a.txt"
    /// - Then:
    ///    - each URL is an HTTP URL for "localhost" on port 4566, with the bucket and the key in its path, the expiry
    ///      and a signature
    ///
    func testAPortOtherThanTheDefaultIsKept() async throws {
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.endpoint = "http://localhost:4566"
            configuration.forcePathStyle = true
        }))

        for method in [S3AccessMethod.get, .put] {
            let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(method: method))

            let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.scheme, "http", "\(method)")
            XCTAssertEqual(components.host, "localhost", "\(method)")
            XCTAssertEqual(components.port, 4_566, "\(method)")
            XCTAssertEqual(components.percentEncodedPath, "/my-app-bucket/a.txt", "\(method)")
            XCTAssertEqual(queryItems(of: result.url)["X-Amz-Expires"], "900", "\(method)")
            XCTAssertNotNil(queryItems(of: result.url)["X-Amz-Signature"], "\(method)")
        }
    }

    /// The normalisation re-encodes a token's raw `+`, `/` and `=`, removes only the scheme's default port, and leaves
    /// the rest.
    ///
    /// - Given: an HTTPS URL on port 443 with a token holding a raw `+`; HTTP URLs on ports 80, 9000 and 443 with no
    ///   token; the HTTPS URL on port 443 with its scheme in upper case; and an HTTPS URL with neither a port nor a
    ///   token
    /// - When:
    ///    - each is normalised
    /// - Then:
    ///    - the token is percent-encoded in place
    ///    - port 443 on HTTPS, whatever the scheme's case, and port 80 on HTTP are gone, as V2 removes them; ports 9000
    ///      and 443 on HTTP stay
    ///    - the other query items and the path are as they were
    ///
    func testTheNormalisationReencodesTheTokenAndRemovesOnlyTheDefaultPort() throws {
        let cases = [
            (
                "https://my-app-bucket.s3.us-east-1.amazonaws.com:443/a%20b.txt?Key=a%20b.txt&X-Amz-Security-Token=ab+c/d=&X-Amz-Signature=abc",
                "https://my-app-bucket.s3.us-east-1.amazonaws.com/a%20b.txt?Key=a%20b.txt&X-Amz-Security-Token=ab%2Bc%2Fd%3D&X-Amz-Signature=abc"
            ),
            (
                "http://localhost:80/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc",
                "http://localhost/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc"
            ),
            (
                "http://localhost:9000/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc",
                "http://localhost:9000/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc"
            ),
            (
                "http://localhost:443/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc",
                "http://localhost:443/my-app-bucket/a.txt?X-Amz-Expires=900&X-Amz-Signature=abc"
            ),
            (
                "HTTPS://my-app-bucket.s3.us-east-1.amazonaws.com:443/a.txt?X-Amz-Signature=abc",
                "HTTPS://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt?X-Amz-Signature=abc"
            ),
            (
                "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt?X-Amz-Signature=abc",
                "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt?X-Amz-Signature=abc"
            )
        ]
        for (url, expected) in cases {
            let normalized = try XCTUnwrap(Presigner.normalized(XCTUnwrap(URL(string: url))))
            XCTAssertEqual(normalized.absoluteString, expected)
        }
    }

    /// A URL the SDK cannot build is `.configuration`, pointing at `configureClient`, since retrying can't help, and
    /// nothing holds the key.
    ///
    /// - Given: a client whose `configureClient` adds an interceptor that gives the presigned request a path without a
    ///   leading "/", so the SDK has no URL for it, and a sink recording every log line
    /// - When:
    ///    - `getURL` is called for a distinctive key
    /// - Then:
    ///    - it throws `.configuration` saying the client could not create the URL, with a suggestion to check the
    ///      endpoint and interceptors set in `configureClient`, and `Presigner.UnreadableURL` underneath
    ///    - one debug line names the action and the case; no error text or log line holds the key
    ///
    func testAURLTheSDKCannotBuildIsAConfigurationError() async throws {
        let sink = RecordingLogSink.shared
        let key = "private/secret-\(UUID().uuidString).txt"
        let client = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.httpInterceptorProviders = [RelativePathInterceptorProvider()]
        }))
        let linesBefore = sink.recorded.count

        let error = try await failure { try await client.getURL(path: .fromString(key)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "configuration",
            description: "The client could not create the URL.",
            suggestion: "Check the endpoint and any HTTP interceptors set in configureClient: the S3 SDK could not build a "
                + "URL with them."
        ))
        guard case .configuration(_, _, let underlying) = error as? S3Error else {
            return XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(underlying is Presigner.UnreadableURL, "\(String(describing: underlying))")
        XCTAssertEqual(sink.recorded.dropFirst(linesBefore).filter { $0.contains("create the URL") }, [
            "debug AmplifyS3Client: Could not create the URL: configuration."
        ])
        assertNoText(of: error, holds: key)
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// A failure of the credentials provider while signing is `.credentials`, and nothing is sent.
    ///
    /// - Given: a client whose credentials provider throws, whose HTTP engine records requests, and a sink recording
    ///   every log line
    /// - When:
    ///    - `getURL` is called
    /// - Then:
    ///    - it throws `.credentials` with the provider's error underneath, and no request is sent
    ///    - one debug line says the URL could not be created, with the case
    ///
    func testACredentialsProviderFailureIsCredentials() async throws {
        let sink = RecordingLogSink.shared
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(
            dependencies: .test(engine: engine),
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        let linesBefore = sink.recorded.count

        let error = try await failure { try await client.getURL(path: .fromString("a.txt")) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "credentials",
            description: "The credentials provider could not provide credentials.",
            suggestion: "Check the credentials provider passed to AmplifyS3Client, or the resolver set in "
                + "configureClient; the underlying error is the one it threw."
        ))
        guard case .credentials(_, _, let underlying) = error as? S3Error else {
            return XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(underlying is FixtureError, "\(String(describing: underlying))")
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(sink.recorded.dropFirst(linesBefore).filter { $0.contains("create the URL") }, [
            "debug AmplifyS3Client: Could not create the URL: credentials."
        ])
    }

    /// A credentials resolver set in `configureClient` signs the URL as the client's credentials: its failure is
    /// `.credentials`, and a cancel while it resolves stops the call.
    ///
    /// - Given: a client whose `configureClient` sets a credentials resolver that throws, and a second whose resolver
    ///   holds its answer until the test lets it go; both HTTP engines record requests
    /// - When:
    ///    - the first presigns a GET
    ///    - the second presigns a GET, and its task is cancelled while the resolver is held
    /// - Then:
    ///    - the first throws `.credentials` naming the resolver, with its error underneath
    ///    - the second throws `CancellationError`, so it returns no URL
    ///    - neither sends a request
    ///
    func testAResolverSetInConfigureClientSignsAsTheClientsCredentials() async throws {
        let failingEngine = CapturingHTTPClient()
        let failing = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.awsCredentialIdentityResolver = FoundationToSDKCredentialsAdapter(
                    provider: FailingCredentialsProvider(error: FixtureError())
                )
            }),
            dependencies: .test(engine: failingEngine)
        )

        let error = try await failure { try await failing.getURL(path: .fromString("a.txt")) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "credentials",
            description: "The credentials provider could not provide credentials.",
            suggestion: "Check the credentials provider passed to AmplifyS3Client, or the resolver set in "
                + "configureClient; the underlying error is the one it threw."
        ))
        XCTAssertTrue((error as? S3Error)?.underlyingError is FixtureError, "\(error)")
        XCTAssertTrue(failingEngine.requests.isEmpty)

        let gate = Gate()
        let provider = ScriptedCredentialsProvider(gate: gate)
        let heldEngine = CapturingHTTPClient()
        let held = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.awsCredentialIdentityResolver = FoundationToSDKCredentialsAdapter(provider: provider)
            }),
            dependencies: .test(engine: heldEngine)
        )
        let signed = Task { try await held.getURL(path: .fromString("a.txt")) }
        let resolving = await waitUntil { provider.calls == 1 }
        XCTAssertTrue(resolving)
        signed.cancel()
        await gate.open()

        let cancelled = try await failure { try await signed.value }

        XCTAssertTrue(cancelled is CancellationError, "\(cancelled)")
        XCTAssertTrue(heldEngine.requests.isEmpty)
    }

    /// A cancelled task signs and sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `getURL`, on a client whose credentials provider and identity
    ///   ID provider count their calls, and whose HTTP engine records requests
    /// - When:
    ///    - it presigns for a string path, for an identity path, and with `validateObjectExistence`
    /// - Then:
    ///    - each throws `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSignsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let calls: [(S3Path, S3GetURLOptions)] = [
            (.fromString("a.txt"), S3GetURLOptions()),
            (.fromIdentityID { "private/\($0)/a.txt" }, S3GetURLOptions()),
            (.fromString("a.txt"), S3GetURLOptions(validateObjectExistence: true))
        ]
        for (path, options) in calls {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.getURL(path: path, options: options)
            }
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A cancel that lands mid-call, while the HEAD is in flight or while the credentials are asked for the URL, throws
    /// `CancellationError` and returns no URL, but does not undo what was already sent or asked.
    ///
    /// - Given: a client whose HTTP engine holds the HEAD's answer until the test lets it go, and a second client whose
    ///   credentials provider holds its answer the same way; both count their requests and credentials calls
    /// - When:
    ///    - the first presigns a GET with `validateObjectExistence`, and the second a GET; each task is cancelled while
    ///      its call is held, and then the call is let go
    /// - Then:
    ///    - both throw `CancellationError`
    ///    - the first sent one HEAD and asked for credentials once, to sign it; the second sent nothing and asked for
    ///      credentials once
    ///
    func testACancelMidCallThrowsCancellationError() async throws {
        let headGate = Gate()
        let headCredentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: { request in
            await headGate.wait()
            return try await CapturingHTTPClient.ok()(request)
        })
        let checking = try AmplifyS3Client.test(
            dependencies: .test(engine: engine),
            credentialsProvider: headCredentials
        )
        let options = S3GetURLOptions(validateObjectExistence: true)
        let checked = Task { try await checking.getURL(path: .fromString("a.txt"), options: options) }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)
        checked.cancel()
        await headGate.open()

        let checkError = try await failure { try await checked.value }

        XCTAssertTrue(checkError is CancellationError, "\(checkError)")
        XCTAssertEqual(engine.requests.map(\.method), [.head])
        XCTAssertEqual(headCredentials.calls, 1)

        let credentialsGate = Gate()
        let credentials = ScriptedCredentialsProvider(gate: credentialsGate)
        let signingEngine = CapturingHTTPClient()
        let signing = try AmplifyS3Client.test(
            dependencies: .test(engine: signingEngine),
            credentialsProvider: credentials
        )
        let signed = Task { try await signing.getURL(path: .fromString("a.txt")) }
        let asked = await waitUntil { credentials.calls == 1 }
        XCTAssertTrue(asked)
        signed.cancel()
        await credentialsGate.open()

        let signError = try await failure { try await signed.value }

        XCTAssertTrue(signError is CancellationError, "\(signError)")
        XCTAssertTrue(signingEngine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 1)
    }

    /// Acceleration for a bucket whose name contains a dot is `.configuration`, with nothing signed.
    ///
    /// - Given: a client whose credentials provider counts its calls, and a `fromBucketInfo` bucket "my.dotted.bucket"
    /// - When:
    ///    - `getURL` is called for it with acceleration on, and then off
    /// - Then:
    ///    - the first throws the endpoint rules' `.configuration`, with the acceleration suggestion, before the
    ///      credentials are asked
    ///    - the second gives a path-style URL on the regional host
    ///
    func testAnAcceleratedDottedBucketIsAConfigurationError() async throws {
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(credentialsProvider: credentials)
        let dotted = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my.dotted.bucket", region: "us-east-1"))

        let error = try await failure {
            try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(bucket: dotted, useAccelerateEndpoint: true))
        }

        assertS3Error(error, ExpectedS3Error(
            caseName: "configuration",
            description: "No S3 endpoint fits this request: Path-style addressing cannot be used with S3 Accelerate.",
            suggestion: "Turn off useAccelerateEndpoint for this bucket: S3 Transfer Acceleration cannot be used with "
                + "path-style addressing or a bucket name that contains a dot."
        ))
        XCTAssertEqual(credentials.calls, 0)

        let result = try await client.getURL(path: .fromString("a.txt"), options: S3GetURLOptions(bucket: dotted))
        let components = try XCTUnwrap(URLComponents(url: result.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "s3.us-east-1.amazonaws.com")
        XCTAssertEqual(components.percentEncodedPath, "/my.dotted.bucket/a.txt")
    }

    // MARK: - Helpers

    /// What `body` throws; fails the test if it returns.
    private func failure(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> S3GetURLResult
    ) async throws -> Error {
        do {
            let result = try await body()
            XCTFail("Expected an error, not \(result)", file: file, line: line)
        } catch {
            return error
        }
        throw FixtureError()
    }

    /// Fails unless `expiresAt` is `seconds` after a time from `start` to `end`, rounded down to the whole second.
    private func assertExpiresAt(
        _ result: S3GetURLResult,
        seconds: TimeInterval,
        from start: Date,
        to end: Date,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(result.expiresAt, wholeSecond(of: start).addingTimeInterval(seconds), file: file, line: line)
        XCTAssertLessThanOrEqual(result.expiresAt, end.addingTimeInterval(seconds), file: file, line: line)
    }

    /// The start of the second that `date` is in.
    private func wholeSecond(of date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    /// Returns once a new second has begun.
    private func sleepIntoTheNextSecond() async throws {
        let next = wholeSecond(of: Date()).addingTimeInterval(1)
        while Date() < next {
            try await Task.sleep(nanoseconds: UInt64(max(next.timeIntervalSinceNow, 0.001) * 1_000_000_000))
        }
    }

    /// A `fromBucketInfo` bucket in us-east-1 with a new name, whose host no other test has sent to.
    private func newBucket() -> S3Bucket {
        .fromBucketInfo(S3BucketInfo(bucketName: "expiry-\(UUID().uuidString.lowercased())", region: "us-east-1"))
    }

    /// The URL's `X-Amz-Date`: the whole second, in UTC, that it was signed in.
    private func signingSecond(of url: URL) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return queryItems(of: url)["X-Amz-Date"].flatMap(formatter.date(from:))
    }

    /// The URL's query items by name, decoded.
    private func queryItems(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    /// The percent-encoded value of the URL's query item `name`.
    private func percentEncodedQueryItem(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems?.first { $0.name == name }?.value
    }

    /// An `X-Amz-Credential` without its date: "<access key>/<region>/s3/aws4_request".
    private func credentialScope(_ credential: String) -> String {
        var parts = credential.split(separator: "/").map(String.init)
        if parts.count == 5 {
            parts.remove(at: 1)
        }
        return parts.joined(separator: "/")
    }

    /// Fails if the description or suggestion of `error`, or its `String(describing:)` with the error underneath, holds
    /// `secret`.
    private func assertNoText(of error: Error, holds secret: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let s3Error = error as? S3Error else {
            return XCTFail("Not an S3Error: \(error)", file: file, line: line)
        }
        for text in [s3Error.errorDescription, s3Error.recoverySuggestion, String(describing: s3Error)] {
            XCTAssertFalse(text.contains(secret), text, file: file, line: line)
        }
    }
}

/// Temporary credentials with a session token, valid for an hour.
private struct TemporaryCredentials: AWSTemporaryCredentials {
    let accessKeyId = "ASIAEXAMPLE"
    let secretAccessKey = "secret"
    let sessionToken: String
    let expiration = Date().addingTimeInterval(3_600)
}

/// Resolves `TemporaryCredentials` with `sessionToken`.
private struct TemporaryCredentialsProvider: AWSCredentialsProvider {
    let sessionToken: String

    func resolve() async throws -> AWSCredentials {
        TemporaryCredentials(sessionToken: sessionToken)
    }
}

/// Adds `ExpectedBucketOwnerInterceptor` to every SDK operation.
private struct ExpectedBucketOwnerInterceptorProvider: HttpInterceptorProvider {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        ExpectedBucketOwnerInterceptor<InputType, OutputType>()
    }
}

/// Sets `x-amz-expected-bucket-owner` on the request before it is signed, as an app's own interceptor might.
private struct ExpectedBucketOwnerInterceptor<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    func modifyBeforeSigning(context: some MutableRequest<InputType, HTTPRequest>) async throws {
        let request = context.getRequest().toBuilder()
            .withHeader(name: "x-amz-expected-bucket-owner", value: "test-account")
            .build()
        context.updateRequest(updated: request)
    }
}

/// Adds `RelativePathInterceptor` to every SDK operation.
private struct RelativePathInterceptorProvider: HttpInterceptorProvider {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        RelativePathInterceptor<InputType, OutputType>()
    }
}

/// Gives the signed request a path without a leading "/", which no URL with a host can have.
private struct RelativePathInterceptor<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    func modifyBeforeTransmit(context: some MutableRequest<InputType, HTTPRequest>) async throws {
        context.updateRequest(updated: context.getRequest().toBuilder().withPath("relative").build())
    }
}
