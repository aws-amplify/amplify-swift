//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// `listTransfers` for this launch's transfers, on a fake transport and a manual clock (D17): which it lists, in which
/// order, with which operation, a finished one once, and how it checks its bucket and holds its coordinator.
final class ListTransfersTests: XCTestCase {

    private let photos = S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")

    // MARK: - Operations

    /// A running upload is listed with its own operation, and what it is.
    ///
    /// - Given: an upload of a local file to `public/photo.jpg`, started at 5 s and running, whose operation the app
    ///   holds
    /// - When:
    ///    - the default bucket's transfers are listed
    /// - Then:
    ///    - the upload is listed alone, with that same `S3Operation`, its ID, its key, the default bucket and region,
    ///      the local file and its start date
    ///
    func testARunningUploadIsListedWithItsOwnOperation() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        harness.clock.advance(to: seconds(5))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.count, 1)
        let transfer = try XCTUnwrap(listed.first)
        XCTAssertTrue(try transfer.uploadOperation() === operation)
        XCTAssertEqual(transfer.transferID, operation.transferID)
        XCTAssertEqual(transfer.path, "public/photo.jpg")
        XCTAssertEqual(transfer.bucket, S3BucketInfo(bucketName: "my-app-bucket", region: "us-east-1"))
        XCTAssertEqual(transfer.localURL, local)
        XCTAssertEqual(transfer.createdAt, Date(timeIntervalSinceReferenceDate: 5))
    }

    /// Every persisted kind is listed, oldest first, each with its local file; `downloadData` never is (D15).
    ///
    /// - Given: an `uploadFile` started at 1 s, an `uploadData` at 2 s, a `downloadFile` at 3 s and a `downloadData` at
    ///   4 s, all running
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the three persisted ones are listed in the order they started, as two uploads and a download, with the
    ///      upload's file, no file for `uploadData`, and the download's destination; the `downloadData` is not
    ///
    func testEveryPersistedKindIsListedOldestFirstAndDownloadDataIsNot() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let locals = try LocalFiles(for: self)
        let local = try locals.file("photo.jpg", holding: objectBytes(10))
        let destination = locals.url("video.mp4")
        harness.clock.advance(to: seconds(1))
        let upload = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        harness.clock.advance(to: seconds(2))
        let data = client.uploadData(path: .fromString("public/note.txt"), data: objectBytes(10))
        harness.clock.advance(to: seconds(3))
        let file = client.downloadFile(path: .fromString("public/video.mp4"), local: destination)
        harness.clock.advance(to: seconds(4))
        let memory = client.downloadData(path: .fromString("public/song.mp3"))
        await client.coordinator().quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [upload.transferID, data.transferID, file.transferID])
        XCTAssertTrue(try listed[0].uploadOperation() === upload)
        XCTAssertTrue(try listed[1].uploadOperation() === data)
        XCTAssertTrue(try listed[2].downloadOperation() === file)
        XCTAssertEqual(listed.map(\.localURL), [local, nil, destination])
        XCTAssertEqual(listed.map(\.path), ["public/photo.jpg", "public/note.txt", "public/video.mp4"])
        withExtendedLifetime(memory) {}
    }

    /// A transfer whose operation was released is listed with a new one, which two lists at once agree on, and which
    /// works as the first did.
    ///
    /// - Given: a running upload whose operation the app has released
    /// - When:
    ///    - the transfers are listed twice at once, and then the upload's task completes
    /// - Then:
    ///    - both lists have the upload with one and the same new operation, of its ID, in progress; its `value` is the
    ///      uploaded object
    ///
    func testTwoListsAtOnceAgreeOnOneNewOperation() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        var operation: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let id = try XCTUnwrap(operation).transferID
        let tag = try XCTUnwrap(operation).tag()
        await coordinator.quiesce()
        operation = nil
        await coordinator.quiesce()

        async let first = client.listTransfers()
        async let second = client.listTransfers()
        let (one, other) = try await (first, second)

        XCTAssertEqual(one.map(\.transferID), [id])
        XCTAssertEqual(other.map(\.transferID), [id])
        let relisted = try XCTUnwrap(one.first).uploadOperation()
        XCTAssertTrue(try XCTUnwrap(other.first).uploadOperation() === relisted)
        XCTAssertEqual(relisted.state, .inProgress)
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: relisted)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
    }

    /// A transfer whose operation was released while a progress stream still holds its handle is listed with a new
    /// operation around that handle, so the stream goes on.
    ///
    /// - Given: a running upload whose operation the app has released while it still consumes a progress stream of it
    /// - When:
    ///    - the transfers are listed, and then the upload sends 40 bytes and completes
    /// - Then:
    ///    - the new operation has the stream's handle; the stream ends with the completed snapshot, and the operation's
    ///      `value` is the object
    ///
    func testAHandleAProgressStreamHoldsIsListedAgain() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        let coordinator = client.coordinator()
        var operation: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let tag = try XCTUnwrap(operation).tag()
        await coordinator.quiesce()
        let (recorder, consuming) = startRecording(try XCTUnwrap(operation).progress)
        weak var handle: TransferHandle<S3UploadResult>?
        handle = operation?.handle
        operation = nil
        await coordinator.quiesce()
        XCTAssertNotNil(handle)

        let listed = try await client.listTransfers()

        let relisted = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertTrue(relisted.handle === handle)
        harness.transport.emit(.progress(tag, bytes: 40, total: 100))
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: relisted)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        await consuming.value
        XCTAssertEqual(recorder.snapshots.last, .completed)
    }

    // MARK: - A finished transfer no handle got

    /// A transfer that finished after its operation was released is listed once, its result at once, and its record
    /// then goes.
    ///
    /// - Given: an upload whose operation was released while it ran, and which then completed, so the store keeps its
    ///   completed record, undelivered
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has the upload, completed, its `value` the object at once; the record is then deleted, and
    ///      the second list is empty
    ///
    func testAFinishedTransferNoHandleGotIsListedOnceThenItsRecordGoes() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        var operation: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let id = try XCTUnwrap(operation).transferID
        let tag = try XCTUnwrap(operation).tag()
        await coordinator.quiesce()
        operation = nil
        await coordinator.quiesce()
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"])))
        await coordinator.quiesce()
        var log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 completed"])

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        let finished = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(finished.state, .completed)
        let result = try await finished.value
        XCTAssertEqual(result.item, S3Item(
            path: "public/photo.jpg",
            size: 10,
            eTag: "\"etag-1\"",
            contentType: "application/octet-stream",
            versionID: "version-1"
        ))
        await coordinator.quiesce()
        log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 completed", "delete"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A result only a progress stream saw, since the stream outlived its operation, reached no operation: the transfer
    /// is listed once, with the result, and its record then goes.
    ///
    /// - Given: an upload of a file of 10 bytes whose progress stream a task consumes, and whose operation is then
    ///   released, and a store that records its writes
    /// - When:
    ///    - its task completes with 403 `AccessDenied`, then the transfers are listed, and listed again
    /// - Then:
    ///    - the stream gets the failed final snapshot; the store saved the failed record and didn't delete it; the first
    ///      list has the upload, failed, whose `value` throws `.accessDenied`; the record is then deleted, and the
    ///      second list is empty
    ///
    func testAResultOnlyAProgressStreamSawIsListedOnce() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        weak var released: S3Operation<S3UploadResult>?
        // Built in a closure, so only the stream, its consumer, the ID and the tag outlive the operation.
        let (recorder, consumer, id, tag) = { () -> (ProgressRecorder, Task<Void, Never>, String, TaskTag) in
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            released = operation
            let (recorder, consumer) = startRecording(operation.progress)
            return (recorder, consumer, operation.transferID, operation.tag())
        }()
        await coordinator.quiesce()
        XCTAssertNil(released)

        harness.transport.emit(.completed(tag, uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        await consumer.value
        await coordinator.quiesce()
        XCTAssertEqual(recorder.snapshots.last?.state, .failed)
        var log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 failed"])

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        let failed = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(failed.state, .failed)
        let error = try await uploadFailure(of: failed)
        XCTAssertEqual(error.caseName, "accessDenied")
        await coordinator.quiesce()
        log = await store.log
        XCTAssertEqual(log.last, "delete")
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A failed multipart upload whose operation was released is listed while its abort is in flight, once: the list
    /// delivers it, so once the abort clears, its record goes as a delivered one's.
    ///
    /// - Given: a multipart upload whose operation was released, and whose part 1 then failed with S3's 403, so it ended
    ///   and sent AbortMultipartUpload, which S3 holds
    /// - When:
    ///    - the transfers are listed while the abort is held, then the abort goes through, and they are listed again
    /// - Then:
    ///    - the first list has the upload, whose `value` throws `.accessDenied`, and its record is saved delivered; once
    ///      the abort clears the record is deleted, and the second list is empty
    ///
    func testAFailedUploadIsListedOnceWhileItsAbortIsInFlight() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        let abortGate = Gate()
        harness.scriptAbort(after: abortGate)
        let local = try harness.locals.file("video.mov", size: 10 * MultipartFixture.mebibyte + 1)
        var operation: S3Operation<S3UploadResult>? = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let id = try XCTUnwrap(operation).transferID
        let part1 = try XCTUnwrap(operation).partTag(1)
        await harness.quiesce()
        operation = nil
        await harness.quiesce()
        harness.transport.emit(.completed(part1, uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        let aborting = await waitUntil { harness.calls("AbortMultipartUpload") == 1 }
        XCTAssertTrue(aborting)
        let coordinator = harness.coordinator
        // Its result went to no handle, and its record waits for the abort.
        let undelivered = await waitFor { await coordinator.delivery(of: TransferID(id)) == false }
        XCTAssertTrue(undelivered)

        let listed = try await harness.client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "accessDenied")
        // The list queued the write; the writer applies it on a task of its own.
        await coordinator.writer.flush()
        let marked = await store.upserts.last
        XCTAssertEqual(marked?.delivered, true)
        XCTAssertEqual(marked?.uploadId, "mpu-1")
        await abortGate.open()
        await harness.quiesce()
        let log = await store.log
        XCTAssertEqual(log.last, "delete")
        let again = try await harness.client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A transfer this coordinator took in before it read its store, and which finished as the store was read, isn't
    /// listed again: the read saw its terminal record before the delete its delivery queued.
    ///
    /// - Given: a coordinator succeeding one whose session's invalidation is held, so its store writes wait, and an
    ///   upload of a client of it, cancelled once its first record is queued, so its terminal record is queued after
    /// - When:
    ///    - the transfers are listed, which queues the store's read after that, and then the invalidation goes through
    /// - Then:
    ///    - the upload's `value` throws `.cancelled`; the list doesn't have the upload, and its record is deleted
    ///
    func testATransferThatFinishedAsTheStoreWasReadIsNotListedAgain() async throws {
        let invalidationGate = Gate()
        let harness = try ReattachHarness(for: self, transport: .completingEveryTask(invalidationGate: invalidationGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        var clientA: AmplifyS3Client? = try harness.makeClient()
        _ = try await boundedValue(of: try XCTUnwrap(clientA).uploadFile(path: .fromString("public/a.jpg"), local: local))
        clientA = nil
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)
        let clientB = try harness.makeClient()
        let coordinator = clientB.coordinator()
        let operation = clientB.uploadFile(path: .fromString("public/b.jpg"), local: local)
        // Its first record is queued, and its task waits for the session, which waits for the predecessor.
        let starting = await waitFor { await coordinator.isOpeningSession }
        XCTAssertTrue(starting)
        operation.cancel()
        await coordinator.barrier()

        let listing = Task { try await clientB.listTransfers() }
        let loading = await waitFor { await coordinator.reattach == .loading }
        XCTAssertTrue(loading)
        await invalidationGate.open()
        let listed = try await listing.value

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        XCTAssertEqual(listed.map(\.transferID), [])
        await coordinator.quiesce()
        let writes = await harness.store.writes
        XCTAssertEqual(writes.last, .delete(TransferID(operation.transferID)))
    }

    // MARK: - The order

    /// The list is oldest first by start date, whatever order the coordinator took the transfers in: an upload started
    /// before the store was read comes after an older one the store held.
    ///
    /// - Given: a store holding a paused upload started at 1 s, and a client that starts an upload at 5 s, before the
    ///   bucket's store is read
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the stored upload comes first, then the new one
    ///
    func testTheListIsOldestFirstByStartDate() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: local, state: .paused, created: 1)])
        let client = try harness.makeClient()
        harness.coordinators.clock.advance(to: seconds(5))
        let operation = client.uploadFile(path: .fromString("public/new.jpg"), local: local)
        await client.coordinator().quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", operation.transferID])
        XCTAssertEqual(listed.map(\.createdAt), [Date(timeIntervalSinceReferenceDate: 1), Date(timeIntervalSinceReferenceDate: 5)])
    }

    // MARK: - The call

    /// A call whose task is cancelled while it waits for reattach throws `CancellationError` and hands out nothing: a
    /// finished transfer it would have listed stays for the next call.
    ///
    /// - Given: a store holding a completed upload no handle got, and a session that holds its first listing
    /// - When:
    ///    - the transfers are listed, the listing task is cancelled while the listing is held, the listing goes on, and
    ///      the transfers are listed again
    /// - Then:
    ///    - the first call throws `CancellationError`, and the store gets no write; the second call lists the upload,
    ///      completed
    ///
    func testACancelledCallHandsOutNothing() async throws {
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload("upload-1", of: local).finished(.completed, eTag: "\"etag-1\"")])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        listing.cancel()
        await listGate.open()

        do {
            let listed = try await listing.value
            XCTFail("Expected the cancelled call to throw, not to list \(listed.map(\.transferID))")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await client.coordinator().quiesce()
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
        let listed = try await client.listTransfers()
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        XCTAssertEqual(try XCTUnwrap(listed.first).uploadOperation().state, .completed)
    }

    /// The session's first opening, which a list may start from the app's own task, runs at the coordinator's
    /// priority, not the caller's.
    ///
    /// - Given: a client of a bucket whose session hasn't opened, with a store that holds its file
    /// - When:
    ///    - the transfers are listed from a task of background priority
    /// - Then:
    ///    - the session opened once, at the coordinator's priority or above
    ///
    func testTheSessionOpensAtTheCoordinatorsPriority() async throws {
        let harness = CoordinatorHarness { _, _ in RecordingTransferStore() }
        let client = try harness.makeClient()
        let returned = Locked(false)

        Task.detached(priority: .background) {
            _ = try? await client.listTransfers()
            returned.update { $0 = true }
        }

        let listed = await waitUntil { returned.value }
        XCTAssertTrue(listed)
        XCTAssertEqual(harness.transport.openPriorities.count, 1)
        let priority = try XCTUnwrap(harness.transport.openPriorities.first)
        XCTAssertGreaterThanOrEqual(priority.rawValue, TransferCoordinator.taskPriority.rawValue)
    }

    /// The coordinator keeps at most `undeliveredLimit` finished transfers no handle got in memory: once it holds that
    /// many, a transfer of its own that finishes with no handle stays in the store alone, for a later coordinator.
    ///
    /// - Given: a store holding as many completed uploads no handle got as the limit, and an upload of this launch whose
    ///   operation was released, and which then completed
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the stored uploads are listed, and the new one is not; its completed record is kept, undelivered
    ///
    func testTheCoordinatorKeepsABoundedNumberOfFinishedTransfers() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        let stored = try (0 ..< TransferCoordinator.undeliveredLimit).map { index in
            try TransferRecord.upload("upload-\(index)", of: local, created: TimeInterval(index)).finished(.completed, eTag: "\"etag\"")
        }
        await harness.seed(stored)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        var operation: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/new.jpg"), local: local)
        let id = try XCTUnwrap(operation).transferID
        let tag = try XCTUnwrap(operation).tag()
        await coordinator.quiesce()
        operation = nil
        await coordinator.quiesce()
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-new\""])))
        await coordinator.quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.count, TransferCoordinator.undeliveredLimit)
        XCTAssertFalse(listed.contains { $0.transferID == id })
        await coordinator.quiesce()
        let writes = await harness.store.writes
        XCTAssertFalse(writes.contains(.delete(TransferID(id))))
        let upserts = await harness.store.upserts
        let kept = upserts.last { $0.id.stringValue == id }
        XCTAssertEqual(kept?.state, .completed)
        XCTAssertEqual(kept?.delivered, false)
    }

    /// The bound holds for the finished transfers the coordinator reads from its store too: it keeps the oldest
    /// `undeliveredLimit`, and the rest stay in the store alone, undelivered, for a later coordinator.
    ///
    /// - Given: a store holding one more completed upload no handle got than the limit, each started a second after the
    ///   one before
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the oldest `undeliveredLimit` are listed, and their records deleted; the newest isn't listed, and its record
    ///      is left in the store, unwritten
    ///
    func testTheCoordinatorKeepsABoundedNumberOfTheFinishedTransfersItLoads() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        let limit = TransferCoordinator.undeliveredLimit
        let stored = try (0 ... limit).map { index in
            try TransferRecord.upload("upload-\(index)", of: local, created: TimeInterval(index)).finished(.completed, eTag: "\"etag\"")
        }
        await harness.seed(stored)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.count, limit)
        XCTAssertEqual(listed.last?.transferID, "upload-\(limit - 1)")
        XCTAssertFalse(listed.contains { $0.transferID == "upload-\(limit)" })
        await client.coordinator().quiesce()
        let writes = await harness.store.writes
        XCTAssertEqual(writes.count, limit)
        XCTAssertFalse(writes.contains(.delete(TransferID("upload-\(limit)"))))
        let left = try await harness.store.load().map(\.record.id.stringValue)
        XCTAssertEqual(left, ["upload-\(limit)"])
    }

    // MARK: - The bucket

    /// A bucket that is not valid fails as in the other APIs, and nothing is leased.
    ///
    /// - Given: a client
    /// - When:
    ///    - the transfers of a `fromOutputs` name that `buckets` lacks are listed, and those of a `fromBucketInfo`
    ///      bucket with an empty name
    /// - Then:
    ///    - each throws `.validation` naming the problem, and no coordinator was built
    ///
    func testABucketThatIsNotValidThrowsValidation() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let cases: [(S3Bucket, String)] = [
            (.fromOutputs(name: "missing"), "No bucket named \"missing\" is in AmplifyS3ClientConfiguration.buckets."),
            (.fromBucketInfo(S3BucketInfo(bucketName: "", region: "us-east-1")), "The bucket in S3Bucket.fromBucketInfo has an empty or blank bucket name.")
        ]

        for (bucket, description) in cases {
            do {
                _ = try await client.listTransfers(options: S3ListTransfersOptions(bucket: bucket))
                XCTFail("Expected \(description)")
            } catch {
                assertValidation(error, description)
            }
        }

        XCTAssertEqual(harness.registry.coordinatorCount, 0)
    }

    /// Each bucket lists its own transfers, with its bucket and region.
    ///
    /// - Given: running uploads to the default bucket and to `my-photos` in `eu-west-1`
    /// - When:
    ///    - the default bucket's transfers are listed, and `my-photos`'s
    /// - Then:
    ///    - each list has its bucket's upload alone, with that bucket and region
    ///
    func testEachBucketListsItsOwnTransfers() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let toDefault = client.uploadFile(path: .fromString("public/a.jpg"), local: local)
        let toPhotos = client.uploadFile(
            path: .fromString("public/b.jpg"),
            local: local,
            options: S3UploadFileOptions(bucket: .fromBucketInfo(photos))
        )
        await client.coordinator().quiesce()
        await client.coordinator(for: TransferScope(bucket: "my-photos", region: "eu-west-1")).quiesce()

        let defaults = try await client.listTransfers()
        let photoTransfers = try await client.listTransfers(options: S3ListTransfersOptions(bucket: .fromBucketInfo(photos)))

        XCTAssertEqual(defaults.map(\.transferID), [toDefault.transferID])
        XCTAssertEqual(photoTransfers.map(\.transferID), [toPhotos.transferID])
        XCTAssertEqual(photoTransfers.map(\.bucket), [photos])
    }

    /// A client lists only the transfers of its own `cacheIdentifier`: another user's client of the bucket, and one
    /// with none, list none of them.
    ///
    /// - Given: clients of the bucket with the `cacheIdentifier` "user-a", "user-b" and none, and A's upload, paused
    /// - When:
    ///    - each client lists the bucket's transfers
    /// - Then:
    ///    - A's list has its upload, paused; B's and the shared client's lists are empty
    ///
    func testAClientListsOnlyItsCacheIdentifiersTransfers() async throws {
        let harness = CoordinatorHarness()
        let clientA = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"), dependencies: harness.dependencies)
        let clientB = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(cacheIdentifier: "user-b"), dependencies: harness.dependencies)
        let shared = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let userA = TransferScope(bucket: "my-app-bucket", region: "us-east-1", cacheIdentifier: "user-a")
        let upload = clientA.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await clientA.coordinator(for: userA).quiesce()
        upload.pause()
        await clientA.coordinator(for: userA).quiesce()

        let listedByA = try await clientA.listTransfers()
        let listedByB = try await clientB.listTransfers()
        let listedByShared = try await shared.listTransfers()

        XCTAssertEqual(listedByA.map(\.transferID), [upload.transferID])
        XCTAssertEqual(try XCTUnwrap(listedByA.first).uploadOperation().state, .paused)
        XCTAssertEqual(listedByB.map(\.transferID), [])
        XCTAssertEqual(listedByShared.map(\.transferID), [])
    }

    /// A paused `uploadData` whose resume reached its coordinator as it drained keeps its staged copy (#4472): the
    /// store keeps its paused record, so a client lists it after the drain, paused, and its resume completes it from
    /// that copy.
    ///
    /// - Given: a client the test releases, and an upload of 10 bytes to `public/notes.txt` whose PUT ran and which was
    ///   paused, its paused record saved, on a session whose invalidation waits for the test
    /// - When:
    ///    - its operation is released, then its client, so the coordinator drains; the upload is resumed meanwhile,
    ///      which the draining coordinator ends; the invalidation is let through, and another client lists the bucket's
    ///      transfers, resumes the upload, and its new PUT completes
    /// - Then:
    ///    - the list has the upload, paused; its new PUT sends the staged copy's 10 bytes, and it completes
    ///
    func testAnUploadDataWhoseCopyOutlivedADrainIsResumedByAnotherClient() async throws {
        let gate = Gate()
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(invalidationGate: gate), store: store)
        var client: AmplifyS3Client? = try harness.releasableClient()
        var operation = client?.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        // Only through this client, whose release then drains the coordinator.
        let coordinator = try XCTUnwrap(client).coordinator()
        let id = try TransferID(XCTUnwrap(operation).transferID)
        await coordinator.quiesce()
        operation?.pause()
        await coordinator.quiesce()
        await coordinator.quiesce()
        operation = nil
        client = nil
        coordinator.control.send(.resume, for: id, from: ResumeSender())
        let ended = await waitFor { await coordinator.transferCount == 0 }
        XCTAssertTrue(ended)
        await gate.open()
        let drained = await waitUntil { harness.coordinators.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        await coordinator.blockingIO.flush()

        let listed = try await harness.client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id.stringValue])
        let resumed = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(resumed.state, .paused)
        resumed.resume()
        let made = await waitUntil { harness.transport.madeTags.count == 2 }
        XCTAssertTrue(made, "\(harness.transport.madeTags)")
        let tag = try XCTUnwrap(harness.transport.madeTags.last)
        let sent = try XCTUnwrap(harness.transport.madeRequests.last?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: sent), objectBytes(10))
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await boundedValue(of: resumed)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// An app extension runs no transfer, so it lists none: `listTransfers` throws `.configuration`, which tells it to
    /// list them from the containing app.
    ///
    /// - Given: a client whose process's main bundle is an `.appex`, whose stores are counted
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it throws `.configuration`, naming the limitation, and suggesting the containing app list the transfers; no
    ///      store was built and no session opened
    ///
    func testAnAppExtensionListsNoTransfers() async throws {
        let storesMade = Locked(0)
        let harness = CoordinatorHarness { _, _ in
            storesMade.update { $0 += 1 }
            return InMemoryTransferStore(mode: .persistent)
        }
        var dependencies = harness.dependencies
        dependencies.bundle = .shareExtension
        let client = try AmplifyS3Client.test(dependencies: dependencies)

        do {
            _ = try await client.listTransfers()
            XCTFail("Expected the app extension's refusal")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "configuration",
                description: "This process is an app extension, and AmplifyS3Client does not support transfers from app extensions.",
                suggestion: "List the bucket's transfers from the containing app."
            ))
        }
        XCTAssertEqual(storesMade.value, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    // MARK: - Its lease

    /// `listTransfers` holds a lease of its own while it waits, so a `close()` meanwhile can't let the coordinator
    /// drain under it.
    ///
    /// - Given: a client whose bucket's session holds its first listing of its tasks
    /// - When:
    ///    - the transfers are listed, the client is closed while the listing waits, and then the listing goes on
    /// - Then:
    ///    - after the close the coordinator has one lease, the call's, and isn't draining; the call returns no transfer,
    ///      and then the coordinator drains
    ///
    func testListTransfersHoldsALeaseOfItsOwnWhileItWaits() async throws {
        let listGate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(listGate: listGate)) { _, _ in RecordingTransferStore() }
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        await client.close()
        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertEqual(state.leaseCount, 1)
        XCTAssertFalse(state.isInvalidating)
        await listGate.open()
        let listed = try await listing.value

        XCTAssertEqual(listed.count, 0)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }
}

private extension MultipartUploadHarness {
    /// A client on the harness's dependencies, built as `client` is, which the test can release; its coordinator drains
    /// once it is released, unless `client` leased it too.
    func releasableClient() throws -> AmplifyS3Client {
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = baseDirectory
        let s3 = s3
        dependencies.serviceClientOverride = { _ in s3 }
        return try AmplifyS3Client.test(options: .uploads(threshold: 100), dependencies: dependencies)
    }
}

/// A sender for a command the test sends as the app's handle would.
private final class ResumeSender: Sendable {}
