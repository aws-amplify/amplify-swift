//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// `close()` on a fake transport and a manual clock: what it releases, what every API does after it, what runs on, and
/// how it orders against a transfer API called at the same time.
final class CloseTests: XCTestCase {

    /// The error every API fails with after `close()`.
    private let closed = ExpectedS3Error(
        caseName: "configuration",
        description: "This AmplifyS3Client is closed.",
        suggestion: "Create a new AmplifyS3Client, and use it instead of this one."
    )

    private let photosScope = TransferScope(bucket: "my-photos", region: "eu-west-1")

    // MARK: - What close releases

    /// `close()` releases every lease the client holds, and its idle coordinators drain.
    ///
    /// - Given: a client that leased the default scope and another, with no transfer running
    /// - When:
    ///    - it is closed
    /// - Then:
    ///    - when `close()` returns, the client is closed and holds no lease, and neither coordinator has a lease left;
    ///      both then drain and leave the registry
    ///
    func testCloseReleasesTheLeasesAndTheIdleCoordinatorsDrain() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        _ = client.coordinator()
        _ = client.coordinator(for: photosScope)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        XCTAssertEqual(harness.registry.state(of: photosScope)?.leaseCount, 1)

        await client.close()

        XCTAssertTrue(client.core.lifecycle.isClosed)
        XCTAssertEqual(client.core.lifecycle.leasedScopes, [])
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount ?? 0, 0)
        XCTAssertEqual(harness.registry.state(of: photosScope)?.leaseCount ?? 0, 0)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    /// Closing one client releases only its own lease: another client's lease of the same idle coordinator stays.
    ///
    /// - Given: two clients that leased the same scope, with no transfer running
    /// - When:
    ///    - the first is closed
    /// - Then:
    ///    - the coordinator has one lease, the second client's, and it stays live, not draining
    ///
    func testClosingOneClientLeavesAnotherClientsIdleLeaseAlone() async throws {
        let harness = CoordinatorHarness()
        let first = try harness.makeClient()
        let second = try harness.makeClient()
        let coordinator = first.coordinator()
        XCTAssertTrue(second.coordinator() === coordinator)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 2)

        await first.close()
        await coordinator.quiesce()

        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertEqual(state.leaseCount, 1)
        XCTAssertFalse(state.isInvalidating)
        XCTAssertEqual(second.core.lifecycle.leasedScopes, [.test])
    }

    /// Concurrent `close()` calls all return, each once the client's leases are released, and its coordinators drain.
    ///
    /// - Given: a client that leased two scopes
    /// - When:
    ///    - 16 tasks close it at once
    /// - Then:
    ///    - as each call returns, neither scope has a lease left; both coordinators then drain
    ///
    func testConcurrentClosesEachReturnOnceTheLeasesAreReleased() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        _ = client.coordinator()
        _ = client.coordinator(for: photosScope)
        let registry = harness.registry
        let scopes = [TransferScope.test, photosScope]

        let leasesLeft = await withTaskGroup(of: Int.self) { group in
            for _ in 0 ..< 16 {
                group.addTask {
                    await client.close()
                    return scopes.reduce(0) { $0 + (registry.state(of: $1)?.leaseCount ?? 0) }
                }
            }
            return await group.reduce(into: [Int]()) { $0.append($1) }
        }

        XCTAssertEqual(leasesLeft, Array(repeating: 0, count: 16))
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    // MARK: - Every API after close

    /// After `close()`, every request API throws the closed error before it checks anything else, and sends nothing.
    ///
    /// - Given: a closed client whose engine records every request, with a credentials provider and an identity ID
    ///   provider that count their calls
    /// - When:
    ///    - each request API, `listTransfers` included, is called with a `fromIdentityID` path, a bucket `buckets`
    ///      lacks, and an option it would refuse where it has one: an expiry of -1, a page size of -1, an empty
    ///      delimiter
    /// - Then:
    ///    - each throws `.configuration`, "This AmplifyS3Client is closed.", with no underlying error; no request was
    ///      sent, neither provider was asked, and no coordinator was built
    ///
    func testEveryRequestAPIThrowsTheClosedErrorFirst() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let credentials = ScriptedCredentialsProvider()
        let identities = Counter()
        let registry = CoordinatorRegistry()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identities.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(registry: registry, engine: engine),
            credentialsProvider: credentials
        )
        await client.close()
        let path = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }
        let missing = S3Bucket.fromOutputs(name: "missing")

        let calls: [(String, () async throws -> Void)] = [
            ("getProperties", { _ = try await client.getProperties(path: path, options: S3GetPropertiesOptions(bucket: missing)) }),
            ("getURL", { _ = try await client.getURL(path: path, options: S3GetURLOptions(expires: -1, bucket: missing)) }),
            ("list", { _ = try await client.list(path: path, options: S3ListOptions(pageSize: -1, bucket: missing)) }),
            ("listAll", {
                _ = try await client.listAll(path: path, options: S3ListAllOptions(subpathStrategy: .exclude(delimitedBy: ""), bucket: missing))
            }),
            ("remove", { _ = try await client.remove(path: path, options: S3RemoveOptions(bucket: missing)) }),
            ("removeMany", { _ = try await client.removeMany(paths: [path], options: S3RemoveManyOptions(bucket: missing)) }),
            ("copy", { _ = try await client.copy(source: path, destination: path, options: S3CopyOptions(sourceBucket: missing)) }),
            ("listTransfers", { _ = try await client.listTransfers(options: S3ListTransfersOptions(bucket: missing)) })
        ]
        for (api, call) in calls {
            do {
                try await call()
                XCTFail("Expected \(api) to throw")
            } catch {
                assertClosed(error, api)
            }
        }

        XCTAssertEqual(engine.requests.count, 0)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identities.value, 0)
        XCTAssertEqual(registry.coordinatorCount, 0)
    }

    /// After `close()`, every transfer API returns an operation that has already failed with the closed error, and
    /// starts nothing.
    ///
    /// - Given: a closed client with a credentials provider and an identity ID provider that count their calls, and a
    ///   local file of 10 bytes
    /// - When:
    ///    - `uploadFile`, `uploadData` of 10 bytes, `downloadFile` to the local file and `downloadData` of bytes 0 to 9
    ///      are called with a `fromIdentityID` path, once with the default bucket and once with one `buckets` lacks;
    ///      the uploads with a `progressStallTimeout` of `.seconds(0)`, which they would refuse, and `uploadData` once
    ///      more with an empty key, which it would refuse before writing
    /// - Then:
    ///    - each operation is `.failed`, its value throws the closed error, and its progress is one failed snapshot at
    ///      0 bytes, of 10 for `uploadData` and of no total for the others, as for a bucket that is not valid; its
    ///      `pause()`, `resume()` and `cancel()` change nothing. No coordinator was built, no task was made, neither
    ///      provider was asked, and the local file is as it was
    ///
    func testEveryTransferAPIReturnsAnOperationThatFailedWithTheClosedError() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let identities = Counter()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identities.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: harness.dependencies,
            credentialsProvider: credentials
        )
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        await client.close()
        let path = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }

        for bucket in [nil, S3Bucket.fromOutputs(name: "missing")] {
            // The closed check comes before the stall timeout's, and before uploadData's key check.
            let fileOptions = S3UploadFileOptions(bucket: bucket, progressStallTimeout: .seconds(0))
            let dataOptions = S3UploadDataOptions(bucket: bucket, progressStallTimeout: .seconds(0))
            await assertFailedClosed(
                client.uploadFile(path: path, local: local, options: fileOptions),
                "uploadFile",
                totalBytes: nil
            )
            for key in [path, S3Path.fromString("")] {
                await assertFailedClosed(
                    client.uploadData(path: key, data: objectBytes(10), options: dataOptions),
                    "uploadData",
                    totalBytes: 10
                )
            }
            await assertFailedClosed(
                client.downloadFile(path: path, local: local, options: S3DownloadFileOptions(bucket: bucket)),
                "downloadFile",
                totalBytes: nil
            )
            await assertFailedClosed(
                client.downloadData(path: path, options: S3DownloadDataOptions(bucket: bucket, bytesRange: .closed(0 ... 9))),
                "downloadData",
                totalBytes: nil
            )
        }

        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identities.value, 0)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(10))
    }

    /// `s3Client` is not closed: after `close()` it still sends requests.
    ///
    /// - Given: a closed client whose engine answers every request with 200
    /// - When:
    ///    - `s3Client` sends a HeadObject
    /// - Then:
    ///    - it returns S3's answer, after one request to the bucket's host for the key
    ///
    func testS3ClientStillWorksAfterClose() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        await client.close()

        let output = try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "photos/a.jpg"))

        XCTAssertEqual(output.contentLength, 0)
        XCTAssertEqual(engine.requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/photos/a.jpg"
        ])
    }

    // MARK: - What runs on

    /// A request that started before `close()` runs to its end, and `close()` doesn't wait for it.
    ///
    /// - Given: a client whose engine holds the first HeadObject's response until the test lets it go, and answers any
    ///   later one at once
    /// - When:
    ///    - `getProperties` sends its HeadObject, the client is closed, and then S3 answers
    /// - Then:
    ///    - `close()` returned while the request was held, a second `getProperties` then threw the closed error, and
    ///      the first returned the object; one request was sent
    ///
    func testARequestInFlightAtCloseRunsToItsEnd() async throws {
        let gate = Gate()
        let calls = Locked(0)
        let engine = CapturingHTTPClient(respond: { request in
            var call = 0
            calls.update {
                $0 += 1
                call = $0
            }
            if call == 1 {
                await gate.wait()
            }
            return try await S3Responses.respond(status: 200, headers: ["Content-Length": "10", "ETag": "\"etag\""])(request)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let inFlight = Task { try await client.getProperties(path: .fromString("photos/a.jpg")) }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)

        await client.close()
        do {
            _ = try await client.getProperties(path: .fromString("photos/a.jpg"))
            XCTFail("Expected the closed error")
        } catch {
            assertClosed(error, "getProperties")
        }
        await gate.open()
        let item = try await inFlight.value

        XCTAssertEqual(item, S3Item(path: "photos/a.jpg", size: 10, eTag: "\"etag\""))
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// A listing that started before `close()` reads every page: the client is checked once, as the call starts, and
    /// not again before a later page.
    ///
    /// - Given: a client whose S3 calls are scripted: the answer to the first ListObjectsV2 is held until the test lets
    ///   it go, and has a continuation token; the second page has none
    /// - When:
    ///    - `listAll` asks for the first page, the client is closed, and then S3 answers
    /// - Then:
    ///    - `listAll` still asks for the second page, and returns the objects of both, after two ListObjectsV2 calls
    ///
    func testAListingThatStartedBeforeCloseReadsEveryPage() async throws {
        let gate = Gate()
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            await gate.wait()
            return ListObjectsV2Output(contents: [S3ClientTypes.Object(key: "photos/a.jpg")], nextContinuationToken: "token-2")
        }
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            ListObjectsV2Output(contents: [S3ClientTypes.Object(key: "photos/b.jpg")])
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let listing = Task { try await client.listAll(path: .fromString("photos/")) }
        let asked = await waitUntil { scripted.operations.count == 1 }
        XCTAssertTrue(asked)

        await client.close()
        await gate.open()
        let result = try await listing.value

        XCTAssertEqual(result.items.map(\.path), ["photos/a.jpg", "photos/b.jpg"])
        XCTAssertEqual(scripted.operations, ["ListObjectsV2", "ListObjectsV2"])
        scripted.assertConsumed()
    }

    /// A `removeMany` that started before `close()` sends every batch: the client is checked once, as the call starts,
    /// and not again before a later batch.
    ///
    /// - Given: a client whose S3 calls are scripted to report every key as removed, holding the first DeleteObjects
    ///   until the test lets it go
    /// - When:
    ///    - `removeMany` is called for 1,001 paths, two batches, the client is closed while the first is in flight, and
    ///      then the batch is let go
    /// - Then:
    ///    - `removeMany` still sends the second batch, and returns all 1,001 keys as removed, after two DeleteObjects
    ///
    func testARemoveManyThatStartedBeforeCloseSendsEveryBatch() async throws {
        let gate = Gate()
        let scripted = ScriptedS3ServiceClient()
        scripted.once("DeleteObjects") { (input: DeleteObjectsInput) in
            await gate.wait()
            return DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        scripted.once("DeleteObjects") { (input: DeleteObjectsInput) in
            DeleteObjectsOutput(deleted: input.delete?.objects?.map { S3ClientTypes.DeletedObject(key: $0.key) })
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let keys = (0 ..< 1_001).map { "photos/\($0).jpg" }
        let removing = Task { try await client.removeMany(paths: keys.map { .fromString($0) }) }
        let sent = await waitUntil { scripted.operations.count == 1 }
        XCTAssertTrue(sent)

        await client.close()
        await gate.open()
        let result = try await removing.value

        XCTAssertEqual(result, S3RemoveManyResult(removedItems: keys.map { S3Item(path: $0) }, failures: []))
        XCTAssertEqual(scripted.operations, ["DeleteObjects", "DeleteObjects"])
        scripted.assertConsumed()
    }

    /// A transfer running at `close()` runs on to its end with the client's credentials provider, and its operation
    /// keeps working; then the coordinator drains.
    ///
    /// - Given: a client with a credentials provider that counts its calls, and a running upload of a file of 100
    ///   bytes whose PUT the fake transport holds
    /// - When:
    ///    - the client is closed, then the upload is paused and resumed, and its second PUT completes
    /// - Then:
    ///    - the upload was still in progress after `close()`; the pause cancelled the first PUT and showed paused, and
    ///      the resume presigned a second, asking the credentials provider again; the upload completed with the
    ///      response's ETag, and the coordinator then drained
    ///
    func testATransferRunningAtCloseRunsToItsEndAndItsOperationKeepsWorking() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        let coordinator = client.coordinator()
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])

        await client.close()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .inProgress)
        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(1)])
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag\""])))
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, "\"etag\"")
        XCTAssertEqual(operation.state, .completed)
        XCTAssertEqual(credentials.calls, 2)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    /// A transfer keeps the credentials of the client that started it after that client is closed, also once another
    /// client of the bucket has taken over the coordinator.
    ///
    /// - Given: client A, with the access key `AKIDCLIENTA`, and its running download of `public/photo.jpg`
    /// - When:
    ///    - A is closed; client B, with `AKIDCLIENTB`, starts a download from the same bucket; then A's download gets
    ///      S3's 403 "Request has expired", so it is presigned again at once, and its second attempt gets the object
    /// - Then:
    ///    - after A's close the coordinator has no lease, and A's download keeps it from draining; B's download is on
    ///      that coordinator, which B's lease revived, a generation on; the URL of A's second attempt is signed with
    ///      `AKIDCLIENTA`, and B's with `AKIDCLIENTB`; A's download completes with the second attempt's bytes
    ///
    func testATransferKeepsTheCredentialsOfTheClientThatStartedItAfterClose() async throws {
        let harness = CoordinatorHarness()
        let files = try StagedFiles(for: self)
        let clientA = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDCLIENTA")
        )
        let coordinator = clientA.coordinator()
        let first = clientA.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        await clientA.close()
        // So the coordinator has applied the drain A's release sent before the checks read its entry.
        await coordinator.barrier()
        let released = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertEqual(released.leaseCount, 0)
        XCTAssertFalse(released.isInvalidating)

        let clientB = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDCLIENTB")
        )
        let second = clientB.downloadData(path: .fromString("public/video.mp4"))
        XCTAssertTrue(clientB.coordinator() === coordinator)
        XCTAssertEqual(harness.registry.state(of: .test)?.generation, released.generation + 1)
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired")
        harness.transport.emit(.completed(first.tag(), .success(TaskResponse(statusCode: 403, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        harness.transport.emit(.completed(first.tag(2), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await boundedValue(of: first)

        let requests = Dictionary(zip(harness.transport.madeTags, harness.transport.madeRequests), uniquingKeysWith: { old, _ in old })
        let credential = { (tag: TaskTag) in queryItems(of: requests[tag]?.download?.url)["X-Amz-Credential"] ?? "" }
        XCTAssertTrue(credential(first.tag(2)).hasPrefix("AKIDCLIENTA/"), credential(first.tag(2)))
        XCTAssertTrue(credential(second.tag()).hasPrefix("AKIDCLIENTB/"), credential(second.tag()))
        XCTAssertEqual(result.data, objectBytes(10))
        withExtendedLifetime(second) {}
    }

    /// An `uploadData` started before `close()` uploads to the key its path resolved to as it started, even if the
    /// identity ID provider answers another identity after `close()`.
    ///
    /// - Given: a client whose identity ID provider answers "identity-a" and counts its calls, and whose blocking-I/O
    ///   queue is held, so that an `uploadData` of 10 bytes to `private/<identity ID>/notes.txt` has asked the
    ///   provider but not written its bytes
    /// - When:
    ///    - the client is closed, the provider then answers "identity-b", the queue is let go, and S3 answers the PUT
    /// - Then:
    ///    - the PUT is for `private/identity-a/notes.txt`, the upload completes with that path, and the provider was
    ///      asked once
    ///
    func testAnUploadDataStartedBeforeCloseKeepsItsKey() async throws {
        let identity = Locked("identity-a")
        let calls = Locked(0)
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                calls.update { $0 += 1 }
                return identity.value
            })
        )
        let coordinator = harness.coordinator
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        let operation = harness.client.uploadData(path: .fromIdentityID { "private/\($0)/notes.txt" }, data: objectBytes(10))
        let asked = await waitUntil(timeout: 5) { calls.value == 1 }
        XCTAssertTrue(asked, "The provider wasn't asked while the write waited")

        await harness.client.close()
        identity.update { $0 = "identity-b" }
        held.signal()
        await coordinator.quiesce()
        let request = try XCTUnwrap(harness.requests[operation.tag()]?.upload?.request)
        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag\""])))
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(request.url?.path, "/private/identity-a/notes.txt")
        XCTAssertEqual(result.item.path, "private/identity-a/notes.txt")
        XCTAssertEqual(calls.value, 1)
    }

    /// Closing one client of a bucket leaves another client's lease and transfers alone, and the coordinator stays live
    /// until the last of them is closed.
    ///
    /// - Given: clients A and B of the same bucket, each with a running upload on the one coordinator
    /// - When:
    ///    - A is closed, then both uploads complete; B starts another upload, which completes; then B is closed
    /// - Then:
    ///    - after A's close the coordinator has B's lease only and is not draining; both uploads complete, and it stays
    ///      live once nothing runs; B's new upload runs on it; only after B's close does it drain
    ///
    func testClosingOneClientLeavesAnotherClientsLeaseAndTransfersAlone() async throws {
        let harness = CoordinatorHarness()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let clientA = try harness.makeClient()
        let clientB = try harness.makeClient()
        let coordinator = clientA.coordinator()
        XCTAssertTrue(clientB.coordinator() === coordinator)
        let uploadA = clientA.uploadFile(path: .fromString("public/a.jpg"), local: local)
        let uploadB = clientB.uploadFile(path: .fromString("public/b.jpg"), local: local)
        await coordinator.quiesce()

        await clientA.close()
        await coordinator.quiesce()
        let afterClose = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertEqual(afterClose.leaseCount, 1)
        XCTAssertFalse(afterClose.isInvalidating)
        XCTAssertEqual(clientB.core.lifecycle.leasedScopes, [.test])
        for operation in [uploadA, uploadB] {
            harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag\""])))
            _ = try await boundedValue(of: operation)
        }
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        let phase = await coordinator.phase
        XCTAssertEqual(phase, .live)

        let later = clientB.uploadFile(path: .fromString("public/c.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.completed(later.tag(), uploaded(headers: ["ETag": "\"etag\""])))
        _ = try await boundedValue(of: later)
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)

        await clientB.close()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    /// A cancelled multipart upload whose abort is in flight keeps its coordinator from draining after `close()`, until
    /// the abort ends.
    ///
    /// - Given: a client with a running multipart upload of two parts, whose AbortMultipartUpload is held
    /// - When:
    ///    - the upload is cancelled and its value throws, the client is closed, and later the abort returns
    /// - Then:
    ///    - while the abort is held the coordinator stays in the registry with no lease, not draining; once the abort
    ///      returns, it drains
    ///
    func testAMultipartAbortInFlightKeepsTheCoordinatorAfterClose() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort(after: gate)
        let local = try harness.locals.file("video.mov", size: 5 * 1_024 * 1_024 + 1)
        let coordinator = harness.coordinator
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await coordinator.quiesce()

        operation.cancel()
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        let aborting = await waitUntil { harness.calls("AbortMultipartUpload") == 1 }
        XCTAssertTrue(aborting)
        await harness.client.close()
        // Not `quiesce()`: it waits for the abort, which the gate holds.
        await coordinator.barrier()

        let state = try XCTUnwrap(harness.coordinators.registry.state(of: .test))
        XCTAssertEqual(state.leaseCount, 0)
        XCTAssertFalse(state.isInvalidating)
        await gate.open()
        let drained = await waitUntil { harness.coordinators.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        harness.s3.assertConsumed()
    }

    // MARK: - After close, the coordinator

    /// `close()` doesn't wait for a coordinator to close its session: it returns, and the coordinator closes it after.
    ///
    /// - Given: a client whose upload has completed, so its bucket's session is open, on a transport that holds every
    ///   session's invalidation until the test lets it go
    /// - When:
    ///    - the client is closed
    /// - Then:
    ///    - `close()` returns, and the coordinator drains while its session is still live; once the invalidation goes
    ///      through, the coordinator leaves the registry and no session is live
    ///
    func testCloseDoesNotWaitForTheSessionToClose() async throws {
        let invalidationGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate))
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        _ = try await boundedValue(of: client.uploadFile(path: .fromString("public/photo.jpg"), local: local))

        await client.close()
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)
        XCTAssertEqual(harness.registry.coordinatorCount, 1)

        await invalidationGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
    }

    /// A client created after `close()` while the closed client's coordinator is still closing its session gets a
    /// successor, which opens a session only once the old one is invalid.
    ///
    /// - Given: a closed client whose coordinator is draining, its session's invalidation held
    /// - When:
    ///    - a new client starts an upload to the same bucket, and then the invalidation goes through
    /// - Then:
    ///    - the upload runs on a new coordinator, which waits to open its session while the old one is live; once it is
    ///      invalid, the upload completes; there were never two live sessions, and the scope's entry is the new
    ///      coordinator's
    ///
    func testANewClientAfterCloseGetsASuccessorThatWaitsForTheOldSession() async throws {
        let invalidationGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate))
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let closedClient = try harness.makeClient()
        let old = closedClient.coordinator()
        _ = try await boundedValue(of: closedClient.uploadFile(path: .fromString("public/a.jpg"), local: local))
        await closedClient.close()
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)

        let client = try harness.makeClient()
        let operation = client.uploadFile(path: .fromString("public/b.jpg"), local: local)
        let successor = client.coordinator()
        XCTAssertFalse(successor === old)
        let waiting = await waitFor { await successor.isOpeningSession }
        XCTAssertTrue(waiting)
        XCTAssertEqual(harness.transport.openCount, 1)

        await invalidationGate.open()
        _ = try await boundedValue(of: operation)
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        let settled = await waitUntil { harness.registry.state(of: .test)?.coordinator === successor }
        XCTAssertTrue(settled)
    }

    // MARK: - A transfer racing close

    /// A transfer API call racing `close()` on another thread is either admitted, and runs to its end, or fails with
    /// the closed error, and is never lost: the client's lifecycle lock orders each submit against the close.
    ///
    /// - Given: 200 rounds, each with a new client on a transport that completes every task with a 200 and, for a
    ///   download, a staged body; in half of them the client has already leased the bucket, in the others the race's
    ///   first submit leases it
    /// - When:
    ///    - in each round, 4 threads each call one transfer API, `uploadFile`, `uploadData` of 10 bytes, `downloadFile`
    ///      and `downloadData`, at a time the round shares, and the test closes the client 0 to 38 microseconds after
    ///      it, 2 more in each of 20 rounds in turn, so that some closes come between an API's first closed check and
    ///      its submit. Threads, not tasks, so that under the strict pool too the calls and the close run at once
    /// - Then:
    ///    - each transfer either completed, or had already failed with the closed error when it returned, its progress
    ///      one failed snapshot at 0 bytes, of 10 for `uploadData` and of no total for the others; none failed
    ///      otherwise or hung, and both outcomes happened; every round's coordinator drained, so no lease leaked, and
    ///      its transport made exactly one task for each transfer that completed and none other, so no transfer that
    ///      failed closed ran. The test stops at the first round that fails, since each such round waits out a bound
    ///
    func testATransferRacingCloseIsAdmittedOrFailsClosedAndNeverLost() async throws {
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let destinations = try LocalFiles(for: self)
        let staged = try StagedFiles(for: self)
        let base = try makeTemporaryDirectory(for: self)
        var outcomes = (admitted: 0, refused: 0)
        for round in 0 ..< 200 {
            // An upload's coordinator deletes the staged file; a download takes it as its body.
            let transport = FakeTransport(onResume: { tag in
                let file = try? staged.stage(objectBytes(10))
                return [.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag\""], file: file)))]
            })
            let harness = CoordinatorHarness(transport: transport)
            let client = try AmplifyS3Client.test(
                dependencies: .test(
                    registry: harness.registry,
                    baseDirectory: base.appendingPathComponent("\(round)", isDirectory: true),
                    transport: transport,
                    clock: harness.clock
                )
            )
            if (round / 20).isMultiple(of: 2) {
                _ = client.coordinator()
            }
            let destination = destinations.url("\(round).jpg")
            let calls: [@Sendable () -> RacedCall] = [
                { RacedCall("uploadFile", client.uploadFile(path: .fromString("public/a.jpg"), local: local)) },
                { RacedCall("uploadData", client.uploadData(path: .fromString("public/b.jpg"), data: objectBytes(10)), refusedTotal: 10) },
                { RacedCall("downloadFile", client.downloadFile(path: .fromString("public/c.jpg"), local: destination)) },
                { RacedCall("downloadData", client.downloadData(path: .fromString("public/d.jpg"))) }
            ]
            let started = Locked<[RacedCall]>([])
            let threads = DispatchGroup()
            let start = DispatchTime.now().uptimeNanoseconds + 200_000
            threads.enter()
            // Threads, not tasks: under the strict pool, tasks would run one after another.
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: calls.count) { index in
                    while DispatchTime.now().uptimeNanoseconds < start {}
                    let call = calls[index]()
                    started.update { $0.append(call) }
                }
                threads.leave()
            }
            let closeAt = start + UInt64(round % 20) * 2_000
            while DispatchTime.now().uptimeNanoseconds < closeAt {}
            await client.close()
            await withCheckedContinuation { continuation in
                threads.notify(queue: .global()) { continuation.resume() }
            }

            var admitted: [TaskTag] = []
            for call in started.value {
                let label = "\(call.api) in round \(round)"
                do {
                    try await call.value()
                    XCTAssertNotEqual(call.stateOnReturn, .failed, label)
                    admitted.append(call.tag)
                    outcomes.admitted += 1
                } catch {
                    assertClosed(error, label)
                    XCTAssertEqual(call.stateOnReturn, .failed, label)
                    let snapshots = await call.snapshots()
                    XCTAssertEqual(snapshots, [S3TransferProgress(transferredBytes: 0, totalBytes: call.refusedTotal, state: .failed)], label)
                    outcomes.refused += 1
                }
            }
            let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
            XCTAssertTrue(drained, "round \(round)")
            // A refused operation's ID is new: a transfer that ran though refused shows only as an extra task.
            XCTAssertEqual(Set(transport.madeTags), Set(admitted), "round \(round)")
            XCTAssertEqual(transport.madeTags.count, admitted.count, "round \(round)")
            // A regression fails many rounds, each after a bounded wait, so stop at the first.
            if (testRun?.totalFailureCount ?? 0) > 0 {
                return
            }
        }
        XCTAssertEqual(outcomes.admitted + outcomes.refused, 800)
        XCTAssertGreaterThan(outcomes.admitted, 0)
        XCTAssertGreaterThan(outcomes.refused, 0)
    }

    // MARK: - Helpers

    /// Fails unless `error` is the closed error, with no underlying error.
    private func assertClosed(_ error: Error, _ api: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let s3Error = error as? S3Error else {
            return XCTFail("\(api) threw \(error)", file: file, line: line)
        }
        XCTAssertEqual(s3Error.caseName, closed.caseName, api, file: file, line: line)
        XCTAssertEqual(s3Error.errorDescription, closed.description, api, file: file, line: line)
        XCTAssertEqual(s3Error.recoverySuggestion, closed.suggestion, api, file: file, line: line)
        XCTAssertNil(s3Error.underlyingError, api, file: file, line: line)
    }

    /// Fails unless `operation` has already failed with the closed error, at 0 of `totalBytes` bytes, and its controls
    /// change nothing.
    private func assertFailedClosed<Value>(
        _ operation: S3Operation<Value>,
        _ api: String,
        totalBytes: Int64?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertEqual(operation.state, .failed, api, file: file, line: line)
        operation.pause()
        operation.resume()
        operation.cancel()
        var snapshots: [S3TransferProgress] = []
        for await snapshot in operation.progress {
            snapshots.append(snapshot)
        }
        XCTAssertEqual(snapshots, [S3TransferProgress(transferredBytes: 0, totalBytes: totalBytes, state: .failed)], api, file: file, line: line)
        do {
            _ = try await operation.value
            XCTFail("Expected \(api) to fail", file: file, line: line)
        } catch {
            assertClosed(error, api, file: file, line: line)
        }
    }
}

/// A transfer API's operation from the race with `close()`, with its state when the API returned.
private struct RacedCall: Sendable {
    let api: String
    let stateOnReturn: S3TransferState
    /// The tag of its first task.
    let tag: TaskTag
    /// The total of its one snapshot if it failed closed.
    let refusedTotal: Int64?
    /// Waits for its value within `boundedValue`'s bound.
    let value: @Sendable () async throws -> Void
    /// Its progress, to the end.
    let snapshots: @Sendable () async -> [S3TransferProgress]

    init<Value: Sendable>(_ api: String, _ operation: S3Operation<Value>, refusedTotal: Int64? = nil) {
        self.api = api
        self.stateOnReturn = operation.state
        self.tag = operation.tag()
        self.refusedTotal = refusedTotal
        self.value = { _ = try await boundedValue(of: operation) }
        self.snapshots = {
            var snapshots: [S3TransferProgress] = []
            for await snapshot in operation.progress {
                snapshots.append(snapshot)
            }
            return snapshots
        }
    }
}
