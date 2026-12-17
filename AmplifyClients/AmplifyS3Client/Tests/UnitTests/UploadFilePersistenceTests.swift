//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// What `uploadFile` saves in its bucket's transfer store (D15): its record once its key is known, when it pauses, when
/// it resumes and when it ends, each at the next revision; the delete once its operation has the result, or the
/// terminal record kept when it doesn't, also when only a progress stream outlived it; and an upload that runs on in
/// memory when the store fails.
final class UploadFilePersistenceTests: XCTestCase {

    /// An upload's record is written when its key is known, when it pauses and resumes and when it ends, at revisions 1
    /// to 4, and deleted once its operation has the result.
    ///
    /// - Given: a store that records its writes, and a local file of 1,000 bytes with a known modification date
    /// - When:
    ///    - an upload of it to `public/video.mp4`, as `video/mp4` with the metadata `camera: X100`, starts at 5 s,
    ///      sends 500 bytes, is paused and resumed, and its second task completes with an `ETag` and a version ID
    /// - Then:
    ///    - the store was written, in order: the new record, waiting, at revision 1; the paused one at 2; the resumed
    ///      one, waiting, at 3; the completed one, with the object's `ETag` and version ID, at 4; and then the delete.
    ///      Every record is an `uploadFile` of the key from the local file, with its size, modification date and inode
    ///      number, the content type and the metadata, no part size, created at 5 s and not delivered; the store then
    ///      holds nothing
    ///
    func testTheRecordIsWrittenAsTheUploadGoesThenDeleted() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("video.mp4", holding: objectBytes(1_000))
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: local.path)
        let inspected = try UploadSource.inspect(local)
        let coordinator = client.coordinator()
        harness.clock.advance(to: seconds(5))
        let operation = client.uploadFile(
            path: .fromString("public/video.mp4"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100"], contentType: "video/mp4")
        )
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        _ = try await operation.value
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 waiting", "upsert 4 completed", "delete"])
        let records = await store.upserts
        for record in records {
            XCTAssertEqual(record.id.stringValue, operation.transferID)
            XCTAssertEqual(record.kind, .uploadFile)
            XCTAssertEqual(record.key, "public/video.mp4")
            XCTAssertEqual(record.source, local)
            XCTAssertEqual(record.size, 1_000)
            XCTAssertEqual(record.sourceModificationDate, modified)
            XCTAssertEqual(record.sourceInode, inspected.inode)
            XCTAssertEqual(record.contentType, "video/mp4")
            XCTAssertEqual(record.metadata, ["camera": "X100"])
            XCTAssertFalse(record.useAccelerateEndpoint)
            XCTAssertNil(record.partSize)
            XCTAssertNil(record.resumeData)
            XCTAssertFalse(record.delivered)
            XCTAssertEqual(record.createdAt, Date(timeIntervalSinceReferenceDate: 5))
            XCTAssertNil(record.lastError)
        }
        XCTAssertEqual(records.map(\.eTag), [nil, nil, nil, "\"etag-1\""])
        XCTAssertEqual(records.map(\.versionID), [nil, nil, nil, "version-1"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// A paused upload's record holds, in an SQLite store, everything a relaunch needs to resume it.
    ///
    /// - Given: a client whose store is an SQLite store in a temporary directory, and a local file of 100 bytes
    /// - When:
    ///    - an accelerated upload of it to `public/photo.jpg`, with the metadata `city: Zürich`, starts and is paused
    /// - Then:
    ///    - the store holds one record: a paused `uploadFile` at revision 2, with the key, the local file, its size,
    ///      modification date and inode number, the default content type, the metadata with its non-ASCII value and
    ///      acceleration, not delivered
    ///
    func testAPausedUploadsRecordKeepsWhatARelaunchNeeds() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let made = Locked<SQLiteTransferStore?>(nil)
        let harness = CoordinatorHarness { scope, _ in
            let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
            made.update { $0 = store }
            return store
        }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        let inspected = try UploadSource.inspect(local)
        let coordinator = client.coordinator()
        let operation = client.uploadFile(
            path: .fromString("public/photo.jpg"),
            local: local,
            options: S3UploadFileOptions(metadata: ["city": "Zürich"], useAccelerateEndpoint: true)
        )
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()

        let store = try XCTUnwrap(made.value)
        let mode = try await store.open()
        XCTAssertEqual(mode, .persistent)
        let saved = try await store.load()
        XCTAssertEqual(saved.count, 1)
        let record = try XCTUnwrap(saved.first?.record)
        XCTAssertEqual(record.id.stringValue, operation.transferID)
        XCTAssertEqual(record.kind, .uploadFile)
        XCTAssertEqual(record.state, .paused)
        XCTAssertEqual(record.revision, 2)
        XCTAssertEqual(record.key, "public/photo.jpg")
        XCTAssertEqual(record.source?.path, local.path)
        XCTAssertEqual(record.size, 100)
        XCTAssertEqual(record.sourceModificationDate, inspected.modificationDate)
        XCTAssertEqual(record.sourceInode, inspected.inode)
        XCTAssertEqual(record.contentType, "application/octet-stream")
        XCTAssertEqual(record.metadata, ["city": "Zürich"])
        XCTAssertTrue(record.useAccelerateEndpoint)
        XCTAssertNil(record.partSize)
        XCTAssertFalse(record.delivered)
        XCTAssertNil(record.lastError)
    }

    /// The first record waits for the key: an upload paused while its identity path resolves is saved, as paused, once
    /// the key is known.
    ///
    /// - Given: a client whose identity ID provider notes that it was asked, then waits for a gate, and a store that
    ///   records its writes
    /// - When:
    ///    - it uploads a file to `private/<identity ID>/photo.jpg`, is paused once the provider is asked, and then the
    ///      provider answers "identity-1"
    /// - Then:
    ///    - nothing is written until the provider answers; then one record, paused, at revision 1, with the key
    ///      `private/identity-1/photo.jpg`; no task was made
    ///
    func testTheFirstRecordWaitsForTheKey() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let gate = Gate()
        let asked = Locked(false)
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                asked.update { $0 = true }
                await gate.wait()
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromIdentityID { "private/\($0)/photo.jpg" }, local: local)
        let resolving = await waitUntil { asked.value }
        XCTAssertTrue(resolving)
        operation.pause()
        await coordinator.barrier()
        let before = await store.writes
        XCTAssertEqual(before, [])
        XCTAssertEqual(operation.state, .paused)

        await gate.open()
        await coordinator.quiesce()

        let log = await store.log
        let upserts = await store.upserts
        XCTAssertEqual(log, ["upsert 1 paused"])
        XCTAssertEqual(upserts.first?.key, "private/identity-1/photo.jpg")
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// An upload whose operation is gone runs on, since it is persisted, and its terminal record stays in the store,
    /// undelivered, for `listTransfers`: with the object when it completed, with its error when it failed.
    ///
    /// - Given: two uploads, whose operations are released once they run, and a store that records its writes
    /// - When:
    ///    - the first's task completes with 200 and an `ETag`, and the second's with 403 `AccessDenied`
    /// - Then:
    ///    - neither task was cancelled; the store holds both records, not delivered and never deleted: the first
    ///      completed, with the `ETag`, the second failed, with `.accessDenied` and S3's status and code; the
    ///      coordinator holds neither transfer
    ///
    func testATerminalRecordNoHandleGotIsKept() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        var completing: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        var failing: S3Operation<S3UploadResult>? = client.uploadFile(path: .fromString("public/denied.jpg"), local: local)
        let ids = try [XCTUnwrap(completing).transferID, XCTUnwrap(failing).transferID]
        let tags = try [XCTUnwrap(completing).tag(), XCTUnwrap(failing).tag()]
        await coordinator.quiesce()

        completing = nil
        failing = nil
        await coordinator.quiesce()
        harness.transport.emit(.completed(tags[0], uploaded(headers: ["ETag": "\"etag-1\""])))
        harness.transport.emit(.completed(tags[1], uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.cancelledTags, [])
        let loaded = try await store.load()
        let saved = Dictionary(uniqueKeysWithValues: loaded.map { ($0.record.id.stringValue, $0.record) })
        let completed = try XCTUnwrap(saved[ids[0]])
        XCTAssertEqual(completed.state, .completed)
        XCTAssertFalse(completed.delivered)
        XCTAssertEqual(completed.eTag, "\"etag-1\"")
        let failed = try XCTUnwrap(saved[ids[1]])
        XCTAssertEqual(failed.state, .failed)
        XCTAssertFalse(failed.delivered)
        let error = try XCTUnwrap(failed.lastError?.error)
        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
        let log = await store.log
        XCTAssertFalse(log.contains("delete"), "\(log)")
        let count = await coordinator.transferCount
        XCTAssertEqual(count, 0)
    }

    /// A result that only a progress stream gets, once the stream has outlived its operation, doesn't count as
    /// delivered: the stream holds the transfer's handle but can't read the result, so the record is kept for
    /// `listTransfers`.
    ///
    /// - Given: an upload of a file of 10 bytes whose progress stream a task consumes, and whose operation is then
    ///   released, and a store that records its writes
    /// - When:
    ///    - its task completes with 403 `AccessDenied`
    /// - Then:
    ///    - the stream gets the failed final snapshot and ends; the store saved the failed record and never deleted it,
    ///      and it holds that record, not delivered, with `.accessDenied` and S3's status and code
    ///
    func testAnUploadsResultOnlyAProgressStreamGetsIsKept() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        weak var released: S3Operation<S3UploadResult>?
        // Built in a closure, so only the stream, its consumer and the tag outlive the operation.
        let (recorder, consumer, tag) = { () -> (ProgressRecorder, Task<Void, Never>, TaskTag) in
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            released = operation
            let (recorder, consumer) = startRecording(operation.progress)
            return (recorder, consumer, operation.tag())
        }()
        await coordinator.quiesce()
        XCTAssertNil(released)

        harness.transport.emit(.completed(tag, uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        await consumer.value
        await coordinator.quiesce()

        XCTAssertEqual(recorder.snapshots.last, S3TransferProgress(transferredBytes: 0, totalBytes: 10, state: .failed))
        XCTAssertTrue(recorder.isFinished)
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 failed"])
        let kept = try await store.load()
        XCTAssertEqual(kept.count, 1)
        let record = try XCTUnwrap(kept.first?.record)
        XCTAssertEqual(record.state, .failed)
        XCTAssertFalse(record.delivered)
        let error = try XCTUnwrap(record.lastError?.error)
        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
    }

    /// An upload's result stays in the store, undelivered, while the only thing that holds its handle is a progress
    /// stream a loop left with `break`, as before iOS and tvOS 15.4 and macOS 12.3 such a stream stays attached: the
    /// stream can't take the result, so its record is kept for `listTransfers`.
    ///
    /// - Given: an upload of a file of 10 bytes, built in a closure that returns its progress stream and its tag, whose
    ///   task is held while it is made, and a store that records its writes; a loop reads the stream's first snapshot,
    ///   then, once the task runs and reports 5 bytes sent, the next one, and is left as `break` leaves it; the stream
    ///   is kept, and the operation is gone
    /// - When:
    ///    - its task completes with 403 `AccessDenied`
    /// - Then:
    ///    - the loop read a waiting snapshot, then 5 of 10 bytes in progress; the store saved the failed record and
    ///      never deleted it, and it holds that record, not delivered, with `.accessDenied` and S3's status and code;
    ///      the kept stream, read again, gives the failed final snapshot and ends
    ///
    func testAnUploadsResultIsKeptWhileOnlyAStreamBrokenOutOfHoldsItsHandle() async throws {
        let store = RecordingTransferStore()
        let gate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(taskGate: gate)) { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let coordinator = client.coordinator()
        weak var released: S3Operation<S3UploadResult>?
        // Built in a closure, so only the stream and the tag outlive the operation.
        let (stream, tag) = { () -> (AsyncStream<S3TransferProgress>, TaskTag) in
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            released = operation
            return (operation.progress, operation.tag())
        }()
        let held = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(held)
        XCTAssertNil(released)
        let (first, next) = try await bounded { () -> (S3TransferProgress?, S3TransferProgress?) in
            var snapshots = stream.makeAsyncIterator()
            let first = await snapshots.next()
            await gate.open()
            await coordinator.quiesce()
            harness.transport.emit(.progress(tag, bytes: 5, total: 10))
            await coordinator.quiesce()
            // The loop is left here, as with `break`: its iterator goes, and the stream stays.
            return (first, await snapshots.next())
        }
        XCTAssertEqual(first?.state, .waiting)
        XCTAssertEqual(next, S3TransferProgress(transferredBytes: 5, totalBytes: 10, state: .inProgress))

        harness.transport.emit(.completed(tag, uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 failed"])
        let kept = try await store.load()
        XCTAssertEqual(kept.count, 1)
        let record = try XCTUnwrap(kept.first?.record)
        XCTAssertEqual(record.state, .failed)
        XCTAssertFalse(record.delivered)
        let error = try XCTUnwrap(record.lastError?.error)
        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
        let rest = try await bounded {
            var snapshots = stream.makeAsyncIterator()
            var rest: [S3TransferProgress] = []
            while let snapshot = await snapshots.next() {
                rest.append(snapshot)
            }
            return rest
        }
        XCTAssertEqual(rest, [S3TransferProgress(transferredBytes: 5, totalBytes: 10, state: .failed)])
    }

    /// A store that can't save the upload leaves it running in memory: the writer deletes its record and skips its
    /// later writes, and the upload completes.
    ///
    /// - Given: a store that fails every write at revision 2
    /// - When:
    ///    - an upload is paused, so its second write fails, then resumed, and its task completes
    /// - Then:
    ///    - the value is the object; the store was given the first record, the paused one, which failed, and the
    ///      writer's delete, and nothing after; it holds nothing
    ///
    func testAStoreFailureLeavesTheUploadRunningInMemory() async throws {
        let store = RecordingTransferStore(failing: { $0.revision == 2 })
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("video.mp4", holding: objectBytes(1_000))
        let coordinator = client.coordinator()
        let operation = client.uploadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value
        await coordinator.quiesce()

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "delete"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }
}
