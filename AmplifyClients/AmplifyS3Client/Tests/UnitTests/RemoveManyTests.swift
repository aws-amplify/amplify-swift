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
import SmithyRetriesAPI
import XCTest

final class RemoveManyTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// The keys go in order, 1,000 to a DeleteObjects call, and the result has every batch's entries, in the order of
    /// the batches.
    ///
    /// - Given: a client whose S3 calls are scripted to answer each DeleteObjects with its first key as an
    ///   `AccessDenied` error and its other keys as removed
    /// - When:
    ///    - `removeMany` is called for 2,500 paths with the default options
    /// - Then:
    ///    - three DeleteObjects are sent, for the default bucket: the first 1,000 keys, the next 1,000 and the last 500,
    ///      in order, each with only the keys and `quiet` false, and every other field unset
    ///    - `removedItems` has the other 2,497 keys in order, each with only its path, and `failures` the first key of
    ///      each batch, in order, with S3's code and message
    ///
    func testTheKeysGoInOrderInBatchesOfAtMost1000() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.always("DeleteObjects") { (input: DeleteObjectsInput) in
            let keys = input.delete?.objects?.compactMap(\.key) ?? []
            return DeleteObjectsOutput(
                deleted: keys.dropFirst().map { S3ClientTypes.DeletedObject(key: $0) },
                errors: keys.prefix(1).map { S3ClientTypes.Error(code: "AccessDenied", key: $0, message: "Access Denied") }
            )
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let keys = (0 ..< 2_500).map { "photos/\($0).jpg" }

        let result = try await client.removeMany(paths: keys.map { .fromString($0) })

        XCTAssertEqual(scripted.operations, ["DeleteObjects", "DeleteObjects", "DeleteObjects"])
        XCTAssertEqual(
            scripted.inputs("DeleteObjects", as: DeleteObjectsInput.self).map { String(reflecting: $0) },
            [keys[0 ..< 1_000], keys[1_000 ..< 2_000], keys[2_000...]].map { String(reflecting: expectedInput(Array($0))) }
        )
        let failed = [keys[0], keys[1_000], keys[2_000]]
        XCTAssertEqual(result.removedItems, keys.filter { !failed.contains($0) }.map { S3Item(path: $0) })
        XCTAssertEqual(result.failures, failed.map {
            S3RemoveManyResult.Failure(path: $0, code: "AccessDenied", message: "Access Denied", versionID: nil)
        })
        scripted.assertConsumed()
    }

    /// An empty list sends nothing and returns an empty result.
    ///
    /// - Given: a client whose HTTP engine records requests, and whose credentials provider and identity ID provider
    ///   count their calls
    /// - When:
    ///    - `removeMany` is called with no paths
    /// - Then:
    ///    - the result has no removed items and no failures
    ///    - no request is sent, and neither provider is called
    ///
    func testAnEmptyListSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: deleteResult(""))
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )

        let result = try await client.removeMany(paths: [])

        XCTAssertEqual(result, S3RemoveManyResult(removedItems: [], failures: []))
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// The request reaches S3 as a POST of "?delete" with the CRC32 checksum S3 requires, which the SDK computes over
    /// the body it sends, and signs.
    ///
    /// - Given: a client whose HTTP engine records requests and answers with a DeleteResult that reports both keys as
    ///   removed
    /// - When:
    ///    - `removeMany` is called for "photos/a.jpg" and "photos/b.jpg"
    /// - Then:
    ///    - one POST is sent to the default bucket's regional host, at "/?delete", with an `application/xml` body
    ///    - it has `x-amz-sdk-checksum-algorithm: crc32`, and an `x-amz-checksum-crc32` that is the CRC-32 of the body,
    ///      big-endian in base64, and no `Content-MD5`
    ///    - its signature is for us-east-1, and covers both checksum headers
    ///    - the result has both keys as removed items
    ///
    func testTheRequestCarriesTheSDKsCRC32Checksum() async throws {
        let engine = CapturingHTTPClient(respond: deleteResult(
            "<Deleted><Key>photos/a.jpg</Key></Deleted><Deleted><Key>photos/b.jpg</Key></Deleted>"
        ))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let result = try await client.removeMany(paths: [.fromString("photos/a.jpg"), .fromString("photos/b.jpg")])

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.post])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/?delete"
        ])
        let request = try XCTUnwrap(requests.first)
        let sent = try await request.body.readData()
        let body = try XCTUnwrap(sent)
        XCTAssertEqual(request.headers.value(for: "Content-Type"), "application/xml")
        XCTAssertEqual(request.headers.value(for: "x-amz-sdk-checksum-algorithm"), "crc32")
        XCTAssertEqual(request.headers.value(for: "x-amz-checksum-crc32"), crc32Checksum(of: body))
        XCTAssertNil(request.headers.value(for: "Content-MD5"))
        let authorization = request.headers.value(for: "Authorization") ?? ""
        XCTAssertTrue(authorization.contains("/us-east-1/s3/aws4_request"), authorization)
        let signedHeaders = signedHeaders(of: authorization)
        XCTAssertTrue(signedHeaders.contains("x-amz-checksum-crc32"), authorization)
        XCTAssertTrue(signedHeaders.contains("x-amz-sdk-checksum-algorithm"), authorization)
        XCTAssertEqual(result, S3RemoveManyResult(
            removedItems: [S3Item(path: "photos/a.jpg"), S3Item(path: "photos/b.jpg")],
            failures: []
        ))
    }

    /// The keys are sent as given, duplicates included: an XML parser reads back every key of the body as it was
    /// passed, with the characters XML escapes and a carriage return, which XML would otherwise read as a line feed.
    ///
    /// - Given: a client whose HTTP engine records requests and answers with an empty DeleteResult
    /// - When:
    ///    - `removeMany` is called for keys with a space, "<", ">", "&", quotes, a tab, a line feed, a carriage return,
    ///      a carriage return before a line feed, U+007F, U+0085, U+FFFD, non-Latin letters and an emoji, with the
    ///      first key again at the end
    /// - Then:
    ///    - one request is sent, and an XML parser reads from its body each key exactly, in order, the duplicate
    ///      included, and `Quiet` as "false", so S3 lists the keys it removed
    ///
    func testTheKeysAreSentAsGiven() async throws {
        let engine = CapturingHTTPClient(respond: deleteResult(""))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let keys = [
            "photos/a b.jpg", "a<b>&\"'.txt", "tab\tline\nfeed", "carriage\rreturn", "crlf\r\n.txt",
            "del\u{7F}next\u{85}replacement\u{FFFD}", "é/日本/😀.txt", "photos/a b.jpg"
        ]

        let result = try await client.removeMany(paths: keys.map { .fromString($0) })

        XCTAssertEqual(engine.requests.count, 1)
        let request = try XCTUnwrap(engine.requests.first)
        let sent = try await request.body.readData()
        let body = try XCTUnwrap(sent)
        let parsed = try XCTUnwrap(DeleteBody(parsing: body))
        XCTAssertEqual(parsed.keys, keys)
        XCTAssertEqual(parsed.quiet, "false")
        XCTAssertEqual(result, S3RemoveManyResult(removedItems: [], failures: []))
    }

    /// The result has the keys S3 reported as removed and those it did not remove, as S3 sent them: a removed key with
    /// only its path, or with the delete marker's version ID, and an error with S3's code and message, and its version
    /// ID if S3 sent one.
    ///
    /// - Given: a client whose HTTP engine answers with a DeleteResult that reports "photos/a.jpg" as removed,
    ///   "photos/b.jpg" as removed with a delete marker and its version ID, as a versioned bucket does,
    ///   "private/c.jpg" as `AccessDenied` and "photos/d.jpg" as `InternalError` with the version ID "v1"
    /// - When:
    ///    - `removeMany` is called for the four keys
    /// - Then:
    ///    - `removedItems` has "photos/a.jpg" with only its path, and "photos/b.jpg" with the marker's version ID
    ///    - `failures` has "private/c.jpg" with S3's code and message and no version ID, and "photos/d.jpg" with S3's
    ///      code and message and "v1"
    ///
    func testTheResultHasWhatS3ReportedForEachKey() async throws {
        let markerVersionID = "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo"
        let internalErrorMessage = "We encountered an internal error. Please try again."
        let engine = CapturingHTTPClient(respond: deleteResult("""
        <Deleted><Key>photos/a.jpg</Key></Deleted>
        <Deleted><Key>photos/b.jpg</Key><DeleteMarker>true</DeleteMarker>\
        <DeleteMarkerVersionId>\(markerVersionID)</DeleteMarkerVersionId></Deleted>
        <Error><Key>private/c.jpg</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>
        <Error><Key>photos/d.jpg</Key><VersionId>v1</VersionId><Code>InternalError</Code>\
        <Message>\(internalErrorMessage)</Message></Error>
        """))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let keys = ["photos/a.jpg", "photos/b.jpg", "private/c.jpg", "photos/d.jpg"]

        let result = try await client.removeMany(paths: keys.map { .fromString($0) })

        XCTAssertEqual(result.removedItems, [
            S3Item(path: "photos/a.jpg"),
            S3Item(path: "photos/b.jpg", versionID: markerVersionID)
        ])
        XCTAssertEqual(result.failures, [
            S3RemoveManyResult.Failure(path: "private/c.jpg", code: "AccessDenied", message: "Access Denied", versionID: nil),
            S3RemoveManyResult.Failure(path: "photos/d.jpg", code: "InternalError", message: internalErrorMessage, versionID: "v1")
        ])
    }

    /// A batch that the SDK retries gives the version IDs of its last attempt: in a versioned bucket, of the last of
    /// the markers S3 added, as the doc says.
    ///
    /// - Given: a client that retries once with no delay, whose HTTP engine fails the first DeleteObjects with a lost
    ///   connection, as when S3 acted on it but its answer never came, and answers the second with a DeleteResult that
    ///   reports "a.txt" as removed with the delete marker "marker-2"
    /// - When:
    ///    - `removeMany` is called for "a.txt"
    /// - Then:
    ///    - two DeleteObjects are sent, and the removed item has "marker-2" as its version ID
    ///
    func testARetriedBatchGivesItsLastMarkersVersionIDs() async throws {
        let attempts = Counter()
        let answer = deleteResult(
            "<Deleted><Key>a.txt</Key><DeleteMarker>true</DeleteMarker>"
                + "<DeleteMarkerVersionId>marker-2</DeleteMarkerVersionId></Deleted>"
        )
        let engine = CapturingHTTPClient(respond: { request in
            if attempts.increment() == 0 {
                throw URLError(.networkConnectionLost)
            }
            return try await answer(request)
        })
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.retryStrategyOptions = RetryStrategyOptions(
                    backoffStrategy: NoBackoff(),
                    maxRetriesBase: 1
                )
            }),
            dependencies: .test(engine: engine)
        )

        let result = try await client.removeMany(paths: [.fromString("a.txt")])

        XCTAssertEqual(engine.requests.map(\.method), [.post, .post])
        XCTAssertEqual(result, S3RemoveManyResult(removedItems: [S3Item(path: "a.txt", versionID: "marker-2")], failures: []))
    }

    /// S3 echoes each key in XML, whose parser turns a CR or a CRLF into an LF, so the result reports the key as sent.
    ///
    /// - Given: a client whose HTTP engine answers with a DeleteResult that echoes "dir/a\r\nb.txt" and "dir/c\rd.txt"
    ///   with raw line ends, as S3 does, and reports "dir/e\rf.txt" as `AccessDenied`
    /// - When:
    ///    - `removeMany` is called for those keys
    /// - Then:
    ///    - the removed items and the failure have the keys exactly as sent, CRs included
    ///
    func testKeysWithCarriageReturnsAreReportedAsSent() async throws {
        let engine = CapturingHTTPClient(respond: deleteResult(
            "<Deleted><Key>dir/a\r\nb.txt</Key></Deleted><Deleted><Key>dir/c\rd.txt</Key></Deleted>"
                + "<Error><Key>dir/e\rf.txt</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
        ))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let result = try await client.removeMany(paths: ["dir/a\r\nb.txt", "dir/c\rd.txt", "dir/e\rf.txt"].map { .fromString($0) })

        XCTAssertEqual(result.removedItems.map(\.path), ["dir/a\r\nb.txt", "dir/c\rd.txt"])
        XCTAssertEqual(result.failures.map(\.path), ["dir/e\rf.txt"])
    }

    /// Keys whose echoes XML would read the same, since it reads a CR or a CRLF as an LF, go in different batches, in
    /// either order, so that each comes back as it was sent; the same key twice stays in one batch.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each DeleteObjects as S3 does when it removes
    ///   every key: it echoes the request's keys, with raw line ends
    /// - When:
    ///    - `removeMany` is called for "x\r\ny" and "x\ny"; for "x\ny", "x\r\ny" and "x\ry"; and for "x\r\ny" twice
    /// - Then:
    ///    - the first sends a DeleteObjects for each key and the second too, and both get every key back as removed,
    ///      exactly as sent, in order
    ///    - the third sends one DeleteObjects with both keys, and gets the key back twice
    ///
    func testKeysWhoseEchoesWouldReadTheSameGoInDifferentBatches() async throws {
        let cases: [(keys: [String], batches: [Int])] = [
            (["x\r\ny", "x\ny"], [1, 1]),
            (["x\ny", "x\r\ny", "x\ry"], [1, 1, 1]),
            (["x\r\ny", "x\r\ny"], [2])
        ]
        for (keys, batches) in cases {
            let engine = CapturingHTTPClient(respond: Self.echoingResult())
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let result = try await client.removeMany(paths: keys.map { .fromString($0) })

            var sent: [[String]] = []
            for request in engine.requests {
                let body = try await request.body.readData()
                try sent.append(XCTUnwrap(body.flatMap { DeleteBody(parsing: $0)?.keys }))
            }
            XCTAssertEqual(sent.map(\.count), batches, "\(keys)")
            XCTAssertEqual(sent.flatMap { $0 }, keys, "\(keys)")
            XCTAssertEqual(result.removedItems.map { Array($0.path.utf8) }, keys.map { Array($0.utf8) }, "\(keys)")
            XCTAssertEqual(result.failures, [], "\(keys)")
        }
    }

    /// Keys that differ only in Unicode normalization are different keys to S3, and each is reported with the bytes it
    /// was sent with, a carriage return included.
    ///
    /// - Given: a client whose HTTP engine answers with a DeleteResult that echoes byte for byte, with raw line ends,
    ///   as S3 does, "photos/café.jpg" and "dir/café\r.txt" in NFC as removed, and the same two keys in NFD as
    ///   `AccessDenied`
    /// - When:
    ///    - `removeMany` is called for the four keys
    /// - Then:
    ///    - the removed items have the NFC keys' bytes and the failures the NFD keys', each exactly as sent
    ///
    func testKeysThatDifferOnlyInNormalizationAreReportedAsSent() async throws {
        let nfc = "photos/caf\u{E9}.jpg"
        let nfd = "photos/cafe\u{301}.jpg"
        let nfcCR = "dir/caf\u{E9}\r.txt"
        let nfdCR = "dir/cafe\u{301}\r.txt"
        let denied = { (key: String) in
            "<Error><Key>\(key)</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
        }
        let engine = CapturingHTTPClient(respond: deleteResult(
            "<Deleted><Key>\(nfc)</Key></Deleted><Deleted><Key>\(nfcCR)</Key></Deleted>" + denied(nfd) + denied(nfdCR)
        ))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let result = try await client.removeMany(paths: [nfc, nfd, nfcCR, nfdCR].map { .fromString($0) })

        // By bytes: String's and S3Item's == treat the two forms as equal.
        XCTAssertEqual(result.removedItems.map { Array($0.path.utf8) }, [nfc, nfcCR].map { Array($0.utf8) })
        XCTAssertEqual(result.failures.map { Array($0.path.utf8) }, [nfd, nfdCR].map { Array($0.utf8) })
    }

    /// A CR or a CRLF followed by a combining mark is mapped back too: XML reads the line end as an LF code unit by
    /// code unit, whatever follows it.
    ///
    /// - Given: a client whose HTTP engine answers with a DeleteResult that echoes, with raw line ends, as S3 does,
    ///   "notes/a\r\u{301}b.txt", "x/a\r\n\u{301}b" and "x/a\n\r\u{301}b" as removed, and "notes/c\r\u{FE0F}d.txt" as
    ///   `AccessDenied`; the second and third parse to different forms
    /// - When:
    ///    - `removeMany` is called for the four keys
    /// - Then:
    ///    - the removed items and the failure have the keys exactly as sent, byte for byte, none of them swapped
    ///
    func testALineEndBeforeACombiningMarkIsReportedAsSent() async throws {
        let removed = ["notes/a\r\u{301}b.txt", "x/a\r\n\u{301}b", "x/a\n\r\u{301}b"]
        let denied = "notes/c\r\u{FE0F}d.txt"
        let engine = CapturingHTTPClient(respond: deleteResult(
            removed.map { "<Deleted><Key>\($0)</Key></Deleted>" }.joined()
                + "<Error><Key>\(denied)</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
        ))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let result = try await client.removeMany(paths: (removed + [denied]).map { .fromString($0) })

        XCTAssertEqual(result.removedItems.map { Array($0.path.utf8) }, removed.map { Array($0.utf8) })
        XCTAssertEqual(result.failures.map { Array($0.path.utf8) }, [Array(denied.utf8)])
    }

    /// An entry without a key cannot be reported, so it is `.unknown`, whether S3 sent it as removed or as an error.
    ///
    /// - Given: a client whose S3 calls are scripted to answer DeleteObjects with a removed entry that has a delete
    ///   marker but no key, and then with an `AccessDenied` error without a key
    /// - When:
    ///    - `removeMany` is called for "photos/a.jpg" for each
    /// - Then:
    ///    - each throws `.unknown` saying S3's delete response has an entry without a key, suggesting a retry, with no
    ///      status, no S3 error code and nothing underneath
    ///
    func testAnEntryWithoutAKeyIsUnknown() async throws {
        let outputs = [
            DeleteObjectsOutput(deleted: [S3ClientTypes.DeletedObject(deleteMarker: true, deleteMarkerVersionId: "marker-1")]),
            DeleteObjectsOutput(errors: [S3ClientTypes.Error(code: "AccessDenied", message: "Access Denied")])
        ]
        for output in outputs {
            let scripted = ScriptedS3ServiceClient()
            scripted.once("DeleteObjects") { (_: DeleteObjectsInput) in output }
            let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

            let error = try await failure { try await client.removeMany(paths: [.fromString("photos/a.jpg")]) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "S3's delete response has an entry without a key.",
                suggestion: "Retry the operation."
            ))
            XCTAssertNil((error as? S3Error)?.underlyingError)
            scripted.assertConsumed()
        }
    }

    /// The bucket option picks the bucket every batch names and the SDK client for its region, which is never the
    /// accelerated one.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose default bucket is in us-east-1, with a `buckets` entry
    ///   "archive" in eu-west-1, and whose SDK clients are scripted, one for each region without acceleration and one
    ///   for every other key
    /// - When:
    ///    - `removeMany` is called for 1,001 paths with a `fromBucketInfo` bucket in ap-south-1, with "archive", and with
    ///      no bucket
    /// - Then:
    ///    - each region's client gets two DeleteObjects, both for its bucket, with 1,000 keys and then 1, and the client
    ///      for the other keys gets none
    ///
    func testTheBucketOptionPicksTheBucketAndTheRegionsClient() async throws {
        let cases: [(S3Bucket?, region: String, bucketName: String)] = [
            (.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "ap-south-1")), "ap-south-1", "my-photos"),
            (.fromOutputs(name: "archive"), "eu-west-1", "my-archive"),
            (nil, "us-east-1", "my-app-bucket")
        ]
        let regional = Dictionary(uniqueKeysWithValues: cases.map { testCase in
            (ServiceClientCache.Key(region: testCase.region, accelerate: false), removingClient())
        })
        let other = ScriptedS3ServiceClient()
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(serviceClientOverride: { key in regional[key] ?? other })
        )
        let paths = (0 ..< 1_001).map { S3Path.fromString("photos/\($0).jpg") }

        for (bucket, _, _) in cases {
            _ = try await client.removeMany(paths: paths, options: S3RemoveManyOptions(bucket: bucket))
        }

        for (_, region, bucketName) in cases {
            let scripted = try XCTUnwrap(regional[ServiceClientCache.Key(region: region, accelerate: false)])
            let inputs = scripted.inputs("DeleteObjects", as: DeleteObjectsInput.self)
            XCTAssertEqual(inputs.map(\.bucket), [bucketName, bucketName], region)
            XCTAssertEqual(inputs.map { $0.delete?.objects?.count }, [1_000, 1], region)
            scripted.assertConsumed()
        }
        XCTAssertEqual(other.operations, [])
    }

    /// A first batch that fails as a whole is thrown: S3 has answered no batch, so the call has nothing to return.
    ///
    /// - Given: S3 answering every DeleteObjects with 503 `SlowDown`, on a client whose SDK clients never retry
    /// - When:
    ///    - `removeMany` is called for 1,001 paths, two batches
    /// - Then:
    ///    - it throws `.service` saying S3 could not complete the request, suggesting a later retry, with status 503 and
    ///      the code `SlowDown`, after one request: the second batch is not sent
    ///
    func testAFailingFirstBatchThrows() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 503, body: S3Responses.errorXML(
            code: "SlowDown",
            message: "Please reduce your request rate."
        )))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))
        let paths = (0 ..< 1_001).map { S3Path.fromString("photos/\($0).jpg") }

        let error = try await failure { try await client.removeMany(paths: paths) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "service",
            description: "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
            suggestion: "This is usually temporary. Retry the operation later.",
            statusCode: 503,
            s3ErrorCode: "SlowDown"
        ))
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// A batch that fails as a whole after S3 answered the first ends the call, which returns what S3 reported for the
    /// batches before it, with the keys of that batch and every later one as unsent; no log line holds a key, though
    /// S3's message does.
    ///
    /// - Given: S3 answering the first DeleteObjects with a DeleteResult that reports the first key as removed and the
    ///   second as `AccessDenied`, and the second with 503 `SlowDown`, with a distinctive request ID and a message
    ///   that holds a key, on a client whose SDK clients never retry, and a sink recording every log line
    /// - When:
    ///    - `removeMany` is called for 2,001 distinctive keys, three batches
    /// - Then:
    ///    - it returns the first key as removed, the second as a failure with S3's code and message, and the 1,001 keys
    ///      from the second batch on as `unsentPaths`, in order, after two requests: the third batch is not sent
    ///    - one debug line says the objects could not be removed, with the case, status, code and request ID, and one
    ///      that the call stopped with 1,001 of 2,001 keys not answered, for `service`; no log line holds a key
    ///
    func testAFailingBatchAfterTheFirstReturnsWhatS3Reported() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let prefix = "private/secret-\(UUID().uuidString)/"
        let keys = (0 ..< 2_001).map { "\(prefix)\($0).jpg" }
        let first = deleteResult(
            "<Deleted><Key>\(keys[0])</Key></Deleted>"
                + "<Error><Key>\(keys[1])</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>"
        )
        let slowDown = S3Responses.respond(status: 503, body: S3Responses.errorXML(
            code: "SlowDown",
            message: "Please reduce your request rate for \(keys[1_000])",
            requestId: requestId
        ))
        let calls = Counter()
        let engine = CapturingHTTPClient(respond: { request in
            try await (calls.increment() == 0 ? first : slowDown)(request)
        })
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let result = try await client.removeMany(paths: keys.map { .fromString($0) })

        XCTAssertEqual(result, S3RemoveManyResult(
            removedItems: [S3Item(path: keys[0])],
            failures: [S3RemoveManyResult.Failure(path: keys[1], code: "AccessDenied", message: "Access Denied", versionID: nil)],
            unsentPaths: Array(keys[1_000...])
        ))
        XCTAssertEqual(engine.requests.count, 2)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not remove the objects: service, HTTP 503 SlowDown, request \(requestId)."
        ])
        XCTAssertTrue(sink.recorded.contains(
            "debug AmplifyS3Client: Stopped removing the objects with 1001 of 2001 keys not answered: service."
        ))
        XCTAssertFalse(sink.recorded.contains { $0.contains(prefix) })
    }

    /// A credentials provider that fails for a later batch, after S3 answered the first, ends the call the same way:
    /// it returns what S3 reported, with the keys of that batch on as unsent.
    ///
    /// - Given: a client whose SDK clients never retry, whose credentials provider answers for the first DeleteObjects
    ///   and throws for the second, whose HTTP engine answers with a DeleteResult that reports "photos/0.jpg" as
    ///   removed, and a sink recording every log line
    /// - When:
    ///    - `removeMany` is called for 1,001 paths, two batches
    /// - Then:
    ///    - it returns "photos/0.jpg" as removed and "photos/1000.jpg" as `unsentPaths`, after one request: the second
    ///      batch is never sent
    ///    - a debug line says the call stopped with 1 of 1,001 keys not answered, for `credentials`
    ///
    func testACredentialsFailureOnALaterBatchReturnsWhatS3Reported() async throws {
        let sink = RecordingLogSink.shared
        let credentials = ScriptedCredentialsProvider([nil, FixtureError()])
        let engine = CapturingHTTPClient(respond: deleteResult("<Deleted><Key>photos/0.jpg</Key></Deleted>"))
        let client = try AmplifyS3Client.test(
            options: .noRetries,
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let paths = (0 ..< 1_001).map { S3Path.fromString("photos/\($0).jpg") }

        let result = try await client.removeMany(paths: paths)

        XCTAssertEqual(result, S3RemoveManyResult(
            removedItems: [S3Item(path: "photos/0.jpg")],
            failures: [],
            unsentPaths: ["photos/1000.jpg"]
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(credentials.calls, 2)
        XCTAssertTrue(sink.recorded.contains(
            "debug AmplifyS3Client: Stopped removing the objects with 1 of 1001 keys not answered: credentials."
        ))
    }

    /// An `<Error>` body with HTTP 200 fails the batch, as the SDK reads it: it is not taken for an empty result.
    ///
    /// - Given: S3 answering the DeleteObjects with 200 and an `InternalError` error body, on a client whose SDK clients
    ///   never retry
    /// - When:
    ///    - `removeMany` is called for "photos/a.jpg"
    /// - Then:
    ///    - it throws `.service` saying S3 could not complete the request, suggesting a later retry, with the code
    ///      `InternalError` and status 500, the status the SDK gives such a response, after one request
    ///
    func testAnErrorBodyWith200FailsTheBatch() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 200, body: S3Responses.errorXML(
            code: "InternalError",
            message: "We encountered an internal error. Please try again."
        )))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.removeMany(paths: [.fromString("photos/a.jpg")]) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "service",
            description: "S3 could not complete the request. S3 returned HTTP 500 InternalError.",
            suggestion: "This is usually temporary. Retry the operation later.",
            statusCode: 500,
            s3ErrorCode: "InternalError"
        ))
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// An invalid path among valid ones, or an invalid bucket, fails before anything is sent, however many valid paths
    /// come first.
    ///
    /// - Given: a client whose HTTP engine records requests, and whose credentials provider and identity ID provider
    ///   count their calls
    /// - When:
    ///    - `removeMany` is called with an empty path after 1,500 valid ones; a path that starts with "/", and one of
    ///      1,025 bytes, each after three valid ones; paths with U+0000, U+0001, U+0008, U+000B, U+000C, U+000E,
    ///      U+001F, U+FFFE and U+FFFF, which XML 1.0 cannot carry, each after a valid one; a path with U+0001 after
    ///      1,500 valid ones, and one before an identity path; identity paths with a `fromOutputs` name that `buckets`
    ///      does not have; and no paths with that name
    /// - Then:
    ///    - each throws `.validation` with the texts of its first failing check, the bucket's before any path's, and a
    ///      path's before the next path resolves; a path's description starts with its index in `paths`, such as
    ///      "paths[3]: "
    ///    - nothing is sent, no credentials are resolved, and the identity ID provider is never called
    ///
    func testAnInvalidPathAmongValidOnesSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: deleteResult(""))
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let valid = (0 ..< 1_500).map { S3Path.fromString("photos/\($0).jpg") }
        let photo = S3Path.fromString("photos/a.jpg")
        let unknownName = S3Bucket.fromOutputs(name: "videos")
        let notXML = { (character: String, index: Int) in
            ExpectedS3Error(
                caseName: "validation",
                description: "paths[\(index)]: The path has the character \(character), which XML 1.0 cannot carry, "
                    + "and removeMany sends its paths to S3 as XML.",
                suggestion: "Remove that object with remove(path:), which sends its key in the URL."
            )
        }
        let unknownBucket = ExpectedS3Error(
            caseName: "validation",
            description: "No bucket named \"videos\" is in AmplifyS3ClientConfiguration.buckets.",
            suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
        )
        let cases: [([S3Path], S3Bucket?, ExpectedS3Error)] = [
            (valid + [.fromString("")] + valid.prefix(3), nil, ExpectedS3Error(
                caseName: "validation",
                description: "paths[1500]: The path is empty.",
                suggestion: "Pass the object's key, such as \"public/photo.jpg\"."
            )),
            (Array(valid.prefix(3)) + [.fromString("/a.txt")], nil, ExpectedS3Error(
                caseName: "validation",
                description: "paths[3]: The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the "
                    + "key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (Array(valid.prefix(3)) + [.fromString(String(repeating: "a", count: 1_025))], nil, ExpectedS3Error(
                caseName: "validation",
                description: "paths[3]: The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                suggestion: "Use a shorter path."
            )),
            ([photo, .fromString("photos/a\u{0}b.jpg")], nil, notXML("U+0000", 1)),
            ([photo, .fromString("photos/a\u{1}b.jpg")], nil, notXML("U+0001", 1)),
            ([photo, .fromString("photos/a\u{8}b.jpg")], nil, notXML("U+0008", 1)),
            ([photo, .fromString("photos/a\u{B}b.jpg")], nil, notXML("U+000B", 1)),
            ([photo, .fromString("photos/a\u{C}b.jpg")], nil, notXML("U+000C", 1)),
            ([photo, .fromString("photos/a\u{E}b.jpg")], nil, notXML("U+000E", 1)),
            ([photo, .fromString("photos/a\u{1F}b.jpg")], nil, notXML("U+001F", 1)),
            ([photo, .fromString("photos/a\u{FFFE}b.jpg")], nil, notXML("U+FFFE", 1)),
            ([photo, .fromString("photos/a\u{FFFF}b.jpg")], nil, notXML("U+FFFF", 1)),
            (valid + [.fromString("photos/a\u{1}b.jpg")], nil, notXML("U+0001", 1_500)),
            ([.fromString("photos/a\u{1}b.jpg"), .fromIdentityID { "private/\($0)/a.jpg" }], nil, notXML("U+0001", 0)),
            ([.fromIdentityID { "private/\($0)/a.jpg" }, .fromString("")], unknownName, unknownBucket),
            ([], unknownName, unknownBucket)
        ]
        for (index, (paths, bucket, expected)) in cases.enumerated() {
            let options = S3RemoveManyOptions(bucket: bucket)

            let error = try await failure { try await client.removeMany(paths: paths, options: options) }

            assertS3Error(error, expected)
            XCTAssertTrue(engine.requests.isEmpty, "case \(index)")
        }
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// In a directory bucket, or through its access point, a path that its DeleteObjects refuses, one that is all
    /// whitespace or has a control character other than a tab, line feed or carriage return, fails before anything is
    /// sent; a general purpose bucket gets such paths, and a directory bucket gets keys with the characters it allows.
    ///
    /// - Given: a client whose HTTP engine records requests and answers with an empty DeleteResult
    /// - When:
    ///    - `removeMany` is called in the directory bucket "media--use1-az4--x-s3" for "photos/a.jpg" then "   ", and
    ///      then "\n", for keys with U+007F, U+0085 and U+009F, and through its access point "media--use1-az4--xa-s3"
    ///      for "   "; then for "   " and the keys with U+007F and U+0085 in the default bucket, and for keys with a
    ///      tab, a line feed, a carriage return and spaces around a letter in the directory bucket
    /// - Then:
    ///    - each call in the directory bucket or through its access point throws `.validation` with the path's index
    ///      and what is wrong with it, suggesting `remove(path:)`, and sends nothing
    ///    - the default bucket's call sends its keys in one DeleteObjects, and the directory bucket's last call too
    ///
    func testADirectoryBucketRefusesThePathsItsDeleteObjectsRefuses() async throws {
        let engine = CapturingHTTPClient(respond: deleteResult(""))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let directory = S3RemoveManyOptions(
            bucket: .fromBucketInfo(S3BucketInfo(bucketName: "media--use1-az4--x-s3", region: "us-east-1"))
        )
        let accessPoint = S3RemoveManyOptions(
            bucket: .fromBucketInfo(S3BucketInfo(bucketName: "media--use1-az4--xa-s3", region: "us-east-1"))
        )
        let refused = { (index: Int, problem: String) in
            ExpectedS3Error(
                caseName: "validation",
                description: "paths[\(index)]: The path \(problem), and in a directory bucket S3 refuses a DeleteObjects "
                    + "request with such a key, removing none of its keys.",
                suggestion: "Remove that object with remove(path:)."
            )
        }
        let cases: [([String], S3RemoveManyOptions, ExpectedS3Error)] = [
            (["photos/a.jpg", "   "], directory, refused(1, "is all whitespace")),
            (["photos/a.jpg", "\n"], directory, refused(1, "is all whitespace")),
            (["a\u{7F}b"], directory, refused(0, "has the control character U+007F")),
            (["photos/a.jpg", "a\u{85}b"], directory, refused(1, "has the control character U+0085")),
            (["a\u{9F}b"], directory, refused(0, "has the control character U+009F")),
            (["   "], accessPoint, refused(0, "is all whitespace"))
        ]
        for (keys, options, expected) in cases {
            let error = try await failure {
                try await client.removeMany(paths: keys.map { .fromString($0) }, options: options)
            }

            assertS3Error(error, expected)
        }
        XCTAssertTrue(engine.requests.isEmpty)

        let general = ["   ", "a\u{7F}b", "a\u{85}b"]
        _ = try await client.removeMany(paths: general.map { .fromString($0) })
        let allowed = ["a\tb", "a\nb", "c\rd", " a "]
        _ = try await client.removeMany(paths: allowed.map { .fromString($0) }, options: directory)

        var sent: [[String]] = []
        for request in engine.requests {
            let body = try await request.body.readData()
            try sent.append(XCTUnwrap(body.flatMap { DeleteBody(parsing: $0)?.keys }))
        }
        XCTAssertEqual(sent, [general, allowed])
    }

    /// An identity path that cannot be resolved fails before anything is sent.
    ///
    /// - Given: a client whose HTTP engine records requests and whose credentials provider counts its calls, with no
    ///   identity ID provider, and then with one that throws
    /// - When:
    ///    - `removeMany` is called for a string path and an identity path, with each
    /// - Then:
    ///    - it throws what the resolver does: `.configuration` without a provider, and `.credentials` with the one that
    ///      throws
    ///    - nothing is sent, and no credentials are resolved
    ///
    func testAnIdentityPathThatCannotBeResolvedSendsNothing() async throws {
        let throwing: AmplifyS3ClientIdentityIDProvider = { throw FixtureError() }
        let cases: [(AmplifyS3ClientIdentityIDProvider?, ExpectedS3Error)] = [
            (nil, ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            )),
            (throwing, ExpectedS3Error(
                caseName: "credentials",
                description: "The identity ID provider could not provide an identity ID.",
                suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw."
            ))
        ]
        for (identityIDProvider, expected) in cases {
            let credentials = ScriptedCredentialsProvider()
            let engine = CapturingHTTPClient(respond: deleteResult(""))
            let client = try AmplifyS3Client.test(
                options: AmplifyS3ClientOptions(identityIDProvider: identityIDProvider),
                dependencies: .test(engine: engine),
                credentialsProvider: credentials
            )
            let paths: [S3Path] = [.fromString("photos/a.jpg"), .fromIdentityID { "private/\($0)/a.jpg" }]

            let error = try await failure { try await client.removeMany(paths: paths) }

            assertS3Error(error, expected)
            XCTAssertTrue(engine.requests.isEmpty, expected.caseName)
            XCTAssertEqual(credentials.calls, 0, expected.caseName)
        }
    }

    /// Every identity path is resolved with one identity ID: the provider is asked once for the whole call, and each
    /// path's resolver once.
    ///
    /// - Given: a client whose S3 calls are scripted to report every key as removed, and whose identity ID provider
    ///   answers "us-east-1:identity-1" and counts its calls
    /// - When:
    ///    - `removeMany` is called for 2,500 identity paths, "private/<identity ID>/<n>.jpg", whose resolvers count
    ///      their calls
    /// - Then:
    ///    - three DeleteObjects are sent, with the 2,500 keys in order, each with the identity ID
    ///    - the provider was called once and the resolvers 2,500 times, and `removedItems` has the 2,500 keys
    ///
    func testManyIdentityPathsAskTheProviderOnce() async throws {
        let identityCalls = Counter()
        let resolverCalls = Counter()
        let scripted = removingClient()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )
        let paths = (0 ..< 2_500).map { index in
            S3Path.fromIdentityID {
                resolverCalls.increment()
                return "private/\($0)/\(index).jpg"
            }
        }

        let result = try await client.removeMany(paths: paths)

        let keys = (0 ..< 2_500).map { "private/us-east-1:identity-1/\($0).jpg" }
        let inputs = scripted.inputs("DeleteObjects", as: DeleteObjectsInput.self)
        XCTAssertEqual(inputs.map { $0.delete?.objects?.count }, [1_000, 1_000, 500])
        XCTAssertEqual(inputs.flatMap { $0.delete?.objects?.compactMap(\.key) ?? [] }, keys)
        XCTAssertEqual(identityCalls.value, 1)
        XCTAssertEqual(resolverCalls.value, 2_500)
        XCTAssertEqual(result.removedItems.map(\.path), keys)
        scripted.assertConsumed()
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `removeMany`, on a client whose credentials provider and
    ///   identity ID provider count their calls
    /// - When:
    ///    - it removes 1,001 string paths, and then an identity path
    /// - Then:
    ///    - both throw `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: deleteResult(""))
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let pathLists: [[S3Path]] = [
            (0 ..< 1_001).map { .fromString("photos/\($0).jpg") },
            [.fromIdentityID { "private/\($0)/a.jpg" }]
        ]
        for paths in pathLists {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.removeMany(paths: paths)
            }
            do {
                let result = try await task.value
                XCTFail("Expected CancellationError, not \(result)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A cancel while a batch is in flight lets that batch finish, and stops the call before the next one: it returns
    /// what S3 reported, with the next batch's keys as unsent.
    ///
    /// - Given: a client whose S3 calls are scripted to hold the first DeleteObjects, which reports its keys as
    ///   removed, until the test lets it go, and a sink recording every log line
    /// - When:
    ///    - `removeMany` is called for 1,001 paths, two batches, and the task is cancelled while the first is in
    ///      flight, and then the batch is let go
    /// - Then:
    ///    - `removeMany` returns the first 1,000 keys as removed and the last as `unsentPaths`, after the one
    ///      DeleteObjects
    ///    - a debug line says the call stopped with 1 of 1,001 keys not answered, for a cancel
    ///
    func testACancelDuringABatchReturnsItAndTheUnsentKeys() async throws {
        let sink = RecordingLogSink.shared
        let gate = Gate()
        let scripted = ScriptedS3ServiceClient()
        scripted.once("DeleteObjects") { (input: DeleteObjectsInput) in
            await gate.wait()
            return DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let keys = (0 ..< 1_001).map { "photos/\($0).jpg" }
        let task = Task { try await client.removeMany(paths: keys.map { .fromString($0) }) }
        let sent = await waitUntil { scripted.operations.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let result = try await task.value

        XCTAssertEqual(result, S3RemoveManyResult(
            removedItems: keys[..<1_000].map { S3Item(path: $0) },
            failures: [],
            unsentPaths: [keys[1_000]]
        ))
        XCTAssertEqual(scripted.operations, ["DeleteObjects"])
        XCTAssertTrue(sink.recorded.contains(
            "debug AmplifyS3Client: Stopped removing the objects with 1 of 1001 keys not answered: cancelled."
        ))
        scripted.assertConsumed()
    }

    /// A cancel while the last batch is in flight returns the result, since S3 applied every batch.
    ///
    /// - Given: a client whose S3 calls are scripted to report every key as removed, holding the second DeleteObjects
    ///   until the test lets it go
    /// - When:
    ///    - `removeMany` is called for 1,001 paths, two batches, and the task is cancelled while the second is in
    ///      flight, and then the batch is let go
    /// - Then:
    ///    - `removeMany` returns all 1,001 keys as removed, and no unsent keys, after two DeleteObjects
    ///
    func testACancelDuringTheLastBatchReturnsTheResult() async throws {
        let gate = Gate()
        let scripted = ScriptedS3ServiceClient()
        scripted.once("DeleteObjects") { (input: DeleteObjectsInput) in
            DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        scripted.once("DeleteObjects") { (input: DeleteObjectsInput) in
            await gate.wait()
            return DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let keys = (0 ..< 1_001).map { "photos/\($0).jpg" }
        let task = Task { try await client.removeMany(paths: keys.map { .fromString($0) }) }
        let sent = await waitUntil { scripted.operations.count == 2 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let result = try await task.value

        XCTAssertEqual(result, S3RemoveManyResult(removedItems: keys.map { S3Item(path: $0) }, failures: []))
        XCTAssertEqual(result.unsentPaths, [])
        XCTAssertEqual(scripted.operations, ["DeleteObjects", "DeleteObjects"])
        scripted.assertConsumed()
    }

    // MARK: - Helpers

    /// The DeleteObjects input for `keys` on the default bucket: the keys alone, `quiet` false, every other field unset.
    private func expectedInput(_ keys: [String]) -> DeleteObjectsInput {
        DeleteObjectsInput(
            bucket: "my-app-bucket",
            delete: S3ClientTypes.Delete(objects: keys.map { S3ClientTypes.ObjectIdentifier(key: $0) }, quiet: false)
        )
    }

    /// A scripted S3 client that answers every DeleteObjects by reporting each of its keys as removed.
    private func removingClient() -> ScriptedS3ServiceClient {
        let scripted = ScriptedS3ServiceClient()
        scripted.always("DeleteObjects") { (input: DeleteObjectsInput) in
            DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        return scripted
    }

    /// Answers every request with 200 and a DeleteObjects body whose `DeleteResult` holds `elements`.
    private func deleteResult(_ elements: String) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        S3Responses.respond(status: 200, body: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\(elements)</DeleteResult>
        """.utf8))
    }

    /// Answers every DeleteObjects as S3 does when it removes every key: a `<Deleted>` entry for each key of the
    /// request's body, in order, with its line ends raw.
    private static func echoingResult() -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { request in
            let sent = try await request.body.readData()
            let keys = sent.flatMap { DeleteBody(parsing: $0)?.keys } ?? []
            let elements = keys.map { key in
                let escaped = key.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                return "<Deleted><Key>\(escaped)</Key></Deleted>"
            }
            return HTTPResponse(headers: Headers(), body: .data(Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\(elements.joined())</DeleteResult>
            """.utf8)), statusCode: .ok)
        }
    }

    /// The CRC-32 (IEEE) of `data` as `x-amz-checksum-crc32` carries it: its four bytes, big-endian, in base64.
    private func crc32Checksum(of data: Data) -> String {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1
            }
        }
        return withUnsafeBytes(of: (~crc).bigEndian) { Data($0) }.base64EncodedString()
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
        _ body: () async throws -> S3RemoveManyResult
    ) async throws -> Error {
        do {
            let result = try await body()
            XCTFail("Expected an error, not \(result)", file: file, line: line)
        } catch {
            return error
        }
        throw FixtureError()
    }
}

/// A retry backoff with no delay, so retries run at once.
private struct NoBackoff: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval {
        0
    }
}

/// The keys and the `Quiet` value of a DeleteObjects body, as an XML parser reads them.
private final class DeleteBody: NSObject, XMLParserDelegate {
    private(set) var keys: [String] = []
    private(set) var quiet: String?
    private var text: String?

    /// `nil` if the body is not well-formed XML.
    init?(parsing data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else {
            return nil
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text?.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "Key":
            keys.append(text ?? "")
        case "Quiet":
            quiet = text
        default:
            break
        }
        text = nil
    }
}
