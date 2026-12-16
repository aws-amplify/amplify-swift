//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import ClientRuntime
import Foundation
import SmithyHTTPAPI
import SmithyRetriesAPI
import XCTest

final class RemoveTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// The request is one DeleteObject for the bucket and the key as given, and nothing else.
    ///
    /// - Given: a client whose S3 calls are scripted, answering DeleteObject with an output that has no field set
    /// - When:
    ///    - `remove` is called for "photos/a b.jpg" with the default options
    /// - Then:
    ///    - one DeleteObject is sent, for the default bucket and the key byte for byte, with every other field unset, so
    ///      no version ID; no HEAD comes first, so whether the object exists is left to S3
    ///    - the item has the key as its path and no other value
    ///
    func testRemoveSendsOneDeleteObjectForTheBucketAndKey() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("DeleteObject") { (_: DeleteObjectInput) in DeleteObjectOutput() }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let item = try await client.remove(path: .fromString("photos/a b.jpg"))

        XCTAssertEqual(scripted.operations, ["DeleteObject"])
        let input = try XCTUnwrap(scripted.inputs("DeleteObject", as: DeleteObjectInput.self).first)
        XCTAssertEqual(
            String(reflecting: input),
            String(reflecting: DeleteObjectInput(bucket: "my-app-bucket", key: "photos/a b.jpg"))
        )
        XCTAssertEqual(item, S3Item(path: "photos/a b.jpg"))
        scripted.assertConsumed()
    }

    /// The request reaches S3 as a DELETE of the key on the bucket's regional host.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with 204, as S3 answers a DELETE
    /// - When:
    ///    - `remove` is called for "photos/a b.jpg"
    /// - Then:
    ///    - one DELETE is sent to the default bucket's regional host, for the key with its "/" kept and its space
    ///      percent-encoded, with the SDK's `x-id=DeleteObject` query and no other, signed for us-east-1
    ///    - the item's path is the key as given, not as encoded
    ///
    func testTheRequestIsADeleteOfTheKey() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 204))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.remove(path: .fromString("photos/a b.jpg"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.delete])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/a%20b.jpg?x-id=DeleteObject"
        ])
        let authorization = requests.first?.headers.value(for: "Authorization") ?? ""
        XCTAssertTrue(authorization.contains("/us-east-1/s3/aws4_request"), authorization)
        XCTAssertEqual(item, S3Item(path: "photos/a b.jpg"))
    }

    /// A key's trailing "/" reaches S3, though the SDK alone would drop it, so the object removed is the one named.
    ///
    /// - Given: S3 answering the DELETE with 204
    /// - When:
    ///    - `remove` is called for "photos/", the key of a folder marker
    /// - Then:
    ///    - one DELETE is sent, to "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/?x-id=DeleteObject"
    ///    - the item has "photos/" as its path
    ///
    func testAKeyEndingInASlashIsRemovedWithIt() async throws {
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 204))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let item = try await client.remove(path: .fromString("photos/"))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.delete])
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/?x-id=DeleteObject"
        ])
        XCTAssertEqual(item, S3Item(path: "photos/"))
    }

    /// The item's version ID is the one S3's response has, "null" included, and `nil` when it has none.
    ///
    /// - Given: S3 answering the DELETE with 204, first with `x-amz-version-id`, as a versioned bucket sends its delete
    ///   marker's version ID, and with headers the item has no field for, then with `x-amz-version-id: null`, as a
    ///   bucket with versioning suspended sends its delete marker's, then with no headers, as a bucket without
    ///   versioning answers
    /// - When:
    ///    - `remove` is called for "a.txt" for each
    /// - Then:
    ///    - the first item has the key and the version ID; the second has the version ID "null", as S3 sent it, not
    ///      `nil`; the third has only the key
    ///
    func testTheVersionIDComesFromTheResponse() async throws {
        let versionID = "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY+MTRCxf3vjVBH40Nr8X8gdRQBpUMLUo"
        let cases: [([String: String], S3Item)] = [
            (
                [
                    "x-amz-version-id": versionID,
                    "x-amz-delete-marker": "true",
                    "x-amz-request-charged": "requester",
                    "x-amz-request-id": "REQUEST1"
                ],
                S3Item(path: "a.txt", versionID: versionID)
            ),
            (["x-amz-version-id": "null", "x-amz-delete-marker": "true"], S3Item(path: "a.txt", versionID: "null")),
            ([:], S3Item(path: "a.txt"))
        ]
        for (headers, expected) in cases {
            let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 204, headers: headers))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let item = try await client.remove(path: .fromString("a.txt"))

            XCTAssertEqual(item, expected, "\(headers)")
        }
    }

    /// A DELETE that the SDK retries gives the version ID of its last attempt: in a versioned bucket, of the last of
    /// the markers S3 added, as the doc says.
    ///
    /// - Given: a client that retries once with no delay, whose HTTP engine fails the first DELETE with a lost
    ///   connection, as when S3 acted on it but its answer never came, and answers the second with 204 and
    ///   `x-amz-version-id` "marker-2"
    /// - When:
    ///    - `remove` is called for "a.txt"
    /// - Then:
    ///    - two DELETEs are sent, and the item has "marker-2" as its version ID
    ///
    func testARetriedDeleteGivesItsLastMarkersVersionID() async throws {
        let attempts = Counter()
        let answer = S3Responses.respond(status: 204, headers: ["x-amz-version-id": "marker-2"])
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

        let item = try await client.remove(path: .fromString("a.txt"))

        XCTAssertEqual(engine.requests.map(\.method), [.delete, .delete])
        XCTAssertEqual(item, S3Item(path: "a.txt", versionID: "marker-2"))
    }

    /// The bucket option picks the bucket the request names and the SDK client for its region, which is never the
    /// accelerated one.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose default bucket is in us-east-1, with a `buckets` entry
    ///   "archive" in eu-west-1, and whose SDK clients are scripted, one for each region without acceleration and one
    ///   for every other key
    /// - When:
    ///    - `remove` is called for "a.txt" with a `fromBucketInfo` bucket in ap-south-1, with "archive", and with no
    ///      bucket
    /// - Then:
    ///    - each region's client gets one DeleteObject, for its bucket and the key, and the client for the other keys
    ///      gets none
    ///
    func testTheBucketOptionPicksTheBucketAndTheRegionsClient() async throws {
        let cases: [(S3Bucket?, region: String, bucketName: String)] = [
            (.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "ap-south-1")), "ap-south-1", "my-photos"),
            (.fromOutputs(name: "archive"), "eu-west-1", "my-archive"),
            (nil, "us-east-1", "my-app-bucket")
        ]
        let regional = Dictionary(uniqueKeysWithValues: cases.map { testCase in
            let scripted = ScriptedS3ServiceClient()
            scripted.once("DeleteObject") { (_: DeleteObjectInput) in DeleteObjectOutput() }
            return (ServiceClientCache.Key(region: testCase.region, accelerate: false), scripted)
        })
        let other = ScriptedS3ServiceClient()
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(serviceClientOverride: { key in regional[key] ?? other })
        )

        for (bucket, _, _) in cases {
            try await client.remove(path: .fromString("a.txt"), options: S3RemoveOptions(bucket: bucket))
        }

        for (_, region, bucketName) in cases {
            let scripted = try XCTUnwrap(regional[ServiceClientCache.Key(region: region, accelerate: false)])
            let inputs = scripted.inputs("DeleteObject", as: DeleteObjectInput.self)
            XCTAssertEqual(inputs.map(\.bucket), [bucketName], region)
            XCTAssertEqual(inputs.map(\.key), ["a.txt"], region)
            scripted.assertConsumed()
        }
        XCTAssertEqual(other.operations, [])
    }

    /// An object the credentials may not remove is `.accessDenied`, and neither the error's texts nor the log hold the
    /// key, though S3's message does.
    ///
    /// - Given: S3 answering the DELETE with 403 `AccessDenied`, with a distinctive request ID and a message that holds
    ///   the key, on a client whose SDK clients never retry, and a sink recording every log line
    /// - When:
    ///    - `remove` is called for a distinctive key
    /// - Then:
    ///    - it throws `.accessDenied` saying S3 denied access, with status 403 and the code `AccessDenied`, after one
    ///      request; the suggestion limits its missing-object sentence to reads, and S3 sent a code, so it leaves out
    ///      the sentence about a wrong device clock or rejected credentials
    ///    - one debug line says the object could not be removed, with the case, status, code and request ID, and
    ///      neither the description, the suggestion nor any log line holds the key
    ///
    func testAForbiddenObjectIsAccessDenied() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let key = "private/secret-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 403,
            body: S3Responses.errorXML(code: "AccessDenied", message: "Access Denied to \(key)", requestId: requestId)
        ))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.remove(path: .fromString(key)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "accessDenied",
            description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
            suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
                + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
                + "list the bucket.",
            statusCode: 403,
            s3ErrorCode: "AccessDenied"
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not remove the object: accessDenied, HTTP 403 AccessDenied, request \(requestId)."
        ])
        let s3Error = try XCTUnwrap(error as? S3Error)
        XCTAssertFalse(s3Error.errorDescription.contains(key))
        XCTAssertFalse(s3Error.recoverySuggestion.contains(key))
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// A missing bucket is `.notFound`, and neither the error's texts nor the log hold the key, though S3's message does.
    ///
    /// - Given: S3 answering the DELETE with 404 `NoSuchBucket`, with a distinctive request ID and a message that holds
    ///   the key, on a client whose SDK clients never retry, and a sink recording every log line
    /// - When:
    ///    - `remove` is called for a distinctive key
    /// - Then:
    ///    - it throws `.notFound` saying the bucket does not exist, with status 404 and the code `NoSuchBucket`, after
    ///      one request
    ///    - one debug line says the object could not be removed, with the case, status, code and request ID, and
    ///      neither the description, the suggestion nor any log line holds the key
    ///
    func testAMissingBucketIsNotFound() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let key = "private/secret-\(UUID().uuidString).txt"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 404,
            body: S3Responses.errorXML(
                code: "NoSuchBucket",
                message: "The specified bucket does not exist, so \(key) cannot be removed",
                requestId: requestId
            )
        ))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.remove(path: .fromString(key)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "notFound",
            description: "The bucket does not exist. S3 returned HTTP 404 NoSuchBucket.",
            suggestion: "Check the bucket's name and region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in "
                + "the options.",
            statusCode: 404,
            s3ErrorCode: "NoSuchBucket"
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not remove the object: notFound, HTTP 404 NoSuchBucket, request \(requestId)."
        ])
        let s3Error = try XCTUnwrap(error as? S3Error)
        XCTAssertFalse(s3Error.errorDescription.contains(key))
        XCTAssertFalse(s3Error.recoverySuggestion.contains(key))
        XCTAssertFalse(sink.recorded.contains { $0.contains(key) })
    }

    /// A path or bucket that fails before S3 is asked sends nothing, and resolves no credentials.
    ///
    /// - Given: a client whose credentials provider counts its calls, and whose identity ID provider counts its calls,
    ///   is missing, or throws
    /// - When:
    ///    - `remove` is called with an empty path, a path that starts with "/", a path of 1,025 bytes, a `fromOutputs`
    ///      name that `buckets` does not have, a `fromBucketInfo` bucket with an empty name, an identity path with that
    ///      unknown name, identity paths with no identity ID provider and with one that throws, and a `fromBucketInfo`
    ///      region, "eu-west-1-", that is not a valid DNS name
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
            (.fromString(String(repeating: "a", count: 1_025)), nil, counting, ExpectedS3Error(
                caseName: "validation",
                description: "The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                suggestion: "Use a shorter path."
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
            let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 204))
            let client = try AmplifyS3Client.test(
                configuration: configuration,
                options: AmplifyS3ClientOptions(identityIDProvider: identityIDProvider),
                dependencies: .test(engine: engine),
                credentialsProvider: credentials
            )
            let options = S3RemoveOptions(bucket: bucket)

            let error = try await failure { try await client.remove(path: path, options: options) }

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
    ///    - `remove` is called twice for `fromIdentityID { "private/\($0)/photo.jpg" }`
    /// - Then:
    ///    - both DeleteObjects have the key with the identity ID, both items have that key as their path, and the
    ///      provider was called twice
    ///
    func testAnIdentityPathUsesTheIdentityId() async throws {
        let identityCalls = Counter()
        let scripted = ScriptedS3ServiceClient()
        scripted.always("DeleteObject") { (_: DeleteObjectInput) in DeleteObjectOutput() }
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )
        let path = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }

        let first = try await client.remove(path: path)
        let second = try await client.remove(path: path)

        let key = "private/us-east-1:identity-1/photo.jpg"
        XCTAssertEqual(scripted.inputs("DeleteObject", as: DeleteObjectInput.self).map(\.key), [key, key])
        XCTAssertEqual(first, S3Item(path: key))
        XCTAssertEqual(second, first)
        XCTAssertEqual(identityCalls.value, 2)
        scripted.assertConsumed()
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `remove`, on a client whose credentials provider and identity
    ///   ID provider count their calls
    /// - When:
    ///    - it removes a string path, and then an identity path
    /// - Then:
    ///    - both throw `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: S3Responses.respond(status: 204))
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
                return try await client.remove(path: path)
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

    /// A cancel is seen until the credentials provider answers; a later one, while the SDK signs the DELETE, doesn't
    /// stop it, and the DELETE that succeeds returns its item, as the doc says.
    ///
    /// - Given: a client whose credentials provider waits at a gate, and a client whose `configureClient` adds an
    ///   interceptor that cancels the calling task before the request is signed, with S3 answering 204 with a version
    ///   ID
    /// - When:
    ///    - the first client's call is cancelled while its provider waits, and the gate then opens
    ///    - the second client's call is made
    /// - Then:
    ///    - the first throws `CancellationError` and sends nothing
    ///    - the second sends one DELETE and returns its item, with the version ID
    ///
    func testACancelIsSeenUntilTheCredentialsProviderAnswers() async throws {
        let gate = Gate()
        let credentials = ScriptedCredentialsProvider(gate: gate)
        let unsent = CapturingHTTPClient(respond: S3Responses.respond(status: 204))
        let waiting = try AmplifyS3Client.test(dependencies: .test(engine: unsent), credentialsProvider: credentials)
        let task = Task { try await waiting.remove(path: .fromString("a.txt")) }
        let asked = await waitUntil { credentials.calls == 1 }
        task.cancel()
        await gate.open()
        do {
            let item = try await task.value
            XCTFail("Expected CancellationError, not \(item)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let answer = S3Responses.respond(status: 204, headers: ["x-amz-version-id": "version-2"])
        let sent = CapturingHTTPClient(respond: answer)
        let cancelling = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.addInterceptorProvider(CancellingInterceptorProvider())
            }),
            dependencies: .test(engine: sent)
        )
        let item = try await Task { try await cancelling.remove(path: .fromString("a.txt")) }.value

        XCTAssertTrue(asked)
        XCTAssertTrue(unsent.requests.isEmpty)
        XCTAssertEqual(sent.requests.map(\.method), [.delete])
        XCTAssertEqual(item, S3Item(path: "a.txt", versionID: "version-2"))
    }

    /// A remove already sent returns its item when the task is cancelled: S3 removed the object, so the success is not
    /// reported as a cancel.
    ///
    /// - Given: a client whose HTTP engine holds S3's answer, a 204 with a version ID, until the test lets it go
    /// - When:
    ///    - the task is cancelled while the request is in flight, and then the answer is let go
    /// - Then:
    ///    - `remove` returns the item with the key and the version ID, after one request
    ///
    func testACancelMidRequestReturnsTheItem() async throws {
        let gate = Gate()
        let respond = S3Responses.respond(status: 204, headers: ["x-amz-version-id": "version-2"])
        let engine = CapturingHTTPClient(respond: { request in
            await gate.wait()
            return try await respond(request)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let task = Task { try await client.remove(path: .fromString("a.txt")) }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let item = try await task.value

        XCTAssertEqual(item, S3Item(path: "a.txt", versionID: "version-2"))
        XCTAssertEqual(engine.requests.count, 1)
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
}

/// A retry backoff with no delay, so retries run at once.
private struct NoBackoff: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval {
        0
    }
}

/// Adds `CancellingInterceptor` to every SDK operation.
private struct CancellingInterceptorProvider: HttpInterceptorProvider {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        CancellingInterceptor<InputType, OutputType>()
    }
}

/// Cancels the calling task before the request is signed, after the credentials provider has answered.
private struct CancellingInterceptor<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    func modifyBeforeSigning(context: some MutableRequest<InputType, HTTPRequest>) async throws {
        withUnsafeCurrentTask { $0?.cancel() }
    }
}
