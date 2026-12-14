//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// Reattach (§5.9) on a fake transport and a manual clock: the records an earlier launch saved meet the tasks its
/// background session kept, in every combination, and `listTransfers` hands them out (D17). The earlier launch is a
/// seeded store and the first session's tasks; its tasks' events come before or after the session lists them.
final class ReattachTests: XCTestCase {

    // MARK: - A running record

    /// A running upload adopts the task of its latest attempt that the session still runs, and takes its end, which
    /// comes after the link.
    ///
    /// - Given: an upload of a 100-byte file saved in progress, and a session that still runs its attempt 2's task
    /// - When:
    ///    - the transfers are listed, and then that task completes
    /// - Then:
    ///    - the upload is listed in progress; its task was resumed and no other made; it completes with the object
    ///      from the record and the response, and its record is saved completed, at the next revision, then deleted
    ///
    func testARunningUploadAdoptsTheTaskTheSessionStillRuns() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id, attempt: 2).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        XCTAssertEqual(listed.map(\.localURL), [local])
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag(id, attempt: 2)])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.transport.emit(.completed(
            earlierTag(id, attempt: 2),
            uploaded(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"])
        ))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item, S3Item(
            path: "public/photo.jpg",
            size: 100,
            eTag: "\"etag-1\"",
            contentType: "image/jpeg",
            metadata: ["camera": "X100"],
            versionID: "version-1"
        ))
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 completed", "delete"])
    }

    /// The end of a task that finished while the app was gone, which the session reports as it opens, before it lists
    /// its tasks, waits for the link and completes the upload: it isn't dropped as stale (T5).
    ///
    /// - Given: an upload saved in progress, whose attempt 1's task finished while the app was gone, so the session
    ///   doesn't list it, and a session that holds its listing
    /// - When:
    ///    - the transfers are listed, the task's 200 arrives while the listing is held, and then the listing goes on
    /// - Then:
    ///    - the upload completes with that response's ETag, and no task was made for it
    ///
    func testAnEndReportedBeforeTheLinkCompletesTheUpload() async throws {
        let id = "upload-1"
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"etag-1\""])))
        await listGate.open()
        let listed = try await listing.value

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A task the system cancelled as the user force-quit the app ends in a cancellation the session reports as it
    /// opens. The upload takes it as a transient failure and starts its next attempt after the backoff.
    ///
    /// - Given: an upload saved in progress, whose attempt 1's task the system cancelled at a force-quit, so the
    ///   session doesn't list it, and a session that holds its listing
    /// - When:
    ///    - the transfers are listed, the task's `NSURLErrorCancelled` arrives while the listing is held, the listing
    ///      goes on, the clock passes the backoff, and attempt 2's task completes
    /// - Then:
    ///    - the upload is listed waiting, with no task made before the backoff's end; then attempt 2's task is made, a
    ///      PUT of its file, and the upload completes
    ///
    func testATaskCancelledAtAForceQuitStartsTheNextAttemptAfterTheBackoff() async throws {
        let id = "upload-1"
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        let forceQuit = URLError(.cancelled, userInfo: [
            NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonUserForceQuitApplication
        ])
        harness.transport.emit(.completed(earlierTag(id), .failure(forceQuit)))
        await listGate.open()
        let listed = try await listing.value

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .waiting)
        let clock = harness.coordinators.clock
        let armed = await waitUntil { clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed, "The wake should sleep until the backoff's end: \(clock.deadlines)")
        XCTAssertEqual(harness.transport.madeTags, [])
        clock.advance(to: seconds(0.25))
        let made = await waitUntil { harness.transport.madeTags == [earlierTag(id, attempt: 2)] }
        XCTAssertTrue(made, "Attempt 2's task should be made: \(harness.transport.madeTags)")
        XCTAssertEqual(harness.transport.madeRequests.first?.upload?.file, local)
        harness.transport.emit(.completed(earlierTag(id, attempt: 2), uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// Of an upload's two tasks, the older attempt's is stale and cancelled, and the latest's adopted.
    ///
    /// - Given: an upload saved in progress, and a session that runs its attempts 1 and 2
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - attempt 1's task was cancelled; attempt 2's was resumed, and not cancelled
    ///
    func testAStaleAttemptsTaskIsCancelledAndTheLatestAdopted() async throws {
        let id = "upload-1"
        let tags = [earlierTag(id, attempt: 1), earlierTag(id, attempt: 2)]
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: tags.map(\.taskDescription)))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()

        _ = try await client.listTransfers()

        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true, false])
        XCTAssertEqual(harness.transport.resumedTags, [tags[1]])
    }

    /// An upload with no task left starts its attempt again, past every attempt the session showed, after checking its
    /// file: a progress event alone, of a task it doesn't list, isn't one to adopt.
    ///
    /// - Given: an upload saved in progress, whose session lists no task, but reports attempt 3's progress before it
    ///   lists them
    /// - When:
    ///    - the transfers are listed, and attempt 4's task completes
    /// - Then:
    ///    - the upload made one task, attempt 4's, a PUT of its file, after checking it; it completes
    ///
    func testAnUploadWithNoTaskStartsAgainPastEveryAttemptSeen() async throws {
        let id = "upload-1"
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        harness.transport.emit(.progress(earlierTag(id, attempt: 3), bytes: 40, total: 100))
        await listGate.open()
        let listed = try await listing.value
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, attempt: 4)])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.upload)
        XCTAssertEqual(request.file, local)
        XCTAssertEqual(request.request.httpMethod, "PUT")
        XCTAssertEqual(request.request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        harness.transport.emit(.completed(earlierTag(id, attempt: 4), uploaded(headers: ["ETag": "\"etag-4\""])))
        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-4\"")
    }

    /// The late end of an earlier launch's task that the session neither listed nor reported before the link is stale,
    /// though the restart repeats its attempt, and so its tag: their `taskIdentifier`s differ.
    ///
    /// - Given: an upload saved in progress, whose attempt 1's task finished without reporting its end, and a session
    ///   that holds its listing, which then doesn't name that task
    /// - When:
    ///    - the transfers are listed, the restart's attempt 1 task is made, and then that earlier task's progress and
    ///      its 200 with the ETag "old" are reported, with its identifier
    /// - Then:
    ///    - neither changes the upload: its progress stays, and no task is cancelled; the restart's own 200, with the
    ///      ETag "new", then completes it with that ETag
    ///
    func testAnEarlierLaunchsTaskEndingAfterTheLinkIsNotTakenAsTheRestarts() async throws {
        let id = "upload-1"
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate, earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local)])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)
        harness.transport.finishWithoutReporting(earlierTag(id))
        await listGate.open()
        let listed = try await listing.value
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        let made = await waitUntil { harness.transport.madeTags == [earlierTag(id)] }
        XCTAssertTrue(made, "The restart should repeat attempt 1: \(harness.transport.madeTags)")
        await coordinator.quiesce()
        let before = operation.handle.snapshot
        let earlier = try XCTUnwrap(harness.transport.earlierLaunchTasks.first)

        harness.transport.emit(.progress(earlierTag(id), bytes: 100, total: 100, task: earlier.identifier))
        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"old\""]), task: earlier.identifier))
        await coordinator.quiesce()

        XCTAssertEqual(operation.handle.snapshot, before)
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(harness.transport.cancelledTags, [])
        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"new\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"new\"")
    }

    // MARK: - A paused record

    /// A paused upload stays paused, its stale task cancelled, and resumes from its record when told.
    ///
    /// - Given: an upload saved paused, and a session that still has its attempt 1's task
    /// - When:
    ///    - the transfers are listed, then the upload is resumed, and its new task completes
    /// - Then:
    ///    - it was listed paused with no task made, and the old task was cancelled; the resume saved it waiting at the
    ///      next revision and made attempt 2's task, past the one seen; it completes
    ///
    func testAPausedUploadStaysPausedAndResumes() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local, state: .paused)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true])
        operation.resume()
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, attempt: 2)])
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 waiting"])
        harness.transport.emit(.completed(earlierTag(id, attempt: 2), uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// A paused upload whose earlier launch's pause didn't stop its task before the app went away takes that task's
    /// 200, which the session reports at the relaunch, as within a launch (T7): S3 has the object, so it completes.
    ///
    /// - Given: an upload saved paused, whose attempt 1's task finished while the app was gone, so the session doesn't
    ///   list it, and a session that holds its listing
    /// - When:
    ///    - the transfers are listed, the task's 200 arrives while the listing is held, and the listing goes on
    /// - Then:
    ///    - the upload completes with that response's ETag, with no task made; its record is saved completed, then
    ///      deleted
    ///
    func testAPausedUploadTakesThe200OfATaskItsPauseDidNotStop() async throws {
        let id = "upload-1"
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload(id, of: local, state: .paused)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"etag-1\""])))
        await listGate.open()
        let listed = try await listing.value

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeTags, [])
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 completed", "delete"])
    }

    // MARK: - A finished record

    /// A finished upload no handle got is listed once, its result at once, its old task cancelled, and its record then
    /// goes.
    ///
    /// - Given: an upload saved completed and not delivered, with the object's ETag and version ID, and a session that
    ///   still has its task
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has it completed, at every byte, its `value` the object from the record; its task was
    ///      cancelled, since no live transfer has it; the record is deleted, and the second list is empty
    ///
    func testAFinishedRecordNoHandleGotIsListedOnceThenDeleted() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload(id, of: local).finished(.completed, eTag: "\"etag-1\"", versionID: "version-1")])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .completed)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
        let result = try await operation.value
        XCTAssertEqual(result.item, S3Item(
            path: "public/photo.jpg",
            size: 100,
            eTag: "\"etag-1\"",
            contentType: "image/jpeg",
            metadata: ["camera": "X100"],
            versionID: "version-1"
        ))
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true])
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["delete"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A failed upload no handle got is listed with the error it saved: its case, texts and S3's status and code.
    ///
    /// - Given: an upload saved failed with S3's 503 `SlowDown`, not delivered
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - its operation has failed, and its `value` throws that error; the record is deleted
    ///
    func testAFailedRecordIsListedWithTheErrorItSaved() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let failure = S3Error.service(
            "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
            "Retry the operation later.",
            TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        )
        await harness.seed([try TransferRecord.upload("upload-1", of: local).finished(.failed, error: failure)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .failed)
        let error = try await uploadFailure(of: operation)
        assertS3Error(error, ExpectedS3Error(
            caseName: "service",
            description: "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
            suggestion: "Retry the operation later.",
            statusCode: 503,
            s3ErrorCode: "SlowDown"
        ))
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["delete"])
    }

    /// A cancelled multipart upload no handle got, still to be aborted, is listed once. Startup cleanup's abort of it
    /// fails, so its record stays, marked delivered with its upload ID, for a later launch's cleanup to abort.
    ///
    /// - Given: a multipart upload saved cancelled with its upload ID `mpu-1`, not delivered, whose abort S3 answers with
    ///   a 503
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - its `value` throws `.cancelled`; its record is written again at the next revision, delivered, with the
    ///      upload ID; S3 got the one abort, and the second list is empty
    ///
    func testACancelledMultipartUploadWhoseAbortFailsIsKeptMarkedDelivered() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let record = try TransferRecord.upload("upload-1", of: local, partSize: MultipartFixture.partSize, uploadId: "mpu-1")
            .finished(.cancelled, error: UploadMachine.cancelled)
        await harness.seed([record])
        harness.s3.refusesEveryAbort()
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        await client.coordinator().quiesce()
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.revision), [5])
        XCTAssertEqual(upserts.map(\.delivered), [true])
        XCTAssertEqual(upserts.map(\.uploadId), ["mpu-1"])
        XCTAssertEqual(upserts.map(\.state), [.cancelled])
        XCTAssertEqual(harness.s3.operations, ["AbortMultipartUpload"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A failed or cancelled multipart upload whose result a handle already got only waits for its abort, which startup
    /// cleanup sends: reattach leaves it alone, neither listing it nor writing it, and cancels its task.
    ///
    /// - Given: a multipart upload saved cancelled and delivered, with its upload ID `mpu-1`, whose abort S3 answers with
    ///   a 503, and a session that still has its part 1's task
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - none is listed, the store gets no write, the task was cancelled, and S3 got only the abort of `mpu-1`
    ///
    func testADeliveredRecordThatOnlyAwaitsItsAbortIsLeftToCleanup() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id, part: 1).taskDescription]))
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        var record = try TransferRecord.upload(id, of: local, partSize: MultipartFixture.partSize, uploadId: "mpu-1")
            .finished(.cancelled, error: UploadMachine.cancelled)
        record.delivered = true
        await harness.seed([record])
        harness.s3.refusesEveryAbort()
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), [])
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true])
        XCTAssertEqual(harness.s3.operations, ["AbortMultipartUpload"])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
    }

    // MARK: - A record it can't go on from

    /// A multipart upload whose part size this version would plan otherwise can't be rebuilt, so it fails: it is listed
    /// once, as failed, and startup cleanup sends its abort; while that fails, its record stays, marked delivered with
    /// its upload ID, for a later abort.
    ///
    /// - Given: an upload saved in progress with a 4 MiB part size, where the plan keeps 5 MiB, as upload `mpu-1`, with
    ///   parts 1 and 2 stored, a session that still runs its part 3's task, and S3 failing every abort with a 503
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has it, failed, with its file; its `value` throws `.transfer`, naming the multipart upload
    ///      that is to be aborted, with that reason underneath; part 3's task was cancelled, no task was made, and S3
    ///      got only the abort of `mpu-1`; the store got the record failed at its next revision, 6, past its parts' 4
    ///      and 5, then, after the list, delivered at revision 7, both with the upload ID; the second list is empty
    ///
    func testARecordItCannotRebuildIsListedOnceAsFailed() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id, part: 3).taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * MultipartFixture.partSize + 100)
        let partSize: Int64 = 4 * 1_024 * 1_024
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [1, 2].map { PartRecord(transferID: TransferID(id), number: $0, size: partSize, eTag: "\"etag-\($0)\"") }
        )
        harness.s3.refusesEveryAbort()
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        XCTAssertEqual(listed.map(\.localURL), [local])
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .failed)
        let error = try await uploadFailure(of: operation)
        assertS3Error(error, ExpectedS3Error(
            caseName: "transfer",
            description: "The upload saved in the transfer store could not be resumed, so it was stopped, and its multipart upload is to be aborted.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .multipartAborted)
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, ["AbortMultipartUpload"])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.revision), [6, 7])
        XCTAssertEqual(upserts.map(\.state), [.failed, .failed])
        XCTAssertEqual(upserts.map(\.delivered), [false, true])
        XCTAssertEqual(upserts.map(\.uploadId), ["mpu-1", "mpu-1"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// An upload saved without its file's modification date, and a download saved without its local file, can't be
    /// rebuilt: each is listed once, failed with its kind's texts, and its record then goes.
    ///
    /// - Given: an upload saved in progress without its file's modification date, and a download saved in progress
    ///   without its local file
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has both, failed, the upload with its file and the download with none; their `value`s throw
    ///      `.transfer` with the upload's and the download's texts, with nothing underneath; each record was saved
    ///      failed at revision 4, then deleted; the second list is empty
    ///
    func testAnUploadOrDownloadRecordItCannotRebuildIsListedOnceThenRemoved() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        var upload = try TransferRecord.upload("upload-1", of: local, created: 1)
        upload.sourceModificationDate = nil
        var download = TransferRecord.download("download-1", to: harness.locals.url("video.mp4"), created: 2)
        download.destination = nil
        await harness.seed([upload, download])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "download-1"])
        XCTAssertEqual(listed.map(\.localURL), [local, nil])
        let uploadError = try await uploadFailure(of: try XCTUnwrap(listed.first { $0.transferID == "upload-1" }).uploadOperation())
        assertS3Error(uploadError, ExpectedS3Error(
            caseName: "transfer",
            description: "The upload saved in the transfer store could not be resumed, so it was stopped.",
            suggestion: "Start the upload again."
        ))
        XCTAssertNil(uploadError.underlyingError)
        do {
            _ = try await boundedValue(of: try XCTUnwrap(listed.first { $0.transferID == "download-1" }).downloadOperation())
            XCTFail("The download should have failed")
        } catch let error as S3Error {
            assertS3Error(error, ExpectedS3Error(
                caseName: "transfer",
                description: "The download saved in the transfer store could not be resumed, so it was stopped.",
                suggestion: "Start the download again."
            ))
            XCTAssertNil(error.underlyingError)
        }
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 failed", "upsert 4 failed", "delete", "delete"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// The failure of a record reattach can't rebuild is saved, so a later coordinator of the bucket lists it, though
    /// no list of the first had it.
    ///
    /// - Given: an upload saved in progress without its file's modification date, and a client whose new upload opens
    ///   the bucket's session, which reads the store, and completes, with no list
    /// - When:
    ///    - the client is released, so its coordinator drains, and a new client lists the transfers
    /// - Then:
    ///    - once the first coordinator has drained, the store holds the record failed and undelivered, at revision 4,
    ///      with the error's texts; the new client's list has it once, failed with those texts, and its record then
    ///      goes
    ///
    func testTheFailureOfARecordItCannotRebuildIsSavedForALaterCoordinator() async throws {
        let harness = try ReattachHarness(for: self, transport: .completingEveryTask())
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        var record = try TransferRecord.upload("upload-1", of: local)
        record.sourceModificationDate = nil
        await harness.seed([record])
        let expected = ExpectedS3Error(
            caseName: "transfer",
            description: "The upload saved in the transfer store could not be resumed, so it was stopped.",
            suggestion: "Start the upload again."
        )
        var clientA: AmplifyS3Client? = try harness.makeClient()
        _ = try await boundedValue(of: try XCTUnwrap(clientA).uploadFile(path: .fromString("public/new.jpg"), local: local))
        clientA = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        let saved = await harness.store.records.first { $0.record.id == record.id }?.record
        XCTAssertEqual(saved?.state, .failed)
        XCTAssertEqual(saved?.delivered, false)
        XCTAssertEqual(saved?.revision, 4)
        assertS3Error(try XCTUnwrap(saved?.lastError?.error), expected)

        let clientB = try harness.makeClient()
        let listed = try await clientB.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        assertS3Error(try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation()), expected)
        await clientB.coordinator().quiesce()
        let remaining = await harness.store.records.map(\.record.id)
        XCTAssertEqual(remaining, [])
    }

    // MARK: - Tasks of no transfer

    /// A task of no transfer, and one with no tag of this format, are cancelled: neither is a transfer's to keep.
    ///
    /// - Given: an empty store, and a session with a task tagged for a transfer the store doesn't have, one of another
    ///   format, and one with no description
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - none is listed, and all three tasks were cancelled
    ///
    func testTasksOfNoTransferAreCancelled() async throws {
        let earlier = [earlierTag("ghost").taskDescription, "com.example.other-sdk/task-1", nil]
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: earlier))
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [])
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true, true, true])
    }

    // MARK: - The local file

    /// An upload whose file changed since it started, or went missing, fails with `.localFile` when it next reads it:
    /// before it sends anything again.
    ///
    /// - Given: uploads saved in progress with no task left: one of a file that has grown since, one of a file that is
    ///   gone, one of `uploadData`'s staged copy, which is gone, and one of a file that another file of its size and
    ///   modification date has replaced
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - each fails with `.localFile`, naming a changed file, a missing file, the client's missing copy of the data,
    ///      and a changed file; no task was made
    ///
    func testAnUploadWhoseFileChangedOrIsMissingFailsWithLocalFile() async throws {
        let harness = try ReattachHarness(for: self)
        let changed = try harness.locals.file("changed.jpg", holding: objectBytes(100))
        let missing = try harness.locals.file("missing.jpg", holding: objectBytes(100))
        let staged = try harness.locals.file("staged.data", holding: objectBytes(100))
        let replaced = try harness.locals.file("replaced.jpg", holding: objectBytes(100))
        let replacement = try harness.locals.file("replaced.jpg.new", holding: objectBytes(100))
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        for url in [replaced, replacement] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let records = try [
            TransferRecord.upload("upload-1", of: changed, created: 1),
            TransferRecord.upload("upload-2", of: missing, created: 2),
            TransferRecord.upload("upload-3", of: staged, kind: .uploadData, created: 3),
            TransferRecord.upload("upload-4", of: replaced, created: 4)
        ]
        try objectBytes(120).write(to: changed)
        try FileManager.default.removeItem(at: missing)
        try FileManager.default.removeItem(at: staged)
        XCTAssertEqual(rename(replacement.path, replaced.path), 0, "\(errno)")
        await harness.seed(records)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2", "upload-3", "upload-4"])
        XCTAssertEqual(listed.map(\.localURL), [changed, missing, nil, replaced])
        let expected = [
            ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload changed after the upload started.",
                suggestion: "Start the upload again once nothing is writing to the file."
            ),
            ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            ),
            ExpectedS3Error(
                caseName: "localFile",
                description: "The client's copy of the data to upload is missing.",
                suggestion: "Start the upload again."
            ),
            ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload changed after the upload started.",
                suggestion: "Start the upload again once nothing is writing to the file."
            )
        ]
        for (transfer, expectedError) in zip(listed, expected) {
            let error = try await uploadFailure(of: transfer.uploadOperation())
            assertS3Error(error, expectedError)
        }
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A rebuilt `uploadData` upload still owns the client's staged copy of its data: once it completes, and its
    /// terminal record is written (T3), the copy goes, and so do a multipart upload's part copies.
    ///
    /// - Given: an `uploadData` upload saved in progress with no task left, of a 100-byte staged copy, and a multipart
    ///   `uploadData` upload saved in progress as `mpu-1`, of a three-part staged copy, with parts 1 and 2 stored and
    ///   listed by S3; every task answers 200 with an ETag, and CompleteMultipartUpload is scripted
    /// - When:
    ///    - the transfers are listed, and each `value` is awaited
    /// - Then:
    ///    - each completes with its ETag, the multipart one naming its three parts; each copy was still there when its
    ///      completed record was written, and is gone after it, as are the part copies; each record's last writes are
    ///      its completed upsert, then its delete
    ///
    func testARebuiltUploadDataThatCompletesRemovesItsStagedCopy() async throws {
        let present = Locked<[String: Bool]>([:])
        let store = RecordingTransferStore { record in
            if record.state == .completed, let source = record.source {
                present.update { $0[record.id.stringValue] = FileManager.default.fileExists(atPath: source.path) }
            }
            return false
        }
        let transport = FakeTransport(onResume: { tag in
            [.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-\(tag.part)\""])))]
        })
        let harness = try ReattachHarness(for: self, store: store, transport: transport)
        let partSize = MultipartFixture.partSize
        let single = try harness.locals.file("single.data", holding: objectBytes(100))
        let multipart = try harness.locals.file("multipart.data", size: 2 * partSize + 100)
        await harness.seed(
            [
                try .upload("upload-1", of: single, kind: .uploadData, created: 1),
                try .upload("upload-2", of: multipart, kind: .uploadData, partSize: partSize, uploadId: "mpu-1", created: 2)
            ],
            parts: [1, 2].map { PartRecord(transferID: TransferID("upload-2"), number: $0, size: partSize, eTag: "\"etag-\($0)\"") }
        )
        harness.s3.always("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: false, parts: [1, 2].map { (number: Int) in
                S3ClientTypes.Part(eTag: "\"etag-\(number)\"", partNumber: number, size: Int(partSize))
            })
        }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        var eTags: [String?] = []
        for transfer in listed {
            eTags.append(try await boundedValue(of: transfer.uploadOperation()).item.eTag)
        }

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2"])
        XCTAssertEqual(listed.map(\.localURL), [nil, nil])
        XCTAssertEqual(eTags, ["\"etag-0\"", "\"etag-mpu\""])
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3\""])
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(present.value, ["upload-1": true, "upload-2": true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: single.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: multipart.path))
        XCTAssertEqual(StagingDirectory(scope: .test, baseDirectory: harness.baseDirectory).partCopies(), [])
        let writes = await harness.store.writes
        for id in ["upload-1", "upload-2"] {
            let own = writes.compactMap { write -> String? in
                switch write {
                case .upsert(let record) where record.id.stringValue == id:
                    "upsert \(record.state.storedName)"
                case .delete(let deleted) where deleted.stringValue == id:
                    "delete"
                default:
                    nil
                }
            }
            XCTAssertEqual(own.suffix(2), ["upsert completed", "delete"], id)
        }
    }

    // MARK: - Downloads

    /// A paused download stays paused, and resumes from the resume data its record holds.
    ///
    /// - Given: a download to a local file saved paused, pinned to an ETag, with resume data
    /// - When:
    ///    - the transfers are listed, then it is resumed, and its task completes with the object
    /// - Then:
    ///    - it was listed paused, with its local file; the resume made a task from that resume data; the object is at
    ///      the local file, and the `value` names it
    ///
    func testAPausedDownloadResumesFromItsSavedResumeData() async throws {
        let harness = try ReattachHarness(for: self)
        let files = try StagedFiles(for: self)
        let destination = harness.locals.url("video.mp4")
        let saved = resumeData("earlier")
        await harness.seed([TransferRecord.download("download-1", to: destination, state: .paused, eTag: "\"etag-1\"", resumeData: saved)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.localURL), [destination])
        let operation = try XCTUnwrap(listed.first).downloadOperation()
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeRequests.map(\.resumeData), [saved])
        harness.transport.emit(.completed(
            earlierTag("download-1"),
            downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: try files.stage(objectBytes(10)))
        ))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.localURL, destination)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
    }

    /// A running download with no task left asks for the object again, from its first byte, with `If-Match` on the
    /// version it was pinned to.
    ///
    /// - Given: a download saved in progress, pinned to an ETag, with no task left
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it made one task, a GET of a presigned URL with `If-Match` on that ETag
    ///
    func testARunningDownloadWithNoTaskStartsAgainWithIfMatch() async throws {
        let harness = try ReattachHarness(for: self)
        await harness.seed([TransferRecord.download("download-1", to: harness.locals.url("video.mp4"), eTag: "\"etag-1\"")])
        let client = try harness.makeClient()

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [earlierTag("download-1")])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(request.url?.path, "/public/video.mp4")
    }

    // MARK: - No reattach

    /// A store another holder has locked keeps its records in memory, so the coordinator reattaches to nothing: it
    /// loads nothing, lists no task, cancels none, and lists only this launch's transfers. It reads such a store once.
    ///
    /// - Given: a memory-only store holding an upload's record, and a session with that upload's task and an untagged
    ///   one
    /// - When:
    ///    - a new upload runs, and the transfers are listed twice
    /// - Then:
    ///    - each list has only the new upload; the session listed no task, and neither earlier task was cancelled or
    ///      resumed; reattach is done, so the second list read nothing again
    ///
    func testAMemoryOnlyStoreSkipsReattach() async throws {
        let store = InMemoryTransferStore(mode: .memoryOnly)
        let locals = try LocalFiles(for: self)
        let earlier = try locals.file("earlier.jpg", holding: objectBytes(10))
        try await store.upsert(try .upload("upload-1", of: earlier))
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription, "com.example.other-sdk/task-1"])
        let harness = CoordinatorHarness(transport: transport) { _, _ in store }
        let client = try harness.makeClient()
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: try locals.file("photo.jpg", holding: objectBytes(10)))
        await client.coordinator().quiesce()

        let listed = try await client.listTransfers()
        let again = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [operation.transferID])
        XCTAssertEqual(again.map(\.transferID), [operation.transferID])
        XCTAssertEqual(transport.listingCount, 0)
        XCTAssertEqual(transport.earlierLaunchTasks.map(\.wasCancelled), [false, false])
        XCTAssertEqual(transport.resumedTags, [operation.tag()])
        let reattach = await client.coordinator().reattach
        XCTAssertEqual(reattach, .done)
    }

    /// A store whose records can't be read fails nothing: it is logged, with no key or path, and the coordinator goes
    /// on with this launch's transfers, reading the store again at each list.
    ///
    /// - Given: a store that holds its file but can't read its records, and a session with an earlier task
    /// - When:
    ///    - a new upload runs, which opens the session, and the transfers are listed twice
    /// - Then:
    ///    - each list has only the new upload, and it ran; the session's opening and each list read the store; the
    ///      session listed no task and cancelled none; the failure was logged
    ///
    func testAStoreThatCantBeReadSkipsReattach() async throws {
        let logs = RecordingLogSink.shared
        // The sink is the process's, so only this test's lines count.
        let linesBefore = logs.recorded.count
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription])
        let store = UnreadableTransferStore()
        let harness = CoordinatorHarness(transport: transport) { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()
        let loadsAtOpening = await store.loadCount

        let listed = try await client.listTransfers()
        let loadsAtList = await store.loadCount
        let again = try await client.listTransfers()
        let loadsAtSecondList = await store.loadCount

        XCTAssertEqual(listed.map(\.transferID), [operation.transferID])
        XCTAssertEqual(again.map(\.transferID), [operation.transferID])
        XCTAssertEqual([loadsAtOpening, loadsAtList, loadsAtSecondList], [1, 2, 3])
        XCTAssertEqual(transport.resumedTags, [operation.tag()])
        XCTAssertEqual(transport.listingCount, 0)
        XCTAssertEqual(transport.earlierLaunchTasks.map(\.wasCancelled), [false])
        let logged = logs.recorded.dropFirst(linesBefore).filter { $0.contains("so transfers from earlier launches are not resumed") }
        XCTAssertFalse(logged.isEmpty)
        XCTAssertFalse(logged.contains { $0.contains("/") })
    }

    /// A store that can't be opened when reattach first reads it, as before the device is first unlocked, is read again
    /// at the next list, which then has the transfers an earlier launch saved.
    ///
    /// - Given: a store that can't be opened yet, holding an earlier launch's paused upload and a completed download no
    ///   handle got
    /// - When:
    ///    - the transfers are listed, the store becomes one that can be opened, and they are listed again
    /// - Then:
    ///    - the first list is empty; the second has the upload, paused, and the download, completed with its result
    ///
    func testAStoreThatCouldNotBeOpenedIsReadAtTheNextList() async throws {
        let locked = Locked(true)
        let harness = try ReattachHarness(for: self, store: RecordingTransferStore(locked: locked))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let download = TransferRecord.download("download-1", to: harness.locals.url("video.mp4"), created: 1)
            .finished(.completed, eTag: "\"etag-1\"")
        await harness.seed([try .upload("upload-1", of: local, state: .paused), download])
        let client = try harness.makeClient()

        let first = try await client.listTransfers()
        locked.update { $0 = false }
        let second = try await client.listTransfers()

        XCTAssertEqual(first.map(\.transferID), [])
        XCTAssertEqual(second.map(\.transferID), ["upload-1", "download-1"])
        XCTAssertEqual(try XCTUnwrap(second.first { $0.transferID == "upload-1" }).uploadOperation().state, .paused)
        let finished = try XCTUnwrap(second.first { $0.transferID == "download-1" })
        let result = try await boundedValue(of: try finished.downloadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(result.localURL, harness.locals.url("video.mp4"))
    }

    /// A store read only once a transfer of this launch has opened the session links the session's tasks at the list,
    /// which lists them for it: a loaded upload adopts its earlier task, and this launch's transfers keep theirs, one
    /// whose task the listing saw before the coordinator did included.
    ///
    /// - Given: a store that can't be opened yet, holding an upload saved in progress whose attempt 1's task the
    ///   session still runs, and a new upload that opens the session, without a link, and whose task is made but not
    ///   yet handed to the coordinator
    /// - When:
    ///    - the store becomes one that can be opened, the transfers are listed, the new upload's task is handed over,
    ///      and both tasks complete
    /// - Then:
    ///    - the list has both uploads; the session listed its tasks once, at the list; the earlier upload adopted its
    ///      task, with none made or cancelled for it, and completes with that task's ETag; the new upload's task, made
    ///      once, is never cancelled, and the new upload completes with it
    ///
    func testAStoreReadAfterTheSessionOpenedLinksTheSessionsTasks() async throws {
        let id = "upload-1"
        let locked = Locked(true)
        let madeGate = Gate()
        let transport = FakeTransport(madeGate: madeGate, earlierTasks: [earlierTag(id).taskDescription])
        let harness = try ReattachHarness(for: self, store: RecordingTransferStore(locked: locked), transport: transport)
        await harness.seed([try .upload(id, of: try harness.locals.file("earlier.jpg", holding: objectBytes(100)))])
        let client = try harness.makeClient()
        let later = client.uploadFile(path: .fromString("public/later.jpg"), local: try harness.locals.file("later.jpg", holding: objectBytes(10)))
        let making = await waitUntil { transport.waitingMadeTaskCount == 1 }
        XCTAssertTrue(making)

        locked.update { $0 = false }
        let listed = try await client.listTransfers()
        await madeGate.open()

        // The same creation date, so in the order the coordinator took them in.
        XCTAssertEqual(listed.map(\.transferID), [later.transferID, id])
        XCTAssertEqual(transport.listingCount, 1)
        XCTAssertEqual(transport.earlierLaunchTasks.map(\.wasCancelled), [false])
        transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"etag-1\""])))
        let earlier = try await boundedValue(of: try XCTUnwrap(listed.last).uploadOperation())
        XCTAssertEqual(earlier.item.eTag, "\"etag-1\"")
        let resumed = await waitUntil { transport.resumedTags.contains(later.tag()) }
        XCTAssertTrue(resumed)
        transport.emit(.completed(later.tag(), uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await boundedValue(of: later)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
        XCTAssertEqual(transport.madeTags, [later.tag()])
        XCTAssertFalse(transport.cancelledTags.contains(later.tag()))
    }

    /// A read of the store after one that failed reattaches no transfer this coordinator took in before it, though it
    /// holds its record: that transfer already ran here. That goes for one taken in before the failed read, as for one
    /// taken in after it.
    ///
    /// - Given: two multipart uploads whose CreateMultipartUpload S3 refuses with `AccessDenied`, each of which saves
    ///   its first record but not its failed one, nor the delete after it, as the store can't be opened by then; the
    ///   first runs before a list, which can't read the store, and the second after it, once the store can be opened
    ///   again
    /// - When:
    ///    - the store can be opened again, and the transfers are listed
    /// - Then:
    ///    - each upload failed once, with `.accessDenied`, and the store still holds both first records; neither list
    ///      has an upload, and no CreateMultipartUpload was sent again
    ///
    func testReadingTheStoreAgainLeavesTransfersTakenInMeanwhileAlone() async throws {
        let locked = Locked(false)
        let store = RecordingTransferStore(failing: { record in
            // The failed record finds the store locked, and so does the delete that follows it.
            guard record.state == .failed else {
                return false
            }
            locked.update { $0 = true }
            return true
        }, locked: locked)
        let harness = try ReattachHarness(for: self, store: store)
        harness.s3.always("CreateMultipartUpload") { (_: CreateMultipartUploadInput) -> CreateMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let before = client.uploadFile(path: .fromString("public/before.jpg"), local: try harness.locals.file("before.jpg", holding: objectBytes(200)))
        let beforeError = try await uploadFailure(of: before)
        await coordinator.quiesce()
        let first = try await client.listTransfers()
        locked.update { $0 = false }
        let after = client.uploadFile(path: .fromString("public/after.jpg"), local: try harness.locals.file("after.jpg", holding: objectBytes(200)))
        let afterError = try await uploadFailure(of: after)
        await coordinator.quiesce()

        locked.update { $0 = false }
        let listed = try await client.listTransfers()
        await coordinator.quiesce()

        XCTAssertEqual([beforeError.caseName, afterError.caseName], ["accessDenied", "accessDenied"])
        let held = await store.records
        XCTAssertEqual(Set(held.map(\.record.id.stringValue)), [before.transferID, after.transferID])
        XCTAssertEqual(first.map(\.transferID), [])
        XCTAssertEqual(listed.map(\.transferID), [])
        XCTAssertEqual(harness.s3.operations.count(where: { $0 == "CreateMultipartUpload" }), 2)
    }

    // MARK: - Coordinators and clients

    /// A successor coordinator reads the store only once its predecessor's session is invalid, then reattaches.
    ///
    /// - Given: a coordinator draining with its session's invalidation held, and a store that also holds a paused
    ///   upload's record
    /// - When:
    ///    - another client lists the transfers, building a successor, and then the invalidation goes through
    /// - Then:
    ///    - while it is held the successor waits for its predecessor and the store is read no more, and the list
    ///      hasn't returned; after it, the store is read once more, and the list has the paused upload
    ///
    func testASuccessorReattachesOnlyOnceItsPredecessorIsInvalid() async throws {
        let invalidationGate = Gate()
        let harness = try ReattachHarness(for: self, transport: .completingEveryTask(invalidationGate: invalidationGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        var clientA: AmplifyS3Client? = try harness.makeClient()
        _ = try await boundedValue(of: try XCTUnwrap(clientA).uploadFile(path: .fromString("public/a.jpg"), local: local))
        let predecessor = try XCTUnwrap(clientA).coordinator()
        clientA = nil
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)
        await harness.seed([try .upload("upload-2", of: local, key: "public/b.jpg", state: .paused)])
        let loadsBefore = await harness.store.loadCount

        let clientB = try harness.makeClient()
        let listing = Task { try await clientB.listTransfers() }
        let replaced = await waitUntil { harness.registry.state(of: .test)?.coordinator !== predecessor }
        XCTAssertTrue(replaced)
        let successor = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let signal = await successor.predecessor
        let waiting = await waitUntil { (signal?.waiterCount ?? 0) > 0 }
        XCTAssertTrue(waiting)
        var loads = await harness.store.loadCount
        XCTAssertEqual(loads, loadsBefore)

        await invalidationGate.open()
        let listed = try await listing.value
        loads = await harness.store.loadCount
        XCTAssertEqual(loads, loadsBefore + 1)
        XCTAssertEqual(listed.map(\.transferID), ["upload-2"])
        XCTAssertEqual(try XCTUnwrap(listed.first).uploadOperation().state, .paused)
    }

    /// A closed client's paused upload, its operation released, is listed by a new client of the bucket once the old
    /// coordinator has drained, and completes with the new client's credentials.
    ///
    /// - Given: client A, with the access key `AKIDCLIENTA`, whose upload to an SQLite store was paused, its operation
    ///   released, and A closed and released, so its coordinator drained
    /// - When:
    ///    - client B, with `AKIDCLIENTB`, lists the bucket's transfers, resumes the upload, and its task completes
    /// - Then:
    ///    - the list has the upload, paused; the resume's PUT is signed with `AKIDCLIENTB`, and the upload completes
    ///
    func testAClosedClientsPausedUploadIsListedByANewClientAndCompletes() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let harness = CoordinatorHarness { scope, _ in SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome) }
        var dependencies = harness.dependencies
        dependencies.baseDirectory = base
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        var clientA: AmplifyS3Client? = try AmplifyS3Client.test(
            dependencies: dependencies,
            credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDCLIENTA")
        )
        let coordinatorA = try XCTUnwrap(clientA).coordinator()
        var operation: S3Operation<S3UploadResult>? = try XCTUnwrap(clientA).uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let id = try XCTUnwrap(operation).transferID
        await coordinatorA.quiesce()
        operation?.pause()
        await coordinatorA.quiesce()
        XCTAssertEqual(operation?.state, .paused)
        operation = nil
        await clientA?.close()
        clientA = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)

        let clientB = try AmplifyS3Client.test(dependencies: dependencies, credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDCLIENTB"))
        let listed = try await clientB.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id])
        let resumed = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(resumed.state, .paused)
        resumed.resume()
        await clientB.coordinator().quiesce()
        let tag = try XCTUnwrap(harness.transport.madeTags.last)
        XCTAssertEqual(tag.transfer.stringValue, id)
        let credential = queryItems(of: harness.transport.madeRequests.last?.upload?.request.url)["X-Amz-Credential"] ?? ""
        XCTAssertTrue(credential.hasPrefix("AKIDCLIENTB/"), credential)
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: resumed)
        XCTAssertEqual(result.item.path, "public/photo.jpg")
        XCTAssertEqual(result.item.size, 100)
    }

    /// A transfer found in the store never takes a closed client's context: with only a closed client bound, its
    /// credentials wait, and it runs once an open client binds.
    ///
    /// - Given: an upload saved in progress with no task left, and a coordinator bound to one client, `AKIDCLOSED`, that
    ///   is closed, for which no client is registered
    /// - When:
    ///    - it reattaches, and then an open client, `AKIDOPEN`, binds
    /// - Then:
    ///    - until the bind it presigns nothing and makes no task, one effect waiting for a context; then its PUT is
    ///      signed with `AKIDOPEN`
    ///
    func testATransferFoundInTheStoreWaitsForAnOpenClient() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let closedClient = try harness.makeClient(accessKeyId: "AKIDCLOSED")
        await closedClient.close()
        let coordinator = harness.makeUnboundCoordinator()
        coordinator.inbox.yield(.bind(closedClient.core.context))

        await coordinator.finishReattach()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [])
        let waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 1)
        let openClient = try harness.makeClient(accessKeyId: "AKIDOPEN")
        coordinator.inbox.yield(.bind(openClient.core.context))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [earlierTag("upload-1")])
        let credential = queryItems(of: harness.transport.madeRequests.last?.upload?.request.url)["X-Amz-Credential"] ?? ""
        XCTAssertTrue(credential.hasPrefix("AKIDOPEN/"), credential)
        withExtendedLifetime((closedClient, openClient)) {}
    }

    /// A client's bind that reaches the coordinator once it has decided to drain launches none of the effects waiting
    /// for a client's context: the drain would refuse them, failing their transfer, whose record stays for the
    /// successor.
    ///
    /// - Given: a paused multipart upload saved with its upload ID, listed by a client that is closed while the session
    ///   lists its tasks, so that its ListParts waits for an open client; its operation is then released, and the
    ///   coordinator drains, its session's invalidation held
    /// - When:
    ///    - an open client's bind reaches the coordinator, and then the drain ends
    /// - Then:
    ///    - ListParts still waits, and S3 got no call; a successor lists the upload, paused
    ///
    func testABindAfterTheDrainDecisionLaunchesNoWaitingEffect() async throws {
        let listGate = Gate()
        let invalidationGate = Gate()
        let transport = FakeTransport(invalidationGate: invalidationGate, listGate: listGate)
        let harness = try ReattachHarness(for: self, transport: transport)
        let partSize = MultipartFixture.partSize
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload("upload-1", of: local, state: .paused, partSize: partSize, uploadId: "mpu-1")])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        // The task keeps only the IDs, so the listed operation goes with it.
        let listing = Task { try await client.listTransfers().map(\.transferID) }
        let held = await waitUntil { transport.waitingListingCount == 1 }
        XCTAssertTrue(held)
        await client.close()
        await listGate.open()
        let listed = try await listing.value
        XCTAssertEqual(listed, ["upload-1"])
        let waitingAtTheList = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waitingAtTheList, 1)
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)

        let openClient = try harness.makeClient(accessKeyId: "AKIDOPEN")
        coordinator.inbox.yield(.bind(openClient.core.context))
        await coordinator.barrier()

        let waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 1)
        XCTAssertEqual(harness.s3.operations, [])
        await invalidationGate.open()
        let drained = await waitUntil { harness.registry.state(of: .test) == nil }
        XCTAssertTrue(drained)
        let successor = try await openClient.listTransfers()
        XCTAssertEqual(successor.map(\.transferID), ["upload-1"])
        XCTAssertEqual(try XCTUnwrap(successor.first).uploadOperation().state, .paused)
        withExtendedLifetime(openClient) {}
    }

    /// With no client bound, a transfer found in the store takes the first open client registered for its bucket,
    /// skipping a closed one registered before it.
    ///
    /// - Given: an upload saved in progress with no task left, and a coordinator no client leased, for whose bucket a
    ///   closed client, `AKIDCLOSED`, and then an open one, `AKIDOPEN`, are registered
    /// - When:
    ///    - it reattaches
    /// - Then:
    ///    - its PUT is signed with `AKIDOPEN`
    ///
    func testATransferFoundInTheStoreSkipsAClosedRegisteredClient() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let closedClient = try harness.makeClient(accessKeyId: "AKIDCLOSED")
        await closedClient.close()
        let openClient = try harness.makeClient(accessKeyId: "AKIDOPEN")
        let coordinator = TransferCoordinator(
            scope: .test,
            environment: CoordinatorEnvironment(harness.dependencies),
            predecessor: nil,
            registry: harness.registry
        )

        await coordinator.finishReattach()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [earlierTag("upload-1")])
        let credential = queryItems(of: harness.transport.madeRequests.last?.upload?.request.url)["X-Amz-Credential"] ?? ""
        XCTAssertTrue(credential.hasPrefix("AKIDOPEN/"), credential)
        withExtendedLifetime((closedClient, openClient)) {}
    }

    // MARK: - A transfer submitted during reattach

    /// A transfer submitted while the session's tasks are being linked is never cancelled: `ensureSession()` gives no
    /// caller the session before the link, so its task is made after it.
    ///
    /// - Given: an upload saved in progress, a session that runs its task and an orphan's, and holds its listing
    /// - When:
    ///    - the transfers are listed, a new upload starts while the listing is held, and then the listing goes on
    /// - Then:
    ///    - both uploads are listed; the new one's task was made after the link and never cancelled, and it completes;
    ///      the earlier upload's task was adopted and the orphan's cancelled
    ///
    func testATransferSubmittedWhileTheTasksAreLinkedIsNotCancelled() async throws {
        let listGate = Gate()
        let earlierTasks = [earlierTag("upload-1").taskDescription, earlierTag("ghost").taskDescription]
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate, earlierTasks: earlierTasks))
        let later = try harness.locals.file("later.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: try harness.locals.file("earlier.jpg", holding: objectBytes(10)))])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        let submitted = client.uploadFile(path: .fromString("public/later.jpg"), local: later)
        // Its record is written, so it is listed too, and its task waits for the session.
        let saved = await waitFor { await harness.store.upserts.contains { $0.id.stringValue == submitted.transferID } }
        XCTAssertTrue(saved)
        XCTAssertEqual(harness.transport.madeTags, [])
        await listGate.open()
        let listed = try await listing.value
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", submitted.transferID])
        XCTAssertEqual(harness.transport.madeTags, [submitted.tag()])
        XCTAssertFalse(harness.transport.cancelledTags.contains(submitted.tag()))
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [false, true])
        harness.transport.emit(.completed(submitted.tag(), uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await boundedValue(of: submitted)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// Transfers submitted while the store is reattached, in any order against the list, are never cancelled.
    ///
    /// - Given: 100 rounds, each with a store holding an upload saved in progress and a session that runs its task and
    ///   an orphan's, every task completing once resumed
    /// - When:
    ///    - in each round 3 tasks are let go at once: one lists the transfers and two start uploads; the listing task
    ///      is made first, last or in between, so that a pool that runs its tasks in turn, as the strict one does, sees
    ///      every order
    /// - Then:
    ///    - each upload completes with the one task made for it, never cancelled; the earlier upload's task is adopted
    ///      and the orphan's cancelled. The test stops at the first round that fails
    ///
    func testTransfersSubmittedAsTheStoreIsReattachedAreNeverCancelled() async throws {
        let locals = try LocalFiles(for: self)
        let earlier = try locals.file("earlier.jpg", holding: objectBytes(10))
        let later = try locals.file("later.jpg", holding: objectBytes(10))
        let record = try TransferRecord.upload("upload-1", of: earlier)
        for round in 0 ..< 100 {
            let transport = FakeTransport(
                earlierTasks: [earlierTag("upload-1").taskDescription, earlierTag("ghost").taskDescription],
                onResume: { [.completed($0, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag\""])))] }
            )
            let harness = try ReattachHarness(for: self, transport: transport)
            await harness.seed([record])
            let client = try harness.makeClient()
            let lister = round % 3
            let start = Gate()
            let submitted = try await withThrowingTaskGroup(of: S3Operation<S3UploadResult>?.self) { group in
                for index in 0 ..< 3 {
                    group.addTask {
                        await start.wait()
                        guard index != lister else {
                            _ = try await client.listTransfers()
                            return nil
                        }
                        return client.uploadFile(path: .fromString("public/\(index).jpg"), local: later)
                    }
                }
                await start.open()
                return try await group.reduce(into: [S3Operation<S3UploadResult>]()) { submitted, next in
                    if let next {
                        submitted.append(next)
                    }
                }
            }

            for operation in submitted {
                _ = try await boundedValue(of: operation)
                let tags = transport.madeTags.filter { $0.transfer.stringValue == operation.transferID }
                XCTAssertEqual(tags.count, 1, "round \(round)")
                XCTAssertFalse(transport.cancelledTags.contains { $0.transfer.stringValue == operation.transferID }, "round \(round)")
            }
            XCTAssertEqual(transport.earlierLaunchTasks.map(\.wasCancelled), [false, true], "round \(round)")
            // A regression fails many rounds, each after a bounded wait, so stop at the first.
            if (testRun?.totalFailureCount ?? 0) > 0 {
                return
            }
        }
    }
}
