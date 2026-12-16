//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import Foundation
import SmithyHTTPAPI
import XCTest

final class GetPropertiesTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// The request is one HeadObject for the bucket and the key as given, and nothing else.
    ///
    /// - Given: a client whose S3 calls are scripted, answering HeadObject with an output that has no field set, not
    ///   even a metadata map
    /// - When:
    ///    - `getProperties` is called for "photos/a b.jpg" with the default options
    /// - Then:
    ///    - one HeadObject is sent, for the default bucket and the key byte for byte, with every other field unset
    ///    - the item has the key as its path, no other value, and empty metadata
    ///
    func testGetPropertiesSendsOneHeadObjectForTheBucketAndKey() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput() }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let item = try await client.getProperties(path: .fromString("photos/a b.jpg"))

        XCTAssertEqual(scripted.operations, ["HeadObject"])
        let input = try XCTUnwrap(scripted.inputs("HeadObject", as: HeadObjectInput.self).first)
        // The debug description has every field but the SSE-C key, which it redacts.
        XCTAssertEqual(
            String(reflecting: input),
            String(reflecting: HeadObjectInput(bucket: "my-app-bucket", key: "photos/a b.jpg"))
        )
        XCTAssertNil(input.sseCustomerKey)
        XCTAssertEqual(item, S3Item(path: "photos/a b.jpg"))
        scripted.assertConsumed()
    }

    /// Every field of the item comes from S3's HEAD response, through the SDK.
    ///
    /// - Given: S3 answering the HEAD with a 5 TiB Content-Length, Last-Modified, a quoted multipart ETag,
    ///   Content-Type, two `x-amz-meta-` headers, `x-amz-version-id`, and headers the item has no field for
    /// - When:
    ///    - `getProperties` is called for "photos/a.jpg"
    /// - Then:
    ///    - one HEAD is sent to the default bucket's host for the key
    ///    - the item has the key, the size as `Int64`, the date, the ETag with its quotes, the content type, the two
    ///      metadata entries without their prefix, and the version ID; the other headers are not metadata
    ///
    func testGetPropertiesReadsEveryFieldFromTheResponse() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: [
            "Content-Length": "5497558138880",
            "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT",
            "ETag": "\"3858f62230ac3c915f300c664312c11f-9\"",
            "Content-Type": "image/jpeg",
            "x-amz-meta-color": "blue",
            "x-amz-meta-camera-model": "X100",
            "x-amz-version-id": "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo",
            "x-amz-server-side-encryption": "AES256",
            "x-amz-request-id": "REQUEST1",
            "Cache-Control": "max-age=60",
            "Accept-Ranges": "bytes"
        ]))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.getProperties(path: .fromString("photos/a.jpg"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.head])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/a.jpg"
        ])
        XCTAssertEqual(item, S3Item(
            path: "photos/a.jpg",
            size: 5_497_558_138_880,
            lastModified: Date(timeIntervalSince1970: 1_445_412_480),
            eTag: "\"3858f62230ac3c915f300c664312c11f-9\"",
            contentType: "image/jpeg",
            metadata: ["color": "blue", "camera-model": "X100"],
            versionID: "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo"
        ))
    }

    /// Metadata headers are read in whatever case the response names them, as a server other than S3 may.
    ///
    /// - Given: a response with `X-Amz-Meta-Color`, `x-amz-meta-camera-model` and `X-AMZ-META-Lens`, as an
    ///   S3-compatible server, or a proxy that re-cases names, can send them, and an `X-Amz-Request-Id`
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - the metadata has the three, their names in lowercase, and nothing else
    ///
    func testMetadataHeadersAreReadInAnyCase() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: [
            "Content-Length": "0",
            "X-Amz-Meta-Color": "blue",
            "x-amz-meta-camera-model": "X100",
            "X-AMZ-META-Lens": "35mm",
            "X-Amz-Request-Id": "REQUEST1"
        ]))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.getProperties(path: .fromString("photos/a.jpg"))

        XCTAssertEqual(item.metadata, ["color": "blue", "camera-model": "X100", "lens": "35mm"])
    }

    /// Metadata values are as S3 sends them: a non-ASCII value stays RFC 2047-encoded, as the doc says.
    ///
    /// - Given: a response with `x-amz-meta-caption: =?UTF-8?B?Q2Fmw6k=?=`, as S3 sends a value of "Café", and
    ///   `x-amz-missing-meta: 1`, as S3 sends for metadata it can't put in a header
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - the metadata is the caption with its value as sent, and nothing else
    ///
    func testMetadataValuesAreAsS3SendsThem() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: [
            "Content-Length": "0",
            "x-amz-meta-caption": "=?UTF-8?B?Q2Fmw6k=?=",
            "x-amz-missing-meta": "1"
        ]))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.getProperties(path: .fromString("photos/a.jpg"))

        XCTAssertEqual(item.metadata, ["caption": "=?UTF-8?B?Q2Fmw6k=?="])
    }

    /// A response without the optional headers gives `nil` fields and empty metadata.
    ///
    /// - Given: S3 answering the HEAD with only `Content-Length: 0`, and then with no headers at all
    /// - When:
    ///    - `getProperties` is called for each
    /// - Then:
    ///    - the first item has size 0 and the second no size; neither has a date, an ETag, a content type, metadata or
    ///      a version ID
    ///
    func testAResponseWithoutTheOptionalHeadersGivesNils() async throws {
        let cases: [([String: String], S3Item)] = [
            (["Content-Length": "0"], S3Item(path: "a.txt", size: 0)),
            ([:], S3Item(path: "a.txt"))
        ]
        for (headers, expected) in cases {
            let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: headers))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
            let item = try await client.getProperties(path: .fromString("a.txt"))
            XCTAssertEqual(item, expected, "\(headers)")
        }
    }

    /// Header values that aren't a size or a date give no value, where the SDK would give a size of 0, from the
    /// default region's SDK client and from another region's.
    ///
    /// - Given: S3 answering the HEAD with `Last-Modified: yesterday` and a Content-Length of "twelve", "-1", or one
    ///   past `Int64.max`
    /// - When:
    ///    - `getProperties` is called for each, for the default bucket and for the "archive" entry in eu-west-1
    /// - Then:
    ///    - no item has a size or a date
    ///
    func testUnreadableHeadersGiveNoValue() async throws {
        for contentLength in ["twelve", "-1", "9223372036854775808"] {
            let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: [
                "Content-Length": contentLength,
                "Last-Modified": "yesterday"
            ]))
            let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(engine: engine))

            for bucket in [nil, S3Bucket.fromOutputs(name: "archive")] {
                let options = S3GetPropertiesOptions(bucket: bucket)
                let item = try await client.getProperties(path: .fromString("a.txt"), options: options)
                XCTAssertEqual(item, S3Item(path: "a.txt"), "\(contentLength), \(String(describing: bucket))")
            }
            XCTAssertEqual(engine.requests.map { $0.destination.host }, [
                "my-app-bucket.s3.us-east-1.amazonaws.com",
                "my-archive.s3.eu-west-1.amazonaws.com"
            ])
        }
    }

    /// The size is read from the response, though `configureClient` replaces the SDK configuration's interceptors.
    ///
    /// - Given: a client whose `configureClient` sets `httpInterceptorProviders` to none, and S3 answering the HEAD
    ///   with `Content-Length: twelve`
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - the item has no size, not the SDK's 0: the client adds its interceptor after `configureClient`
    ///
    func testAConfigureClientThatReplacesTheInterceptorsKeepsTheSizeRead() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, headers: ["Content-Length": "twelve"]))
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { $0.httpInterceptorProviders = [] }),
            dependencies: .test(engine: engine)
        )

        let item = try await client.getProperties(path: .fromString("a.txt"))

        XCTAssertEqual(item, S3Item(path: "a.txt"))
    }

    /// The size is the response's own, not the SDK's `Int`, which can't hold 2 GiB or more on arm64_32 and gives 0
    /// there. CI can't run arm64_32, so a scripted HeadObject stands in for that SDK.
    ///
    /// - Given: a client whose HeadObject is scripted to record a response with `Content-Length: 3221225472`, 3 GiB,
    ///   and to return an output whose `contentLength` is 0, as the SDK does on arm64_32
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - the item's size is 3 GiB
    ///
    func testTheSizeIsTheResponsesNotTheSDKsInt() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectRecorder.current?.record(HeadObjectHeaders(Headers(["Content-Length": "3221225472"])))
            return HeadObjectOutput(contentLength: 0)
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let item = try await client.getProperties(path: .fromString("video.mp4"))

        XCTAssertEqual(item, S3Item(path: "video.mp4", size: 3_221_225_472))
        scripted.assertConsumed()
    }

    /// Calls that run at the same time each get their own response's size.
    ///
    /// - Given: S3 answering a HEAD for "a.txt" with `Content-Length: 1` and one for "b.txt" with
    ///   `Content-Length: twelve`, each held until both are in flight
    /// - When:
    ///    - `getProperties` is called for both at once
    /// - Then:
    ///    - "a.txt" has size 1, and "b.txt" none
    ///
    func testConcurrentCallsGetTheirOwnSizes() async throws {
        let gate = Gate()
        let engine = CapturingHTTPClient(respond: { request in
            await gate.wait()
            let contentLength = request.path.hasSuffix("/a.txt") ? "1" : "twelve"
            return HTTPResponse(headers: Headers(["Content-Length": contentLength]), body: .noStream, statusCode: .ok)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        async let first = client.getProperties(path: .fromString("a.txt"))
        async let second = client.getProperties(path: .fromString("b.txt"))
        let bothSent = await waitUntil { engine.requests.count == 2 }
        await gate.open()
        let items = try await [first, second]

        XCTAssertTrue(bothSent)
        XCTAssertEqual(items, [S3Item(path: "a.txt", size: 1), S3Item(path: "b.txt")])
    }

    /// A missing object is `.notFound`, and neither the error nor the log holds the key.
    ///
    /// - Given: S3 answering the HEAD with a bodiless 404 and a distinctive request ID, and a sink recording every log
    ///   line
    /// - When:
    ///    - `getProperties` is called for a distinctive key
    /// - Then:
    ///    - it throws `.notFound` saying the object or its bucket does not exist, with status 404 and the SDK's
    ///      `NotFound` code, after one request
    ///    - one debug line says the object's properties could not be read, with the case, status, code and request ID,
    ///      and no error text or log line holds the key
    ///
    func testAMissingObjectIsNotFound() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let key = "private/secret-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 404, headers: ["x-amz-request-id": requestId]))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.getProperties(path: .fromString(key)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "notFound",
            description: "The object or its bucket does not exist. S3 returned HTTP 404 NotFound.",
            suggestion: "Check the path, and the bucket's name and region.",
            statusCode: 404,
            s3ErrorCode: "NotFound"
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not get the object's properties: notFound, HTTP 404 NotFound, request \(requestId)."
        ])
        assertNoText(of: error, holds: key)
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// An object the credentials may not read is `.accessDenied`, and the error does not hold the key.
    ///
    /// - Given: S3 answering the HEAD with a bodiless 403
    /// - When:
    ///    - `getProperties` is called for a distinctive key
    /// - Then:
    ///    - it throws `.accessDenied`, with status 403 and no error code, whose suggestion adds that S3 answers so for a
    ///      missing object it may not list, and that without a code it can also be the clock or the credentials
    ///    - no error text holds the key
    ///
    func testAForbiddenObjectIsAccessDenied() async throws {
        let key = "private/secret-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 403))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.getProperties(path: .fromString(key)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "accessDenied",
            description: "S3 denied access. S3 returned HTTP 403 with no error code.",
            suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
                + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
                + "list the bucket. S3 sent no error code (a HEAD response never has one), so this can also be a wrong "
                + "device clock or rejected credentials.",
            statusCode: 403,
            s3ErrorCode: nil
        ))
        XCTAssertEqual(engine.requests.count, 1)
        assertNoText(of: error, holds: key)
    }

    /// A bodiless 400, which S3 answers a HEAD with for an expired session token or an SSE-C object, is `.service`, not
    /// `.accessDenied` as a GET's `ExpiredToken` is, and the error does not hold the key.
    ///
    /// - Given: S3 answering the HEAD with a bodiless 400
    /// - When:
    ///    - `getProperties` is called for a distinctive key
    /// - Then:
    ///    - it throws `.service`, with status 400 and no error code, whose suggestion names expired credentials, another
    ///      region and SSE-C, after one request
    ///    - no error text holds the key
    ///
    func testABodiless400IsAServiceErrorWithNoCode() async throws {
        let key = "private/secret-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 400))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.getProperties(path: .fromString(key)) }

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
        XCTAssertEqual(engine.requests.count, 1)
        assertNoText(of: error, holds: key)
    }

    /// The SDK doesn't correct a wrong device clock from a HEAD's error, which has no code. Once an SDK update makes
    /// this fail with 2 requests, it does: drop the clock paragraph from `getProperties`' doc.
    ///
    /// - Given: a client with the default retries, and S3 answering every HEAD with a 403 whose `Date` is 20 minutes
    ///   ahead of the device clock, first with no body, as S3 sends it, and then, for a second bucket, with the
    ///   `RequestTimeTooSkewed` error a GET would get; each bucket's name is new, since the SDK keeps a host's clock
    ///   correction for the life of the process
    /// - When:
    ///    - `getProperties` is called for a `fromBucketInfo` bucket with each name
    /// - Then:
    ///    - the bodiless 403 throws `.accessDenied` with the texts for a 403 with no error code, after one request
    ///    - the 403 with the code is sent twice: the SDK corrects its clock from the response's `Date` and retries,
    ///      which shows that the first case would be retried too if the SDK read the clock from a HEAD's error
    ///
    func testAWrongDeviceClockIsNotCorrectedForAHead() async throws {
        let serverDate = Self.httpDate(Date().addingTimeInterval(20 * 60))
        let skewed = Data("""
        <Error><Code>RequestTimeTooSkewed</Code><Message>The difference between the request time and the current time \
        is too large.</Message></Error>
        """.utf8)
        func send(body: Data?) async throws -> (error: Error, requests: Int) {
            let engine = CapturingHTTPClient(respond: S3Responses.respond(
                status: 403,
                headers: ["Date": serverDate],
                body: body
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
            let bucket = S3BucketInfo(bucketName: "clock-\(UUID().uuidString.lowercased())", region: "us-east-1")
            let options = S3GetPropertiesOptions(bucket: .fromBucketInfo(bucket))
            let error = try await failure { try await client.getProperties(path: .fromString("a.txt"), options: options) }
            return (error, engine.requests.count)
        }

        let bodiless = try await send(body: nil)
        let withCode = try await send(body: skewed)

        assertS3Error(bodiless.error, ExpectedS3Error(
            caseName: "accessDenied",
            description: "S3 denied access. S3 returned HTTP 403 with no error code.",
            suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
                + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
                + "list the bucket. S3 sent no error code (a HEAD response never has one), so this can also be a wrong "
                + "device clock or rejected credentials.",
            statusCode: 403,
            s3ErrorCode: nil
        ))
        XCTAssertEqual(bodiless.requests, 1)
        XCTAssertEqual(withCode.requests, 2)
    }

    /// A path or bucket that fails before S3 is asked sends nothing, and resolves no credentials.
    ///
    /// - Given: a client whose credentials provider counts its calls, and whose identity ID provider counts its calls,
    ///   is missing, or throws
    /// - When:
    ///    - `getProperties` is called with an empty path, a path that starts with "/", a `fromOutputs` name that
    ///      `buckets` does not have, a `fromBucketInfo` bucket with an empty name, an identity path with that unknown
    ///      name, identity paths with no identity ID provider and with one that throws, and a `fromBucketInfo` region,
    ///      "eu-west-1-", that is not a valid DNS name
    /// - Then:
    ///    - each throws what the resolvers do: `.validation` for the paths and buckets, `.configuration` without a
    ///      provider, `.credentials` when it throws; the region passes the resolvers, and S3's endpoint rules refuse it
    ///      with `.configuration`
    ///    - none sends a request or resolves credentials, and the counting identity ID provider is never called: the
    ///      bucket is checked before the path
    ///
    func testLocalFailuresSendNothing() async throws {
        let identityCalls = Counter()
        let counting: AmplifyS3ClientIdentityIDProvider = {
            identityCalls.increment()
            return "us-east-1:identity-1"
        }
        let throwing: AmplifyS3ClientIdentityIDProvider = { throw FixtureError() }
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
            (.fromString("/a.txt"), nil, counting, ExpectedS3Error(
                caseName: "validation",
                description: "The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the "
                    + "key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (.fromString("a.txt"), .fromOutputs(name: "videos"), counting, unknownName),
            (
                .fromString("a.txt"),
                .fromBucketInfo(S3BucketInfo(bucketName: "", region: "eu-west-1")),
                counting,
                ExpectedS3Error(
                    caseName: "validation",
                    description: "The bucket in S3Bucket.fromBucketInfo has an empty or blank bucket name.",
                    suggestion: "Set its S3BucketInfo.bucketName to the bucket's name."
                )
            ),
            (identityPath, .fromOutputs(name: "videos"), counting, unknownName),
            (identityPath, nil, nil, ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            )),
            (identityPath, nil, throwing, ExpectedS3Error(
                caseName: "credentials",
                description: "The identity ID provider could not provide an identity ID.",
                suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw."
            )),
            (
                .fromString("a.txt"),
                .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1-")),
                counting,
                ExpectedS3Error(
                    caseName: "configuration",
                    description: "No S3 endpoint fits this request: Invalid region: region was not a valid DNS name.",
                    suggestion: "Check the region, the bucket name and useAccelerateEndpoint, and any endpoint setting "
                        + "made in configureClient."
                )
            )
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
            let options = S3GetPropertiesOptions(bucket: bucket)

            let error = try await failure { try await client.getProperties(path: path, options: options) }

            assertS3Error(error, expected)
            XCTAssertTrue(engine.requests.isEmpty, "case \(index)")
            XCTAssertEqual(credentials.calls, 0, "case \(index)")
        }
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// An identity path is resolved with the identity ID provider, which each call asks once.
    ///
    /// - Given: a client whose S3 calls are scripted, and whose identity ID provider answers "us-east-1:identity-1"
    ///   and counts its calls
    /// - When:
    ///    - `getProperties` is called twice for `fromIdentityID { "private/\($0)/photo.jpg" }`
    /// - Then:
    ///    - both HeadObjects have the key with the identity ID, both items have that key as their path, and the provider
    ///      was called twice
    ///
    func testAnIdentityPathUsesTheIdentityId() async throws {
        let identityCalls = Counter()
        let scripted = ScriptedS3ServiceClient()
        scripted.always("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 3) }
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )
        let path = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }

        let first = try await client.getProperties(path: path)
        let second = try await client.getProperties(path: path)

        let key = "private/us-east-1:identity-1/photo.jpg"
        XCTAssertEqual(scripted.inputs("HeadObject", as: HeadObjectInput.self).map(\.key), [key, key])
        XCTAssertEqual(first, S3Item(path: key, size: 3))
        XCTAssertEqual(second, first)
        XCTAssertEqual(identityCalls.value, 2)
        scripted.assertConsumed()
    }

    /// The bucket option picks the bucket the request names and the region it goes to.
    ///
    /// - Given: a client whose default bucket is in us-east-1, with a `buckets` entry "archive" in eu-west-1, and
    ///   whose HTTP engine records requests and answers each with 200
    /// - When:
    ///    - `getProperties` is called with a `fromBucketInfo` bucket in ap-south-1, with "archive", and with no bucket
    /// - Then:
    ///    - the HEADs go to each bucket's host, in ap-south-1, eu-west-1 and us-east-1, each signed for its region
    ///
    func testTheBucketOptionPicksTheBucketAndRegion() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(engine: engine))
        let buckets: [S3Bucket?] = [
            .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "ap-south-1")),
            .fromOutputs(name: "archive"),
            nil
        ]
        for bucket in buckets {
            _ = try await client.getProperties(path: .fromString("a.txt"), options: S3GetPropertiesOptions(bucket: bucket))
        }

        let requests = engine.requests
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-photos.s3.ap-south-1.amazonaws.com/a.txt",
            "https://my-archive.s3.eu-west-1.amazonaws.com/a.txt",
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt"
        ])
        for (request, region) in zip(requests, ["ap-south-1", "eu-west-1", "us-east-1"]) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/\(region)/s3/aws4_request"), authorization)
        }
    }

    /// The HEAD never uses S3 Transfer Acceleration, which `useAccelerateEndpoint` turns on for data requests only.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose HTTP engine records requests and answers each with 200
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - the HEAD goes to the bucket's regional host, not to the accelerate endpoint
    ///
    func testGetPropertiesDoesNotUseTransferAcceleration() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(engine: engine)
        )

        _ = try await client.getProperties(path: .fromString("a.txt"))

        XCTAssertEqual(engine.requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt"
        ])
    }

    /// A key's trailing "/" reaches S3, though the SDK alone would drop it.
    ///
    /// - Given: S3 answering the HEAD with `Content-Length: 0`
    /// - When:
    ///    - `getProperties` is called for "photos/", the key of a folder marker
    /// - Then:
    ///    - one HEAD is sent, to "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/"
    ///    - the item has "photos/" as its path and size 0
    ///
    func testAKeyEndingInASlashIsSentWithIt() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.getProperties(path: .fromString("photos/"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.head])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/"
        ])
        XCTAssertEqual(item, S3Item(path: "photos/", size: 0))
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `getProperties`, on a client whose credentials provider and
    ///   identity ID provider count their calls
    /// - When:
    ///    - it reads a string path, and then an identity path
    /// - Then:
    ///    - both throw `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSendsNothing() async throws {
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
        let paths: [S3Path] = [.fromString("a.txt"), .fromIdentityID { "private/\($0)/a.txt" }]
        for path in paths {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.getProperties(path: path)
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

    /// A cancel is seen until the credentials provider answers; a later one doesn't stop the HEAD, and one that
    /// succeeds returns its item, as the doc says.
    ///
    /// - Given: a client whose credentials provider waits at a gate, and a client whose HTTP engine cancels the calling
    ///   task and then answers 200 with `Content-Length: 3`
    /// - When:
    ///    - the first client's call is cancelled while its provider waits, and the gate then opens
    ///    - the second client's call is made
    /// - Then:
    ///    - the first throws `CancellationError` and sends nothing
    ///    - the second sends one HEAD and returns its item
    ///
    func testACancelIsSeenUntilTheCredentialsProviderAnswers() async throws {
        let gate = Gate()
        let credentials = ScriptedCredentialsProvider(gate: gate)
        let unsent = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let waiting = try AmplifyS3Client.test(dependencies: .test(engine: unsent), credentialsProvider: credentials)
        let task = Task { try await waiting.getProperties(path: .fromString("a.txt")) }
        let asked = await waitUntil { credentials.calls == 1 }
        task.cancel()
        await gate.open()
        do {
            let item = try await task.value
            XCTFail("Expected CancellationError, not \(item)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let cancelling = CapturingHTTPClient(respond: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return HTTPResponse(headers: Headers(["Content-Length": "3"]), body: .noStream, statusCode: .ok)
        })
        let sending = try AmplifyS3Client.test(dependencies: .test(engine: cancelling))
        let item = try await Task { try await sending.getProperties(path: .fromString("a.txt")) }.value

        XCTAssertTrue(asked)
        XCTAssertTrue(unsent.requests.isEmpty)
        XCTAssertEqual(cancelling.requests.count, 1)
        XCTAssertEqual(item, S3Item(path: "a.txt", size: 3))
    }

    // MARK: - Helpers

    /// What `body` throws; fails the test if it returns.
    private func failure(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> S3Item
    ) async throws -> Error {
        do {
            let item = try await body()
            XCTFail("Expected an error, not \(item)", file: file, line: line)
        } catch {
            return error
        }
        throw FixtureError()
    }

    /// `date` as an HTTP date, such as "Wed, 21 Oct 2015 07:28:00 GMT".
    private static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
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
