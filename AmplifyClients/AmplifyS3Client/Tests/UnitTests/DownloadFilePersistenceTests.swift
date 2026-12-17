//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// What `downloadFile` saves in its bucket's transfer store (D15): its record once its key is known, when it pauses,
/// with the resume data and the pinned `ETag`, when it resumes and when it ends, each at the next revision; the delete
/// once its operation has the result, or the terminal record kept when it doesn't, also when only a progress stream
/// outlived it; and a download that runs on in memory when the store fails.
final class DownloadFilePersistenceTests: XCTestCase {

    /// A download's record is written when its key is known, when it pauses and resumes and when it ends, at revisions 1
    /// to 5, and deleted once its handle has the result.
    ///
    /// - Given: a store that records its writes, and a transport whose tasks keep resume data and whose responses have
    ///   `ETag: "etag-1"`
    /// - When:
    ///    - a download of `public/video.mp4` to a local file starts at 5 s, receives 500 bytes of 1,000, is paused and
    ///      resumed, and its task from the resume data completes with 206 and the whole object staged
    /// - Then:
    ///    - the store was written, in order: the new record, waiting, at revision 1; the paused one, at the pause, at 2;
    ///      the paused one again, with the resume data and the pinned `ETag`, at 3; the resumed one, waiting, without
    ///      the resume data, at 4; the completed one, with the object's size, content type, metadata, version ID and
    ///      date, at 5; and then the delete. Every record is a `downloadFile` of the key to the local file, created at
    ///      5 s and not delivered; the store then holds nothing
    ///
    func testTheRecordIsWrittenAsTheDownloadGoesThenDeleted() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { _, _ in store }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = client.coordinator()
        harness.clock.advance(to: seconds(5))
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        let headers = [
            "Content-Length": "500",
            "Content-Range": "bytes 500-999/1000",
            "Content-Type": "video/mp4",
            "ETag": "\"etag-1\"",
            "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT",
            "x-amz-version-id": "version-1",
            "x-amz-meta-camera": "X100"
        ]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        _ = try await operation.value
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 paused", "upsert 4 waiting", "upsert 5 completed", "delete"])
        let records = await store.upserts
        for record in records {
            XCTAssertEqual(record.id.stringValue, operation.transferID)
            XCTAssertEqual(record.kind, .downloadFile)
            XCTAssertEqual(record.key, "public/video.mp4")
            XCTAssertEqual(record.destination, local)
            XCTAssertNil(record.bytesRange)
            XCTAssertFalse(record.useAccelerateEndpoint)
            XCTAssertFalse(record.delivered)
            XCTAssertEqual(record.createdAt, Date(timeIntervalSinceReferenceDate: 5))
            XCTAssertNil(record.lastError)
        }
        XCTAssertEqual(records.map(\.resumeData), [nil, nil, resumeData("attempt 1"), nil, nil])
        XCTAssertEqual(records.map(\.eTag), [nil, nil, "\"etag-1\"", "\"etag-1\"", "\"etag-1\""])
        let completed = try XCTUnwrap(records.last)
        XCTAssertEqual(completed.size, 1_000)
        XCTAssertEqual(completed.contentType, "video/mp4")
        XCTAssertEqual(completed.metadata, ["camera": "X100"])
        XCTAssertEqual(completed.versionID, "version-1")
        XCTAssertEqual(completed.lastModified, ISO8601DateFormatter().date(from: "2026-10-21T07:28:00Z"))
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// A paused download's record holds, in an SQLite store, the resume data, the pinned `ETag`, and everything else a
    /// relaunch needs to resume it.
    ///
    /// - Given: a client whose store is an SQLite store in a temporary directory, and a transport whose tasks keep
    ///   resume data and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - an accelerated download of `public/video.mp4` from byte 1,000 to its end, to a local file, receives 400
    ///      bytes, and is paused
    /// - Then:
    ///    - the store holds its file, and one record: a paused `downloadFile` at revision 3, after the one saved at the
    ///      pause, with the key, the local file, the range, acceleration, the resume data and the pinned `ETag`, not
    ///      delivered
    ///
    func testAPausedDownloadsRecordKeepsItsResumeDataAndPinnedETag() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let made = Locked<SQLiteTransferStore?>(nil)
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { scope, _ in
            let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
            made.update { $0 = store }
            return store
        }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = client.coordinator()
        let operation = client.downloadFile(
            path: .fromString("public/video.mp4"),
            local: local,
            options: S3DownloadFileOptions(useAccelerateEndpoint: true, bytesRange: .from(1_000))
        )
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 1_000))

        operation.pause()
        await coordinator.quiesce()

        let store = try XCTUnwrap(made.value)
        let mode = try await store.open()
        XCTAssertEqual(mode, .persistent)
        let saved = try await store.load()
        XCTAssertEqual(saved.count, 1)
        let record = try XCTUnwrap(saved.first?.record)
        XCTAssertEqual(record.id.stringValue, operation.transferID)
        XCTAssertEqual(record.kind, .downloadFile)
        XCTAssertEqual(record.state, .paused)
        XCTAssertEqual(record.revision, 3)
        XCTAssertEqual(record.key, "public/video.mp4")
        XCTAssertEqual(record.destination?.path, local.path)
        XCTAssertEqual(record.bytesRange, .from(1_000))
        XCTAssertTrue(record.useAccelerateEndpoint)
        XCTAssertEqual(record.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(record.eTag, "\"etag-1\"")
        XCTAssertFalse(record.delivered)
        XCTAssertNil(record.lastError)
    }

    /// The first record waits for the key: a download paused while its identity path resolves is saved, as paused, once
    /// the key is known.
    ///
    /// - Given: a client whose identity ID provider waits for a gate, and a store that records its writes
    /// - When:
    ///    - it downloads `private/<identity ID>/photo.jpg` to a local file, is paused before the provider answers, and
    ///      then the provider answers "identity-1"
    /// - Then:
    ///    - nothing is written until the provider answers; then one record, paused, at revision 1, with the key
    ///      `private/identity-1/photo.jpg`; no task was made
    ///
    func testTheFirstRecordWaitsForTheKey() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let gate = Gate()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                await gate.wait()
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )
        let coordinator = client.coordinator()
        let operation = client.downloadFile(
            path: .fromIdentityID { "private/\($0)/photo.jpg" },
            local: try LocalFiles(for: self).url("photo.jpg")
        )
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

    /// A pause and a resume that come before the paused task's resume data are each saved as they come, and the record
    /// is saved again once that data starts the next attempt: waiting, with the pinned `ETag`.
    ///
    /// - Given: a store that records its writes, and a transport whose pauses wait for a gate, whose tasks keep resume
    ///   data and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - a running download to a local file is paused and resumed before the gate opens, and then the gate opens
    /// - Then:
    ///    - the store got the first record, the pause's paused one, the resume's waiting one, then a waiting one at
    ///      revision 4, with the pinned `ETag` and no resume data; the second task was made from the first's resume data
    ///
    func testAResumeBeforeTheResumeDataIsSavedOnceItComes() async throws {
        let gate = Gate()
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(
            pauseGate: gate,
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: try LocalFiles(for: self).url("video.mp4"))
        await coordinator.quiesce()

        operation.pause()
        operation.resume()
        await coordinator.barrier()
        await gate.open()
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 waiting", "upsert 4 waiting"])
        let upserts = await store.upserts
        let resumed = try XCTUnwrap(upserts.last)
        XCTAssertEqual(resumed.eTag, "\"etag-1\"")
        XCTAssertNil(resumed.resumeData)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
    }

    /// A running download is saved paused as it is paused, before its task's resume data comes, so a relaunch in between
    /// wouldn't go on with a download the user paused; the record is saved again with the data once it comes.
    ///
    /// - Given: a store that records its writes, and a transport whose pauses wait for a gate, whose tasks keep resume
    ///   data and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - a running download to a local file is paused, and then the gate opens
    /// - Then:
    ///    - before the gate opens, the store holds the paused record, at revision 2, with no resume data and no `ETag`;
    ///      once it opens, the paused record at revision 3 has the resume data and the pinned `ETag`
    ///
    func testAPausedDownloadIsSavedPausedBeforeItsResumeDataComes() async throws {
        let gate = Gate()
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(
            pauseGate: gate,
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: try LocalFiles(for: self).url("video.mp4"))
        await coordinator.quiesce()

        operation.pause()
        let saved = await waitFor { await store.log == ["upsert 1 waiting", "upsert 2 paused"] }
        XCTAssertTrue(saved)
        let paused = try await store.load()
        XCTAssertEqual(paused.map(\.record.state), [.paused])
        XCTAssertEqual(paused.map(\.record.revision), [2])
        XCTAssertNil(paused.first?.record.resumeData)
        XCTAssertNil(paused.first?.record.eTag)
        await gate.open()
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 paused"])
        let upserts = await store.upserts
        let withData = try XCTUnwrap(upserts.last)
        XCTAssertEqual(withData.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(withData.eTag, "\"etag-1\"")
    }

    /// A download that starts over because the object changed saves its record without the pin, so a relaunch wouldn't
    /// check the new version against the old one; it then completes with the new version, and its record is deleted.
    ///
    /// - Given: a store that records its writes, and a transport whose pauses keep no resume data and whose responses
    ///   have `ETag: "etag-1"`
    /// - When:
    ///    - a download to a local file receives 500 bytes, is paused and resumed, and its GET with `If-Match: "etag-1"`
    ///      gets S3's 412 `PreconditionFailed`; then the next GET completes with the object, `ETag: "etag-2"`
    /// - Then:
    ///    - the store got the first record, the paused one at the pause and again with the pin, the resumed one, and
    ///      then a waiting one with no `ETag`, at revision 5; the third attempt's GET has no `If-Match`; the download
    ///      completes at the local URL with the new version, and the store saves the completed record, then deletes it
    ///
    func testAChangedObjectsRestartIsSavedWithoutThePin() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { _ in "\"etag-1\"" })) { _, _ in store }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")

        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()

        var log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 paused", "upsert 4 waiting", "upsert 5 waiting"])
        let upserts = await store.upserts
        let restart = try XCTUnwrap(upserts.last)
        XCTAssertEqual(restart.revision, 5)
        XCTAssertNil(restart.eTag)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2), operation.tag(3)])
        XCTAssertNil(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"))

        let headers = ["Content-Length": "10", "ETag": "\"etag-2\""]
        harness.transport.emit(.completed(operation.tag(3), downloaded(headers: headers, file: try files.stage(objectBytes(10)))))
        let result = try await operation.value
        await coordinator.quiesce()

        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(10))
        log = await store.log
        XCTAssertEqual(Array(log.suffix(2)), ["upsert 6 completed", "delete"])
    }

    /// A download whose task fails with resume data, as a lost connection's does, saves its record with the version
    /// the failure pinned; paused while its retry waits, it saves a paused record with the failure's resume data and
    /// that `ETag`, so a relaunch resumes from those bytes, of that version.
    ///
    /// - Given: a store that records its writes, on a manual clock
    /// - When:
    ///    - a download to a local file receives 900 bytes of 1,000, and its task fails as a lost connection does, with
    ///      resume data and its response's `ETag: "etag-1"`; while the retry waits, the download is paused
    /// - Then:
    ///    - the store got the first record; the waiting one at the failure, with `ETag: "etag-1"` and no resume data;
    ///      then the paused one, with the failure's resume data and that `ETag`; no task was made after the first
    ///
    func testAPauseWhileAFailureWaitsToRetrySavesTheFailuresResumeData() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: try LocalFiles(for: self).url("video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 900, total: 1_000))
        harness.transport.emit(.completed(operation.tag(), interrupted(.networkConnectionLost, resumeData: resumeData("failure 1"), eTag: "\"etag-1\"")))
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 waiting", "upsert 3 paused"])
        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.eTag), [nil, "\"etag-1\"", "\"etag-1\""])
        XCTAssertEqual(upserts.map(\.resumeData), [nil, nil, resumeData("failure 1")])
        let paused = try XCTUnwrap(upserts.last)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.resumeData, resumeData("failure 1"))
        XCTAssertEqual(paused.eTag, "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
    }

    /// A cancel of a paused download discards the resume data its pause kept, so URLSession deletes those bytes, and
    /// saves its cancelled record without it.
    ///
    /// - Given: a store that records its writes, and a transport whose tasks keep resume data and whose responses have
    ///   `ETag: "etag-1"`
    /// - When:
    ///    - a download to a local file receives 500 bytes, is paused, then cancelled
    /// - Then:
    ///    - the last task made is one of attempt 0 from the pause's resume data, cancelled and never resumed; the store
    ///      got the paused records, then the cancelled one, without resume data, and the delete; `value` throws
    ///      `.cancelled`
    ///
    func testACancelledPausedDownloadDiscardsItsResumeData() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: try LocalFiles(for: self).url("video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))
        operation.pause()
        await coordinator.quiesce()

        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Expected the download to be cancelled")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
        await coordinator.quiesce()

        let discard = operation.tag(0)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(), discard])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertTrue(harness.transport.cancelledTags.contains(discard))
        XCTAssertFalse(harness.transport.resumedTags.contains(discard))
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 paused", "upsert 4 cancelled", "delete"])
        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.resumeData), [nil, nil, resumeData("attempt 1"), nil])
    }

    /// A result that only a progress stream gets, once the stream has outlived its operation, doesn't count as
    /// delivered: the stream holds the transfer's handle but can't read the result, so the record is kept for
    /// `listTransfers`.
    ///
    /// - Given: a download to a local file whose progress stream a task consumes, and whose operation is then released,
    ///   and a store that records its writes
    /// - When:
    ///    - its task completes with the object
    /// - Then:
    ///    - the stream gets the completed final snapshot and ends, and the file is at its local URL; the store saved the
    ///      completed record and never deleted it, and it holds that record, not delivered
    ///
    func testAResultOnlyAProgressStreamGetsIsKept() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let coordinator = client.coordinator()
        weak var released: S3Operation<S3DownloadResult>?
        // Built in a closure, so only the stream, its consumer and the tag outlive the operation.
        let (recorder, consumer, tag) = { () -> (ProgressRecorder, Task<Void, Never>, TaskTag) in
            let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
            released = operation
            let (recorder, consumer) = startRecording(operation.progress)
            return (recorder, consumer, operation.tag())
        }()
        await coordinator.quiesce()
        XCTAssertNil(released)

        harness.transport.emit(.completed(tag, downloaded(headers: ["Content-Length": "10"], file: try files.stage(objectBytes(10)))))
        await consumer.value
        await coordinator.quiesce()

        XCTAssertEqual(recorder.snapshots.last, S3TransferProgress(transferredBytes: 10, totalBytes: 10, state: .completed))
        XCTAssertTrue(recorder.isFinished)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(10))
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 completed"])
        let kept = try await store.load()
        XCTAssertEqual(kept.count, 1)
        let record = try XCTUnwrap(kept.first?.record)
        XCTAssertEqual(record.state, .completed)
        XCTAssertFalse(record.delivered)
    }

    /// A download whose operation is gone runs on, since it is persisted, and its terminal record stays in the store,
    /// undelivered, for `listTransfers`: with the object when it completed, with its error when it failed.
    ///
    /// - Given: two downloads to local files, whose operations are released once they run, and a store that records its
    ///   writes
    /// - When:
    ///    - the first's task completes with the object, and the second's with 404 `NoSuchKey`
    /// - Then:
    ///    - neither task was cancelled, and the first's file is at its local URL; the store holds both records, not
    ///      delivered and never deleted: the first completed, with the object's `ETag` and size, the second failed, with
    ///      `.notFound` and S3's status and code; the coordinator holds neither transfer, and no staged file is left
    ///
    func testATerminalRecordNoHandleGotIsKept() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let coordinator = client.coordinator()
        var completing: S3Operation<S3DownloadResult>? = client.downloadFile(path: .fromString("public/photo.jpg"), local: locals.url("photo.jpg"))
        var failing: S3Operation<S3DownloadResult>? = client.downloadFile(path: .fromString("public/missing.jpg"), local: locals.url("missing.jpg"))
        let ids = try [XCTUnwrap(completing).transferID, XCTUnwrap(failing).transferID]
        let tags = try [XCTUnwrap(completing).tag(), XCTUnwrap(failing).tag()]
        await coordinator.quiesce()

        completing = nil
        failing = nil
        await coordinator.quiesce()
        harness.transport.emit(.completed(tags[0], downloaded(headers: ["Content-Length": "10", "ETag": "\"etag-1\""], file: try files.stage(objectBytes(10)))))
        let xml = S3Responses.errorXML(code: "NoSuchKey", message: "The specified key does not exist.")
        harness.transport.emit(.completed(tags[1], .success(TaskResponse(statusCode: 404, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.cancelledTags, [])
        XCTAssertEqual(try Data(contentsOf: locals.url("photo.jpg")), objectBytes(10))
        let loaded = try await store.load()
        let saved = Dictionary(uniqueKeysWithValues: loaded.map { ($0.record.id.stringValue, $0.record) })
        let completed = try XCTUnwrap(saved[ids[0]])
        XCTAssertEqual(completed.state, .completed)
        XCTAssertFalse(completed.delivered)
        XCTAssertEqual(completed.eTag, "\"etag-1\"")
        XCTAssertEqual(completed.size, 10)
        let failed = try XCTUnwrap(saved[ids[1]])
        XCTAssertEqual(failed.state, .failed)
        XCTAssertFalse(failed.delivered)
        let error = try XCTUnwrap(failed.lastError?.error)
        XCTAssertEqual(error.caseName, "notFound")
        XCTAssertEqual(error.statusCode, 404)
        XCTAssertEqual(error.s3ErrorCode, "NoSuchKey")
        let log = await store.log
        XCTAssertFalse(log.contains("delete"), "\(log)")
        let count = await coordinator.transferCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(files.remaining, [])
    }

    /// A store that can't save the download leaves it running in memory: the writer deletes its record and skips its
    /// later writes, and the download completes.
    ///
    /// - Given: a store that fails every write at revision 2, and a transport whose tasks keep resume data and whose
    ///   responses have `ETag: "etag-1"`
    /// - When:
    ///    - a download to a local file is paused, so its second write fails, then resumed, and its task completes
    /// - Then:
    ///    - the value is the download, and the local file has its bytes; the store was given the first record, the
    ///      paused one, which failed, and the writer's delete, and nothing after; it holds nothing
    ///
    func testAStoreFailureLeavesTheDownloadRunningInMemory() async throws {
        let store = RecordingTransferStore(failing: { $0.revision == 2 })
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        )) { _, _ in store }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await coordinator.quiesce()
        let headers = ["Content-Range": "bytes 500-999/1000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        let result = try await operation.value
        await coordinator.quiesce()

        XCTAssertEqual(result.localURL, local)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(1_000))
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "delete"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }
}
