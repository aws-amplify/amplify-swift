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

final class CopyTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// The LastModified and ETag of `copyResult()`'s CopyObjectResult, from S3's CopyObject docs.
    private let lastModified = Date(timeIntervalSince1970: 1_255_369_830)
    private let eTag = "\"9b2cf535f27731c974343645a3985328\""

    /// The request is one CopyObject into the destination bucket and key, naming the source by its bucket and encoded
    /// key, with the metadata directive COPY, and nothing else.
    ///
    /// - Given: a client whose S3 calls are scripted, answering CopyObject with an output that has only a
    ///   CopyObjectResult with an ETag and a last-modified date
    /// - When:
    ///    - `copy` is called from "photos/a b.jpg" to "photos/b c.jpg" with the default options
    /// - Then:
    ///    - one CopyObject is sent, for the default bucket and the destination key byte for byte, with the copy source
    ///      "my-app-bucket/photos/a%20b.jpg", the metadata directive COPY, and every other field unset
    ///    - the item has the destination key as its path, and the result's date and ETag
    ///
    func testCopySendsOneCopyObjectForTheDestinationAndTheEncodedSource() async throws {
        let scripted = ScriptedS3ServiceClient()
        let result = S3ClientTypes.CopyObjectResult(eTag: eTag, lastModified: lastModified)
        scripted.once("CopyObject") { (_: CopyObjectInput) in CopyObjectOutput(copyObjectResult: result) }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let item = try await client.copy(source: .fromString("photos/a b.jpg"), destination: .fromString("photos/b c.jpg"))

        XCTAssertEqual(scripted.operations, ["CopyObject"])
        let input = try XCTUnwrap(scripted.inputs("CopyObject", as: CopyObjectInput.self).first)
        // The debug description has every field but the four it redacts, which are checked one by one.
        XCTAssertEqual(
            String(reflecting: input),
            String(reflecting: CopyObjectInput(
                bucket: "my-app-bucket",
                copySource: "my-app-bucket/photos/a%20b.jpg",
                key: "photos/b c.jpg",
                metadataDirective: .copy
            ))
        )
        XCTAssertNil(input.copySourceSSECustomerKey)
        XCTAssertNil(input.sseCustomerKey)
        XCTAssertNil(input.ssekmsEncryptionContext)
        XCTAssertNil(input.ssekmsKeyId)
        XCTAssertEqual(item, S3Item(path: "photos/b c.jpg", lastModified: lastModified, eTag: eTag))
        scripted.assertConsumed()
    }

    /// The request reaches S3 as a PUT of the destination key, with the source in `x-amz-copy-source` and COPY in
    /// `x-amz-metadata-directive`, both signed.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with S3's CopyObjectResult
    /// - When:
    ///    - `copy` is called from "photos/a b.jpg" to "photos/b c.jpg"
    /// - Then:
    ///    - one PUT is sent to the default bucket's regional host, for the destination key with its "/" kept and its
    ///      space percent-encoded, with the SDK's `x-id=CopyObject` query and no other, signed for us-east-1, and with
    ///      no body
    ///    - `x-amz-copy-source` is "my-app-bucket/photos/a%20b.jpg" and `x-amz-metadata-directive` is "COPY", and the
    ///      signature covers both
    ///
    func testTheRequestIsAPutOfTheDestinationWithTheSourceInAHeader() async throws {
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        try await client.copy(source: .fromString("photos/a b.jpg"), destination: .fromString("photos/b c.jpg"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.put])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/b%20c.jpg?x-id=CopyObject"
        ])
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.headers.value(for: "x-amz-copy-source"), "my-app-bucket/photos/a%20b.jpg")
        XCTAssertEqual(request.headers.value(for: "x-amz-metadata-directive"), "COPY")
        let authorization = request.headers.value(for: "Authorization") ?? ""
        XCTAssertTrue(authorization.contains("/us-east-1/s3/aws4_request"), authorization)
        let signed = signedHeaders(of: authorization)
        XCTAssertTrue(signed.contains("x-amz-copy-source"), authorization)
        XCTAssertTrue(signed.contains("x-amz-metadata-directive"), authorization)
        let body = try await request.body.readData()
        XCTAssertTrue(body?.isEmpty ?? true)
    }

    /// A key's trailing "/" reaches S3 in the destination's path as well as in the copy source, though the SDK alone
    /// would drop it from the path, so the copy is written at the key the item reports.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with S3's CopyObjectResult
    /// - When:
    ///    - `copy` copies the folder marker "photos/", as `list` returns one, to "archive/photos/", "a.txt" to "b//",
    ///      and "photos/" to "photos"
    /// - Then:
    ///    - the PUTs go to ".../archive/photos/?x-id=CopyObject", ".../b//?x-id=CopyObject" and
    ///      ".../photos?x-id=CopyObject", each "/" as given and none added
    ///    - the copy sources are "my-app-bucket/photos/", "my-app-bucket/a.txt" and "my-app-bucket/photos/"
    ///    - the items' paths are "archive/photos/", "b//" and "photos"
    ///
    func testAKeyThatEndsInSlashIsCopiedAsGiven() async throws {
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let cases = [("photos/", "archive/photos/"), ("a.txt", "b//"), ("photos/", "photos")]

        var items: [S3Item] = []
        for (source, destination) in cases {
            let item = try await client.copy(source: .fromString(source), destination: .fromString(destination))
            items.append(item)
        }

        let requests = engine.requests
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/archive/photos/?x-id=CopyObject",
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/b//?x-id=CopyObject",
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos?x-id=CopyObject"
        ])
        XCTAssertEqual(requests.map { $0.headers.value(for: "x-amz-copy-source") }, [
            "my-app-bucket/photos/",
            "my-app-bucket/a.txt",
            "my-app-bucket/photos/"
        ])
        XCTAssertEqual(items.map(\.path), ["archive/photos/", "b//", "photos"])
    }

    /// The source key is percent-encoded once, as UTF-8, keeping only RFC 3986's unreserved characters and "/", and
    /// S3 receives the header as built: nothing between the client and the HTTP engine encodes it again.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with S3's CopyObjectResult
    /// - When:
    ///    - `copy` copies to "copy.txt" from keys with a space, "+", a "?" before what reads as a version ID, "#", a
    ///      "%" alone and one before "20", every printable ASCII character, control characters, "é" precomposed and
    ///      decomposed, non-Latin letters and an emoji, repeated and trailing "/", and the unreserved characters alone
    /// - Then:
    ///    - each request's `x-amz-copy-source` is "my-app-bucket/" and the key with every other byte as an uppercase
    ///      escape: a space as "%20", "+" as "%2B", "?" as "%3F", "#" as "%23" and "%" as "%25", and each byte of a
    ///      non-ASCII character's UTF-8 on its own, the two forms of "é" apart
    ///
    func testTheSourceKeyIsPercentEncodedOnce() async throws {
        let printableASCII = String((0x20 ... 0x7e).map { Character(Unicode.Scalar(UInt8($0))) })
        let cases: [(String, String)] = [
            ("photos/a b.jpg", "photos/a%20b.jpg"),
            ("a+b.txt", "a%2Bb.txt"),
            ("a?versionId=1", "a%3FversionId%3D1"),
            ("a#b.txt", "a%23b.txt"),
            ("100%.txt", "100%25.txt"),
            ("a%20b.txt", "a%2520b.txt"),
            (
                printableASCII,
                "%20%21%22%23%24%25%26%27%28%29%2A%2B%2C-./0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                    + "%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~"
            ),
            ("a\u{0}b\t\n\r\u{1F}\u{7F}.txt", "a%00b%09%0A%0D%1F%7F.txt"),
            ("\u{E9}.txt", "%C3%A9.txt"),
            ("e\u{301}.txt", "e%CC%81.txt"),
            ("日本/😀.txt", "%E6%97%A5%E6%9C%AC/%F0%9F%98%80.txt"),
            ("a/b//c/", "a/b//c/"),
            ("AZaz09-._~", "AZaz09-._~")
        ]
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        for (key, _) in cases {
            try await client.copy(source: .fromString(key), destination: .fromString("copy.txt"))
        }

        XCTAssertEqual(
            engine.requests.map { $0.headers.value(for: "x-amz-copy-source") },
            cases.map { "my-app-bucket/\($0.1)" }
        )
    }

    /// The request goes to the destination bucket's region, never through Transfer Acceleration, and names the source
    /// bucket in `x-amz-copy-source`, whatever the source bucket's region.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose default bucket is in us-east-1, with a `buckets` entry
    ///   "archive" in eu-west-1, and whose HTTP engine records requests and answers each with S3's CopyObjectResult
    /// - When:
    ///    - `copy` is called from "a.txt" to "b.txt" with no buckets, to "archive", from a `fromBucketInfo` bucket in
    ///      ap-south-1, from "archive" to that bucket, and from "archive" to "archive"
    /// - Then:
    ///    - each PUT goes to its destination bucket's regional host, us-east-1, eu-west-1, us-east-1, ap-south-1 and
    ///      eu-west-1, signed for that region, with the source's bucket name before the key in `x-amz-copy-source`
    ///
    func testTheRequestGoesToTheDestinationsRegionAndNamesTheSourceBucket() async throws {
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(engine: engine)
        )
        let photos = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "ap-south-1"))
        let archive = S3Bucket.fromOutputs(name: "archive")
        let cases: [(S3CopyOptions, host: String, region: String, copySource: String)] = [
            (S3CopyOptions(), "my-app-bucket.s3.us-east-1.amazonaws.com", "us-east-1", "my-app-bucket/a.txt"),
            (S3CopyOptions(destinationBucket: archive), "my-archive.s3.eu-west-1.amazonaws.com", "eu-west-1", "my-app-bucket/a.txt"),
            (S3CopyOptions(sourceBucket: photos), "my-app-bucket.s3.us-east-1.amazonaws.com", "us-east-1", "my-photos/a.txt"),
            (
                S3CopyOptions(sourceBucket: archive, destinationBucket: photos),
                "my-photos.s3.ap-south-1.amazonaws.com",
                "ap-south-1",
                "my-archive/a.txt"
            ),
            (
                S3CopyOptions(sourceBucket: archive, destinationBucket: archive),
                "my-archive.s3.eu-west-1.amazonaws.com",
                "eu-west-1",
                "my-archive/a.txt"
            )
        ]

        for (options, _, _, _) in cases {
            try await client.copy(source: .fromString("a.txt"), destination: .fromString("b.txt"), options: options)
        }

        let requests = engine.requests
        XCTAssertEqual(
            requests.map { $0.destination.url?.absoluteString },
            cases.map { "https://\($0.host)/b.txt?x-id=CopyObject" }
        )
        XCTAssertEqual(requests.map { $0.headers.value(for: "x-amz-copy-source") }, cases.map { $0.copySource })
        for (request, testCase) in zip(requests, cases) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/\(testCase.region)/s3/aws4_request"), authorization)
        }
    }

    /// The item has the destination key, the LastModified and ETag of S3's CopyObjectResult, and the version ID of the
    /// copy, not of the source; a version ID S3 does not send, or a date the SDK cannot read, is `nil`.
    ///
    /// - Given: S3 answering the PUT with 200: as its docs show a copy into a versioned bucket, with `x-amz-version-id`,
    ///   the source's `x-amz-copy-source-version-id` and headers the item has no field for, and a CopyObjectResult
    ///   with LastModified, a quoted ETag and checksums; then with no headers and a CopyObjectResult with an ETag and
    ///   the LastModified "yesterday"; then, as for a copy from a versioned bucket into an unversioned one, with only
    ///   the source's `x-amz-copy-source-version-id`, and a CopyObjectResult with LastModified and a quoted ETag; then
    ///   with `x-amz-version-id: null`, as a bucket with versioning suspended sends the copy's, and that result
    /// - When:
    ///    - `copy` is called from "photos/a.jpg" to "photos/b.jpg" for each
    /// - Then:
    ///    - the first item has the destination key, the date, the ETag with its quotes and the copy's version ID; the
    ///      second has the key and the ETag, and no date; the third has the key, the date and the ETag, and no version
    ///      ID; the fourth has the version ID "null", as S3 sent it, not `nil`
    ///
    func testTheItemComesFromTheResponse() async throws {
        let cases: [([String: String], String, S3Item)] = [
            (
                [
                    "x-amz-version-id": "QUpfdndhfd8438MNFDN93jdnJFkdmqnh893",
                    "x-amz-copy-source-version-id": "3/L4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo",
                    "x-amz-server-side-encryption": "AES256",
                    "x-amz-request-id": "318BC8BC148832E5"
                ],
                "<LastModified>2009-10-12T17:50:30.000Z</LastModified><ETag>&quot;9b2cf535f27731c974343645a3985328&quot;"
                    + "</ETag><ChecksumCRC64NVME>3SdV1y6O2ys=</ChecksumCRC64NVME><ChecksumType>FULL_OBJECT</ChecksumType>",
                S3Item(path: "photos/b.jpg", lastModified: lastModified, eTag: eTag, versionID: "QUpfdndhfd8438MNFDN93jdnJFkdmqnh893")
            ),
            (
                [:],
                "<LastModified>yesterday</LastModified><ETag>&quot;9b2cf535f27731c974343645a3985328&quot;</ETag>",
                S3Item(path: "photos/b.jpg", eTag: eTag)
            ),
            (
                ["x-amz-copy-source-version-id": "3/L4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo"],
                "<LastModified>2009-10-12T17:50:30.000Z</LastModified><ETag>&quot;9b2cf535f27731c974343645a3985328&quot;</ETag>",
                S3Item(path: "photos/b.jpg", lastModified: lastModified, eTag: eTag)
            ),
            (
                ["x-amz-version-id": "null"],
                "<LastModified>2009-10-12T17:50:30.000Z</LastModified><ETag>&quot;9b2cf535f27731c974343645a3985328&quot;</ETag>",
                S3Item(path: "photos/b.jpg", lastModified: lastModified, eTag: eTag, versionID: "null")
            )
        ]
        for (headers, elements, expected) in cases {
            let engine = CapturingHTTPClient(respond: copyResult(elements, headers: headers))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let item = try await client.copy(source: .fromString("photos/a.jpg"), destination: .fromString("photos/b.jpg"))

            XCTAssertEqual(item, expected, elements)
        }
    }

    /// A 200 without the copy's ETag is a failure, since the copy may not have been made: S3 sends the ETag for every
    /// copy, and the SDK reads an empty body, or any root but `Error`, as a result with every field `nil`. As any
    /// failure in `perform`, it is logged, and after a cancel it is the cancel.
    ///
    /// - Given: S3 answering the PUT with 200, on a client whose SDK clients never retry: with no body, an empty body,
    ///   an empty CopyObjectResult, one with only LastModified, one with an empty ETag, and a ListBucketResult; and a
    ///   sink recording every log line
    /// - When:
    ///    - `copy` is called for each, and then again while the answer is held, cancelling the task before letting it
    ///      go
    /// - Then:
    ///    - the first call throws `.unknown` saying S3's copy response has no ETag, so the copy may not have been made,
    ///      with the suggestion to retry and no status or code, after one request; the cancelled one throws
    ///      `CancellationError`
    ///    - they log one debug line each, saying the object could not be copied, the second that the call was
    ///      cancelled after `.unknown`
    ///
    func testAResponseWithoutTheCopysETagThrows() async throws {
        let sink = RecordingLogSink.shared
        let listBucketResult = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>my-app-bucket</Name></ListBucketResult>
        """.utf8)
        let responses: [(String, @Sendable (HTTPRequest) async throws -> HTTPResponse)] = [
            ("no body", S3Responses.respond(status: 200)),
            ("an empty body", S3Responses.respond(status: 200, body: Data())),
            ("an empty CopyObjectResult", copyResult("")),
            ("only LastModified", copyResult("<LastModified>2009-10-12T17:50:30.000Z</LastModified>")),
            ("an empty ETag", copyResult("<ETag></ETag>")),
            ("a ListBucketResult", S3Responses.respond(status: 200, body: listBucketResult))
        ]
        for (name, respond) in responses {
            let linesBefore = sink.recorded.count
            let engine = CapturingHTTPClient(respond: respond)
            let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

            let error = try await failure { try await client.copy(source: .fromString("a.txt"), destination: .fromString("b.txt")) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "S3's copy response has no ETag, so the copy may not have been made.",
                suggestion: "Retry the operation."
            ))
            XCTAssertEqual(engine.requests.count, 1, name)
            let gate = Gate()
            let heldEngine = CapturingHTTPClient(respond: { request in
                await gate.wait()
                return try await respond(request)
            })
            let heldClient = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: heldEngine))
            let task = Task { try await heldClient.copy(source: .fromString("a.txt"), destination: .fromString("b.txt")) }
            let sent = await waitUntil { heldEngine.requests.count == 1 }
            XCTAssertTrue(sent, name)
            task.cancel()
            await gate.open()
            do {
                let item = try await task.value
                XCTFail("Expected CancellationError, not \(item), for \(name)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error), for \(name)")
            }
            let lines = sink.recorded.dropFirst(linesBefore).filter { $0.contains("Could not copy the object") }
            XCTAssertEqual(lines, [
                "debug AmplifyS3Client: Could not copy the object: unknown.",
                "debug AmplifyS3Client: Could not copy the object: cancelled, after unknown."
            ], name)
        }
    }

    /// A missing source is `.notFound`, saying it is the source, and neither the error's texts nor the log hold either
    /// key, though S3's message holds the source's.
    ///
    /// - Given: S3 answering the PUT with 404 `NoSuchKey`, with a distinctive request ID and a message that holds the
    ///   source key, on a client whose SDK clients never retry, and a sink recording every log line
    /// - When:
    ///    - `copy` is called from a distinctive key to another
    /// - Then:
    ///    - it throws `.notFound` saying the source object does not exist, and to check the source path and bucket,
    ///      with status 404 and the code `NoSuchKey`, after one request
    ///    - one debug line says the object could not be copied, with the case, status, code and request ID, and neither
    ///      the description, the suggestion nor any log line holds either key
    ///
    func testAMissingSourceIsNotFound() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let source = "private/secret-\(UUID().uuidString).txt"
        let destination = "private/copy-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 404,
            body: S3Responses.errorXML(code: "NoSuchKey", message: "The specified key does not exist: \(source)", requestId: requestId)
        ))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.copy(source: .fromString(source), destination: .fromString(destination)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "notFound",
            description: "The source object does not exist. S3 returned HTTP 404 NoSuchKey.",
            suggestion: "Check the source path, and that the object is in the source bucket.",
            statusCode: 404,
            s3ErrorCode: "NoSuchKey"
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not copy the object: notFound, HTTP 404 NoSuchKey, request \(requestId)."
        ])
        let s3Error = try XCTUnwrap(error as? S3Error)
        for key in [source, destination] {
            XCTAssertFalse(s3Error.errorDescription.contains(key))
            XCTAssertFalse(s3Error.recoverySuggestion.contains(key))
            XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
        }
    }

    /// S3's other refusals of a copy map as for every API: a missing bucket is `.notFound`, a forbidden copy
    /// `.accessDenied`, and an archived source, a source over 5 GiB, a copy S3 finds is onto its source and an error
    /// inside a 200 are `.service`; of the two `InvalidRequest`s, only the size refusal has a text of its own, and the
    /// missing bucket's and the forbidden copy's texts are about both of copy's objects.
    ///
    /// - Given: S3 answering the PUT, on a client whose SDK clients never retry, with 404 `NoSuchBucket`, 403
    ///   `AccessDenied`, 403 `ObjectNotInActiveTierError`, which the SDK reads into an error type of its own for
    ///   CopyObject, 400 `InvalidRequest` for a source over 5 GiB, 400 `InvalidRequest` for a copy onto the source
    ///   itself, which S3 still sends when one side names the bucket by an access point alias, and 200 with an
    ///   `InternalError` body, as S3 answers a copy that fails after it started
    /// - When:
    ///    - `copy` is called for each
    /// - Then:
    ///    - each throws its case, with the mapper's texts, status and code, after one request: the missing bucket
    ///      saying it is the source's or the destination's, with no region to check; the forbidden copy suggesting to
    ///      check reading the source, writing the destination, and a tagged or annotated source's tags or
    ///      annotations; the source over 5 GiB with a text that names the limit and UploadPartCopy, the copy onto
    ///      itself with the generic texts, since only S3's message tells it apart; the 200 is the 500 the SDK makes of
    ///      it, with the suggestion to retry later
    ///
    func testS3sOtherRefusalsMapToTheirCases() async throws {
        let cases: [(Int, Data, ExpectedS3Error)] = [
            (404, S3Responses.errorXML(code: "NoSuchBucket", message: "The specified bucket does not exist"), ExpectedS3Error(
                caseName: "notFound",
                description: "The source bucket or the destination bucket does not exist. S3 returned HTTP 404 NoSuchBucket.",
                suggestion: "Check both buckets' names, in AmplifyS3ClientConfiguration or in the S3Bucket passed as "
                    + "S3CopyOptions.sourceBucket or S3CopyOptions.destinationBucket.",
                statusCode: 404,
                s3ErrorCode: "NoSuchBucket"
            )),
            (403, S3Responses.errorXML(code: "AccessDenied", message: "Access Denied"), ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
                suggestion: "Check that the IAM policy of the credentials, and the buckets' policies, allow reading the "
                    + "source and writing the destination, and, for a tagged or annotated source, reading its tags or "
                    + "annotations and writing them on the copy. S3 also answers 403 for a source that does not exist "
                    + "when the credentials cannot list its bucket.",
                statusCode: 403,
                s3ErrorCode: "AccessDenied"
            )),
            (
                403,
                S3Responses.errorXML(
                    code: "ObjectNotInActiveTierError",
                    message: "The source object of the COPY operation is not in the active tier and is only stored in Amazon Glacier."
                ),
                ExpectedS3Error(
                    caseName: "service",
                    description: "The object is archived. S3 returned HTTP 403 ObjectNotInActiveTierError.",
                    suggestion: "Restore the archived object, then try again.",
                    statusCode: 403,
                    s3ErrorCode: "ObjectNotInActiveTierError"
                )
            ),
            (
                400,
                S3Responses.errorXML(
                    code: "InvalidRequest",
                    message: "The specified copy source is larger than the maximum allowable size for a copy source: 5368709120"
                ),
                ExpectedS3Error(
                    caseName: "service",
                    description: "The source object is larger than 5 GiB, the most one CopyObject request copies. S3 "
                        + "returned HTTP 400 InvalidRequest.",
                    suggestion: "Copy an object of up to 5 GiB (5,368,709,120 bytes) with copy, which makes one CopyObject "
                        + "request and does not copy in parts; copy a larger one with UploadPartCopy through s3Client.",
                    statusCode: 400,
                    s3ErrorCode: "InvalidRequest"
                )
            ),
            (
                400,
                S3Responses.errorXML(
                    code: "InvalidRequest",
                    message: "This copy request is illegal because it is trying to copy an object to itself without changing "
                        + "the object's metadata, storage class, website redirect location or encryption attributes."
                ),
                ExpectedS3Error(
                    caseName: "service",
                    description: "S3 refused the request. S3 returned HTTP 400 InvalidRequest.",
                    suggestion: "The description has S3's status and error code: check the request against them before retrying.",
                    statusCode: 400,
                    s3ErrorCode: "InvalidRequest"
                )
            ),
            (
                200,
                S3Responses.errorXML(code: "InternalError", message: "We encountered an internal error. Please try again."),
                ExpectedS3Error(
                    caseName: "service",
                    description: "S3 could not complete the request. S3 returned HTTP 500 InternalError.",
                    suggestion: "This is usually temporary. Retry the operation later.",
                    statusCode: 500,
                    s3ErrorCode: "InternalError"
                )
            )
        ]
        for (status, body, expected) in cases {
            let engine = CapturingHTTPClient(respond: S3Responses.respond(status: status, body: body))
            let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

            let error = try await failure { try await client.copy(source: .fromString("a.txt"), destination: .fromString("b.txt")) }

            assertS3Error(error, expected)
            XCTAssertEqual(engine.requests.count, 1, expected.description)
        }
    }

    /// A copy onto its source, the same bucket name and key, is refused before anything is sent, whichever way the
    /// bucket is named and whatever region it is given: S3 would refuse it, since `copy` changes nothing.
    ///
    /// - Given: a client whose HTTP engine records requests, whose credentials provider counts its calls, and whose
    ///   identity ID provider counts its calls
    /// - When:
    ///    - `copy` copies "a.txt" onto "a.txt" with no buckets, with both buckets `fromOutputs("archive")`, from a
    ///      `fromBucketInfo` bucket with the archive's name and region to `fromOutputs("archive")`, and from a
    ///      `fromBucketInfo` bucket with the default bucket's name in another region with no destination bucket
    ///    - it copies the folder marker "photos/" onto itself, and `fromIdentityID { "private/\($0)/a.txt" }` onto itself
    /// - Then:
    ///    - each throws `.validation` saying the source and the destination are the same object
    ///    - nothing is sent, no credentials are resolved, and the identity ID provider is asked once, for the identity
    ///      paths, which resolve before the check
    ///
    func testACopyOntoTheSourceSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let file = S3Path.fromString("a.txt")
        let identityPath = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        let archive = S3Bucket.fromOutputs(name: "archive")
        let cases: [(S3Path, S3Path, S3CopyOptions)] = [
            (file, file, S3CopyOptions()),
            (file, file, S3CopyOptions(sourceBucket: archive, destinationBucket: archive)),
            (
                file,
                file,
                S3CopyOptions(
                    sourceBucket: .fromBucketInfo(S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")),
                    destinationBucket: archive
                )
            ),
            (
                file,
                file,
                S3CopyOptions(sourceBucket: .fromBucketInfo(S3BucketInfo(bucketName: "my-app-bucket", region: "eu-west-1")))
            ),
            (.fromString("photos/"), .fromString("photos/"), S3CopyOptions()),
            (identityPath, identityPath, S3CopyOptions())
        ]
        for (source, destination, options) in cases {
            let error = try await failure { try await client.copy(source: source, destination: destination, options: options) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "validation",
                description: "The source and the destination are the same object.",
                suggestion: "Copy to another key or bucket. S3 copies an object onto itself only to change its metadata, "
                    + "storage class or encryption, which copy does not do."
            ))
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 1)
    }

    /// Keys that S3 keeps apart are not taken for the same object: the check compares bytes, so keys that differ only
    /// in Unicode normalization or in case are copied, and so is a key copied into another bucket.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with S3's CopyObjectResult
    /// - When:
    ///    - `copy` copies "café.jpg" with a precomposed "é" to "café.jpg" with a decomposed one, and "A.txt" to "a.txt",
    ///      in the default bucket, and "a.txt" to "a.txt" in `fromOutputs("archive")`
    /// - Then:
    ///    - three PUTs are sent: to the decomposed key, ".../cafe%CC%81.jpg?x-id=CopyObject", and to ".../a.txt" in the
    ///      default bucket and in the archive, with the copy sources "my-app-bucket/caf%C3%A9.jpg",
    ///      "my-app-bucket/A.txt" and "my-app-bucket/a.txt"
    ///    - each item's path has the destination key's bytes
    ///
    func testKeysThatDifferOnlyInNormalizationOrCaseAreCopied() async throws {
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(engine: engine))
        let cases: [(String, String, S3CopyOptions)] = [
            ("caf\u{E9}.jpg", "cafe\u{301}.jpg", S3CopyOptions()),
            ("A.txt", "a.txt", S3CopyOptions()),
            ("a.txt", "a.txt", S3CopyOptions(destinationBucket: .fromOutputs(name: "archive")))
        ]

        var items: [S3Item] = []
        for (source, destination, options) in cases {
            let item = try await client.copy(source: .fromString(source), destination: .fromString(destination), options: options)
            items.append(item)
        }

        let requests = engine.requests
        // Wire strings, and the paths' bytes: `String` `==` would take the two forms of "é" for one.
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/cafe%CC%81.jpg?x-id=CopyObject",
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt?x-id=CopyObject",
            "https://my-archive.s3.eu-west-1.amazonaws.com/a.txt?x-id=CopyObject"
        ])
        XCTAssertEqual(requests.map { $0.headers.value(for: "x-amz-copy-source") }, [
            "my-app-bucket/caf%C3%A9.jpg",
            "my-app-bucket/A.txt",
            "my-app-bucket/a.txt"
        ])
        XCTAssertEqual(items.map { Array($0.path.utf8) }, cases.map { Array($0.1.utf8) })
    }

    /// An access point ARN is refused as either bucket before anything is sent, so the copy source never holds one,
    /// and an access point alias, which looks like a bucket name, goes into `x-amz-copy-source` as given.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with S3's CopyObjectResult, and whose
    ///   credentials provider counts its calls
    /// - When:
    ///    - `copy` copies "reports/january.pdf" to "copies/january.pdf" with an access point ARN in us-west-2 as the
    ///      source bucket, and then as the destination bucket, each given with `fromBucketInfo`
    ///    - it copies the same keys from the access point's alias to the bucket "my-photos" in us-west-2
    /// - Then:
    ///    - each ARN throws `.validation`: the bucket name, passed as that option, has a character other than a letter,
    ///      a digit, a period, a hyphen or an underscore; nothing is sent and no credentials are resolved
    ///    - the alias copy sends one PUT to "https://my-photos.s3.us-west-2.amazonaws.com/copies/january.pdf", with the
    ///      copy source "my-access-point-hrzrlukc5m36ft7okagglf3gmwluquse1b-s3alias/reports/january.pdf"
    ///
    func testAnAccessPointARNIsRefusedAndItsAliasIsCopied() async throws {
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine), credentialsProvider: credentials)
        let source = S3Path.fromString("reports/january.pdf")
        let destination = S3Path.fromString("copies/january.pdf")
        let arn = "arn:aws:s3:us-west-2:123456789012:accesspoint/my-access-point"
        let accessPoint = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: arn, region: "us-west-2"))
        let photos = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "us-west-2"))
        let cases: [(S3CopyOptions, String)] = [
            (S3CopyOptions(sourceBucket: accessPoint), "S3CopyOptions.sourceBucket"),
            (S3CopyOptions(destinationBucket: accessPoint), "S3CopyOptions.destinationBucket")
        ]
        for (options, option) in cases {
            let error = try await failure { try await client.copy(source: source, destination: destination, options: options) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "validation",
                description: "The bucket in S3Bucket.fromBucketInfo, passed as \(option), has the bucket name \"\(arn)\", "
                    + "which contains a character other than a letter, a digit, a period, a hyphen or an underscore.",
                suggestion: "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
            ))
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        let alias = S3Bucket.fromBucketInfo(S3BucketInfo(
            bucketName: "my-access-point-hrzrlukc5m36ft7okagglf3gmwluquse1b-s3alias",
            region: "us-west-2"
        ))

        let item = try await client.copy(
            source: source,
            destination: destination,
            options: S3CopyOptions(sourceBucket: alias, destinationBucket: photos)
        )

        let requests = engine.requests
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-photos.s3.us-west-2.amazonaws.com/copies/january.pdf?x-id=CopyObject"
        ])
        XCTAssertEqual(requests.map { $0.headers.value(for: "x-amz-copy-source") }, [
            "my-access-point-hrzrlukc5m36ft7okagglf3gmwluquse1b-s3alias/reports/january.pdf"
        ])
        XCTAssertEqual(item.path, "copies/january.pdf")
    }

    /// A bucket or path that fails before S3 is asked sends nothing: both buckets are checked, the source's first,
    /// before either path, and then both paths, the source first.
    ///
    /// - Given: a client whose HTTP engine records requests, whose credentials provider counts its calls, and whose
    ///   identity ID provider counts its calls
    /// - When:
    ///    - `copy` is called with an empty path and one that starts with "/", as the source, as the destination, and as
    ///      both, both ways round; with a path of 1,025 bytes as the source and as the destination; with a
    ///      `fromOutputs` name that `buckets` does not have, a `fromBucketInfo` bucket with an empty name, and one
    ///      whose name has a space, as either bucket; with a destination bucket with an empty region; with both buckets
    ///      invalid, both ways round, one of them with an empty region; with an empty source path and an unknown
    ///      destination bucket; with identity paths and an unknown destination bucket; and with a destination bucket
    ///      whose region, "eu-west-1-", is not a valid DNS name
    /// - Then:
    ///    - each throws the error of its first failing check: the source's bucket, the destination's bucket, the
    ///      source's path, the destination's path; a path's description starts with "source: " or "destination: ", and
    ///      a `fromBucketInfo` bucket's names the option it was passed as, `S3CopyOptions.sourceBucket` or
    ///      `S3CopyOptions.destinationBucket`; the region passes the resolvers, and S3's endpoint rules refuse it with
    ///      `.configuration`
    ///    - nothing is sent, no credentials are resolved, and the identity ID provider is never called
    ///
    func testInvalidBucketsAndPathsSendNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let file = S3Path.fromString("a.txt")
        let identityPath = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        let unknownName = S3Bucket.fromOutputs(name: "videos")
        // A path's description starts with the argument it was passed as.
        func emptyPath(_ argument: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "\(argument): The path is empty.",
                suggestion: "Pass the object's key, such as \"public/photo.jpg\"."
            )
        }
        func leadingSlash(_ argument: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "\(argument): The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the "
                    + "key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )
        }
        let tooLong = S3Path.fromString(String(repeating: "a", count: 1_025))
        func longPath(_ argument: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "\(argument): The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                suggestion: "Use a shorter path."
            )
        }
        let unknownBucket = ExpectedS3Error(
            caseName: "validation",
            description: "No bucket named \"videos\" is in AmplifyS3ClientConfiguration.buckets.",
            suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
        )
        let asSource = "S3CopyOptions.sourceBucket"
        let asDestination = "S3CopyOptions.destinationBucket"
        func emptyName(_ option: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "The bucket in S3Bucket.fromBucketInfo, passed as \(option), has an empty or blank bucket name.",
                suggestion: "Set its S3BucketInfo.bucketName to the bucket's name."
            )
        }
        func spacedName(_ option: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "The bucket in S3Bucket.fromBucketInfo, passed as \(option), has the bucket name \"my photos\", "
                    + "which contains whitespace.",
                suggestion: "Set its S3BucketInfo.bucketName to the bucket's name."
            )
        }
        func emptyRegion(_ option: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "validation",
                description: "The bucket \"my-photos\" in S3Bucket.fromBucketInfo, passed as \(option), has an empty or blank "
                    + "region.",
                suggestion: "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."
            )
        }
        let unnamed = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "", region: "eu-west-1"))
        let spaced = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my photos", region: "eu-west-1"))
        let regionless = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: ""))
        let cases: [(S3Path, S3Path, S3CopyOptions, ExpectedS3Error)] = [
            (.fromString(""), file, S3CopyOptions(), emptyPath("source")),
            (.fromString("/a.txt"), file, S3CopyOptions(), leadingSlash("source")),
            (file, .fromString(""), S3CopyOptions(), emptyPath("destination")),
            (file, .fromString("/b.txt"), S3CopyOptions(), leadingSlash("destination")),
            (.fromString(""), .fromString("/b.txt"), S3CopyOptions(), emptyPath("source")),
            (.fromString("/a.txt"), .fromString(""), S3CopyOptions(), leadingSlash("source")),
            (tooLong, file, S3CopyOptions(), longPath("source")),
            (file, tooLong, S3CopyOptions(), longPath("destination")),
            (file, file, S3CopyOptions(sourceBucket: unknownName), unknownBucket),
            (file, file, S3CopyOptions(destinationBucket: unknownName), unknownBucket),
            (file, file, S3CopyOptions(sourceBucket: unnamed), emptyName(asSource)),
            (file, file, S3CopyOptions(destinationBucket: unnamed), emptyName(asDestination)),
            (file, file, S3CopyOptions(sourceBucket: spaced), spacedName(asSource)),
            (file, file, S3CopyOptions(destinationBucket: spaced), spacedName(asDestination)),
            (file, file, S3CopyOptions(destinationBucket: regionless), emptyRegion(asDestination)),
            (file, file, S3CopyOptions(sourceBucket: regionless, destinationBucket: unknownName), emptyRegion(asSource)),
            (file, file, S3CopyOptions(sourceBucket: unknownName, destinationBucket: regionless), unknownBucket),
            (.fromString(""), file, S3CopyOptions(destinationBucket: unknownName), unknownBucket),
            (identityPath, identityPath, S3CopyOptions(destinationBucket: unknownName), unknownBucket),
            (
                file,
                file,
                S3CopyOptions(destinationBucket: .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1-"))),
                ExpectedS3Error(
                    caseName: "configuration",
                    description: "No S3 endpoint fits this request: Invalid region: region was not a valid DNS name.",
                    suggestion: "Check the region, the bucket name and useAccelerateEndpoint, and any endpoint setting "
                        + "made in configureClient."
                )
            )
        ]
        for (source, destination, options, expected) in cases {
            let error = try await failure { try await client.copy(source: source, destination: destination, options: options) }

            assertS3Error(error, expected)
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// An identity path that cannot be resolved, or a destination that fails after an identity source resolved, sends
    /// nothing.
    ///
    /// - Given: a client whose HTTP engine records requests and whose credentials provider counts its calls, with no
    ///   identity ID provider, with one that throws, and with one that answers
    /// - When:
    ///    - `copy` is called from an identity path without a provider, to an identity path with the one that throws,
    ///      from an identity path to a path that starts with "/" with the one that answers, and from an identity path
    ///      whose closure returns an empty key with that one
    /// - Then:
    ///    - each throws what the resolver does: `.configuration` without a provider, `.credentials` with the one that
    ///      throws, and `.validation` for the destination and for the empty key, its description starting with the
    ///      path's argument, "destination: " or "source: ", with the resolver's suggestion
    ///    - nothing is sent, and no credentials are resolved
    ///
    func testAnIdentityPathThatCannotBeResolvedSendsNothing() async throws {
        let throwing: AmplifyS3ClientIdentityIDProvider = { throw FixtureError() }
        let answering: AmplifyS3ClientIdentityIDProvider = { "us-east-1:identity-1" }
        let identityPath = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        let cases: [(S3Path, S3Path, AmplifyS3ClientIdentityIDProvider?, ExpectedS3Error)] = [
            (identityPath, .fromString("b.txt"), nil, ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            )),
            (.fromString("a.txt"), identityPath, throwing, ExpectedS3Error(
                caseName: "credentials",
                description: "The identity ID provider could not provide an identity ID.",
                suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw."
            )),
            (identityPath, .fromString("/b.txt"), answering, ExpectedS3Error(
                caseName: "validation",
                description: "destination: The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the "
                    + "key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (.fromIdentityID { _ in "" }, .fromString("b.txt"), answering, ExpectedS3Error(
                caseName: "validation",
                description: "source: The path is empty.",
                suggestion: "Make the S3Path.fromIdentityID closure return the object's key, such as "
                    + "\"private/<identity ID>/photo.jpg\"."
            ))
        ]
        for (index, (source, destination, identityIDProvider, expected)) in cases.enumerated() {
            let credentials = ScriptedCredentialsProvider()
            let engine = CapturingHTTPClient(respond: copyResult())
            let client = try AmplifyS3Client.test(
                options: AmplifyS3ClientOptions(identityIDProvider: identityIDProvider),
                dependencies: .test(engine: engine),
                credentialsProvider: credentials
            )

            let error = try await failure { try await client.copy(source: source, destination: destination) }

            assertS3Error(error, expected)
            XCTAssertTrue(engine.requests.isEmpty, "case \(index)")
            XCTAssertEqual(credentials.calls, 0, "case \(index)")
        }
    }

    /// Two identity paths are resolved with one identity ID: each call asks the provider once, and each path's
    /// resolver once.
    ///
    /// - Given: a client whose S3 calls are scripted, and whose identity ID provider answers "us-east-1:identity-1"
    ///   and counts its calls
    /// - When:
    ///    - `copy` is called twice from `fromIdentityID { "private/\($0)/a.jpg" }` to
    ///      `fromIdentityID { "private/\($0)/b.jpg" }`, with resolvers that count their calls
    /// - Then:
    ///    - both CopyObjects have the destination key with the identity ID, and the copy source with the identity ID's
    ///      ":" escaped as "%3A"
    ///    - both items have the destination key as their path, with the result's date and ETag, and the provider and
    ///      each resolver were called twice, once per call
    ///
    func testTwoIdentityPathsAskTheProviderOnce() async throws {
        let identityCalls = Counter()
        let sourceCalls = Counter()
        let destinationCalls = Counter()
        let scripted = ScriptedS3ServiceClient()
        let result = S3ClientTypes.CopyObjectResult(eTag: eTag, lastModified: lastModified)
        scripted.always("CopyObject") { (_: CopyObjectInput) in CopyObjectOutput(copyObjectResult: result) }
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )
        let source = S3Path.fromIdentityID {
            sourceCalls.increment()
            return "private/\($0)/a.jpg"
        }
        let destination = S3Path.fromIdentityID {
            destinationCalls.increment()
            return "private/\($0)/b.jpg"
        }

        let first = try await client.copy(source: source, destination: destination)
        let second = try await client.copy(source: source, destination: destination)

        let copySource = "my-app-bucket/private/us-east-1%3Aidentity-1/a.jpg"
        let key = "private/us-east-1:identity-1/b.jpg"
        let inputs = scripted.inputs("CopyObject", as: CopyObjectInput.self)
        XCTAssertEqual(inputs.map(\.copySource), [copySource, copySource])
        XCTAssertEqual(inputs.map(\.key), [key, key])
        XCTAssertEqual(first, S3Item(path: key, lastModified: lastModified, eTag: eTag))
        XCTAssertEqual(second, first)
        XCTAssertEqual(identityCalls.value, 2)
        XCTAssertEqual(sourceCalls.value, 2)
        XCTAssertEqual(destinationCalls.value, 2)
        scripted.assertConsumed()
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `copy`, on a client whose credentials provider and identity
    ///   ID provider count their calls
    /// - When:
    ///    - it copies between string paths, and then between identity paths
    /// - Then:
    ///    - both throw `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: copyResult())
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let pairs: [(S3Path, S3Path)] = [
            (.fromString("a.txt"), .fromString("b.txt")),
            (.fromIdentityID { "private/\($0)/a.txt" }, .fromIdentityID { "private/\($0)/b.txt" })
        ]
        for (source, destination) in pairs {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.copy(source: source, destination: destination)
            }
            do {
                let item = try await task.value
                XCTFail("Expected CancellationError, not \(item)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A copy already sent returns its item when the task is cancelled: S3 made the copy, so the success is not
    /// reported as a cancel.
    ///
    /// - Given: a client whose HTTP engine holds S3's answer, a CopyObjectResult with a version ID, until the test lets
    ///   it go
    /// - When:
    ///    - the task is cancelled while the request is in flight, and then the answer is let go
    /// - Then:
    ///    - `copy` returns the item with the destination key, the date, the ETag and the version ID, after one request
    ///
    func testACancelMidRequestReturnsTheItem() async throws {
        let gate = Gate()
        let respond = copyResult(headers: ["x-amz-version-id": "version-2"])
        let engine = CapturingHTTPClient(respond: { request in
            await gate.wait()
            return try await respond(request)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let task = Task { try await client.copy(source: .fromString("a.txt"), destination: .fromString("b.txt")) }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let item = try await task.value

        XCTAssertEqual(item, S3Item(path: "b.txt", lastModified: lastModified, eTag: eTag, versionID: "version-2"))
        XCTAssertEqual(engine.requests.count, 1)
    }

    // MARK: - Helpers

    /// Answers every request with 200, `headers`, and a CopyObject body whose `CopyObjectResult` holds `elements`, by
    /// default the LastModified and ETag of S3's docs.
    private func copyResult(
        _ elements: String = "<LastModified>2009-10-12T17:50:30.000Z</LastModified>"
            + "<ETag>&quot;9b2cf535f27731c974343645a3985328&quot;</ETag>",
        headers: [String: String] = [:]
    ) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        S3Responses.respond(status: 200, headers: headers, body: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <CopyObjectResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\(elements)</CopyObjectResult>
        """.utf8))
    }

    /// The header names a SigV4 `Authorization` header lists as signed.
    private func signedHeaders(of authorization: String) -> [String] {
        let list = authorization.components(separatedBy: "SignedHeaders=").dropFirst().first?
            .components(separatedBy: ",").first ?? ""
        return list.split(separator: ";").map(String.init)
    }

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
}
