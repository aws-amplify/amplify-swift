//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import ClientRuntime
import SmithyHTTPAPI
import XCTest

/// How a multipart upload ends when it fails, is cancelled or is paused at the wrong time, on a fake transport and a
/// manual clock: one terminal result, its abort once its parts' tasks end (T4, T6, T8), its retries, and its stall
/// watchdog.
final class MultipartUploadFailureTests: XCTestCase {

    private let mebibyte: Int64 = 1_024 * 1_024

    private let accessDenied = ExpectedS3Error(
        caseName: "accessDenied",
        description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
        suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
            + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
            + "list the bucket.",
        statusCode: 403,
        s3ErrorCode: "AccessDenied"
    )

    private let cancelled = ExpectedS3Error(
        caseName: "cancelled",
        description: "The upload was cancelled.",
        suggestion: "Start the upload again."
    )

    // MARK: - One terminal result

    /// Two parts that fail at once end the upload once, with the first one's error, and abort it once (T1, T4).
    ///
    /// - Given: an upload of three parts whose three tasks run, part 2's finished without reporting it yet
    /// - When:
    ///    - part 1 completes with S3's 403 `AccessDenied`, then part 2 with S3's 400 `InvalidArgument`
    /// - Then:
    ///    - the value throws part 1's `.accessDenied` with 403 and `AccessDenied`, and the final snapshot is failed;
    ///      only part 3's task was cancelled, since part 2's had finished; one AbortMultipartUpload was sent, for
    ///      `mpu-1`
    ///
    func testPartsThatFailTogetherEndTheUploadOnce() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 10 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.resumedTags), Set((1 ... 3).map { operation.partTag($0) }))
        // So that stopping it records no cancel, whenever the coordinator gets to it.
        harness.transport.finishWithoutReporting(operation.partTag(2))

        let denied = uploadFailed(403, code: "AccessDenied", message: "Access Denied")
        harness.transport.emit(.completed(operation.partTag(1), denied))
        harness.transport.emit(.completed(operation.partTag(2), uploadFailed(400, code: "InvalidArgument", message: "Invalid Argument")))

        assertS3Error(try await uploadFailure(of: operation), accessDenied)
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
        XCTAssertEqual(harness.transport.cancelledTags, [operation.partTag(3)])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    // MARK: - The abort waits for the parts (T6)

    /// A cancel stops every running part's task, and the abort waits until each has reported its end, even one that
    /// finished first: the value throws `.cancelled` once it is sent.
    ///
    /// - Given: an upload of three parts whose tasks run, part 2's finished without reporting it yet
    /// - When:
    ///    - its operation is cancelled, and later part 2's task reports its 200
    /// - Then:
    ///    - parts 1 and 3 were cancelled at once; until part 2 reported, no abort was sent and the value hadn't
    ///      resolved; then one AbortMultipartUpload was sent for `mpu-1`, of the key in the bucket, and the value
    ///      throws `.cancelled`
    ///
    func testACancelAbortsOnceThePartsTasksHaveEnded() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 10 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.partTag(2))

        operation.cancel()
        await harness.quiesce()

        XCTAssertEqual(Set(harness.transport.cancelledTags), [operation.partTag(1), operation.partTag(3)])
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        XCTAssertNotEqual(operation.state, .cancelled)
        harness.upload(2, of: operation)
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        let abort = try XCTUnwrap(harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).first)
        XCTAssertEqual(abort.bucket, "my-app-bucket")
        XCTAssertEqual(abort.key, "public/video.mov")
        XCTAssertEqual(operation.handle.snapshot.state, .cancelled)
        harness.s3.assertConsumed()
    }

    /// A stopped part's task that never reports its end holds the abort back for 30 s at most.
    ///
    /// - Given: an upload of two parts whose tasks run, part 2's finished without reporting it
    /// - When:
    ///    - its operation is cancelled, and the clock moves 30 s on
    /// - Then:
    ///    - no abort was sent before; at 30 s one AbortMultipartUpload was sent, and the value throws `.cancelled`
    ///
    func testAnAbortWaitsAtMostThirtySecondsForAStoppedPart() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.partTag(2))

        operation.cancel()
        await harness.quiesce()
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        let armed = await waitUntil { harness.clock.deadlines == [seconds(30)] }
        XCTAssertTrue(armed, "The wake should sleep until 30 s: \(harness.clock.deadlines)")
        harness.clock.advance(to: seconds(30))

        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A cancel while the Create is in flight waits for its result, then aborts the upload it made (T8); no part runs.
    ///
    /// - Given: an upload whose CreateMultipartUpload is held
    /// - When:
    ///    - its operation is cancelled, then the Create returns `mpu-1`
    /// - Then:
    ///    - the value hadn't resolved before the Create returned; then one AbortMultipartUpload was sent for `mpu-1`, the
    ///      value throws `.cancelled`, and no part's task was made
    ///
    func testACancelWhileCreatingAbortsTheUploadTheCreateMade() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate(after: gate)
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        let creating = await waitUntil { harness.calls("CreateMultipartUpload") == 1 }
        XCTAssertTrue(creating)

        operation.cancel()
        await harness.coordinator.barrier()
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        XCTAssertNotEqual(operation.state, .cancelled)
        await gate.open()

        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.s3.assertConsumed()
    }

    /// The coordinator sends at most one abort per upload ID at a time (T4): one asked for while another of that ID is
    /// in flight is not sent again, and one asked for once that abort has ended is sent.
    ///
    /// - Given: a transfer whose machine, as it starts, asks for the aborts of `mpu-1`, of `mpu-1` again and of `mpu-2`,
    ///   then finishes
    /// - When:
    ///    - it is submitted to a client's coordinator; once its aborts have ended, a second transfer that asks for the
    ///      abort of `mpu-1` is submitted to it
    /// - Then:
    ///    - S3 got one AbortMultipartUpload for `mpu-1` and one for `mpu-2`, then a second for `mpu-1`
    ///
    func testAnAbortIsSentOncePerUploadIdAtATime() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptAbort()

        let first = submitAborts(of: ["mpu-1", "mpu-1", "mpu-2"], with: harness)
        await harness.quiesce()
        XCTAssertEqual(harness.abortedUploads.compactMap { $0 }.sorted(), ["mpu-1", "mpu-2"])
        let second = submitAborts(of: ["mpu-1"], with: harness)
        await harness.quiesce()

        XCTAssertEqual(harness.abortedUploads.compactMap { $0 }.sorted(), ["mpu-1", "mpu-1", "mpu-2"])
        withExtendedLifetime((first, second)) {}
        harness.s3.assertConsumed()
    }

    /// A failed abort logs a warning that names the upload ID, which is neither a key nor a path, and says a later
    /// launch aborts the upload only if its record was saved, as a store that failed a write saves nothing more, and for
    /// at most 7 days.
    ///
    /// - Given: a transfer whose machine, as it starts, asks for the abort of an upload, which S3 fails with 503
    ///   `SlowDown`
    /// - When:
    ///    - it is submitted to a client's coordinator
    /// - Then:
    ///    - the coordinator logged one warning that names the upload ID: S3 keeps its parts until a later launch
    ///      aborts it, if its record was saved, for at most 7 days, or the bucket's lifecycle rule removes them
    ///
    func testAFailedAbortWarnsWithItsUploadId() async throws {
        let sink = RecordingLogSink.shared
        let harness = try MultipartUploadHarness(for: self)
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        }
        let uploadId = "mpu-\(UUID().uuidString)"

        let handle = submitAborts(of: [uploadId], with: harness)
        await harness.quiesce()

        let warnings = sink.recorded.filter { $0.hasPrefix("warn AmplifyS3Client:") && $0.contains(uploadId) }
        XCTAssertEqual(warnings.count, 1, "\(warnings)")
        XCTAssertEqual(
            warnings.first?.hasSuffix(
                "could not abort multipart upload \(uploadId), whose parts S3 keeps until a later launch aborts it, if "
                    + "its record was saved, for at most 7 days, or the bucket's lifecycle rule removes them."
            ),
            true,
            "\(warnings)"
        )
        withExtendedLifetime(handle) {}
        harness.s3.assertConsumed()
    }

    /// A part's copy whose task is being made stays until the task is made, though the upload ended: a background
    /// session raises for an upload of a missing file. Then the task is cancelled and the copy goes.
    ///
    /// - Given: an upload of two parts whose tasks are held while they are made
    /// - When:
    ///    - the upload is cancelled, and then the tasks are let go
    /// - Then:
    ///    - the value throws `.cancelled` while both copies are still there; once the tasks are made, both are
    ///      cancelled and the copies are gone
    ///
    func testAPartsCopyStaysUntilItsTaskIsMade() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(taskGate: gate))
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        let held = await waitUntil { harness.transport.waitingTaskCount == 2 }
        XCTAssertTrue(held)
        let copies = [1, 2].map { harness.staging.partFile(for: operation.partTag($0)) }

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.blockingIO.flush()
        XCTAssertEqual(copies.filter { FileManager.default.fileExists(atPath: $0.path) }, copies)
        await gate.open()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(copies.filter { FileManager.default.fileExists(atPath: $0.path) }, [])
        XCTAssertEqual(Set(harness.transport.cancelledTags), [operation.partTag(1), operation.partTag(2)])
        harness.s3.assertConsumed()
    }

    /// A part's copy that comes back once its upload has ended is deleted: the machine that wanted it no longer takes it.
    ///
    /// - Given: an upload of two parts whose copies wait behind other work on the coordinator's blocking-I/O queue
    /// - When:
    ///    - the upload is cancelled while both parts are copied, and the queue then runs the copies
    /// - Then:
    ///    - the value throws `.cancelled`; once the copies come back, no part's task was made and the staging directory
    ///      is empty
    ///
    func testACopyThatComesBackToAnEndedUploadIsDeleted() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate(after: gate)
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        let creating = await waitUntil { harness.calls("CreateMultipartUpload") == 1 }
        XCTAssertTrue(creating)
        let hold = DispatchSemaphore(value: 0)
        harness.coordinator.blockingIO.queue.async {
            _ = hold.wait(timeout: .now() + 10)
        }
        await gate.open()
        // Both copies were told they are wanted, so their steps wait for the queue and come back after the cancel.
        let copying = await waitFor { await harness.coordinator.wantedCopySteps == 2 }
        XCTAssertTrue(copying)

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        hold.signal()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    /// A part's task the session refuses, as for a copy gone while its task was made, counts in the part's budget: the
    /// part backs off, is copied again for its next attempt, and the upload completes with no abort.
    ///
    /// - Given: an upload of two parts whose tasks are held while they are made, on a manual clock with a jitter of one
    ///   half
    /// - When:
    ///    - part 1's copy is deleted, the tasks are let go, the clock moves to 0.25 s, and both parts then complete
    /// - Then:
    ///    - part 1's first task was refused, and its second attempt sends a new copy of its own; the value is the
    ///      object, no abort was sent, and no copy is left
    ///
    func testAPartsTaskTheSessionRefusesIsCopiedAgain() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(taskGate: gate))
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        let held = await waitUntil { harness.transport.waitingTaskCount == 2 }
        XCTAssertTrue(held)

        try FileManager.default.removeItem(at: harness.staging.partFile(for: operation.partTag(1)))
        await gate.open()
        try await tick(harness, at: 0.25)

        XCTAssertEqual(Set(harness.transport.madeTags), [operation.partTag(2), operation.partTag(1, 2)])
        XCTAssertEqual(harness.requests[operation.partTag(1, 2)]?.upload?.file, harness.staging.partFile(for: operation.partTag(1, 2)))
        harness.upload(1, attempt: 2, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    /// A part whose every task the session refuses ends the upload once its budget is spent, after 1 + 3 attempts,
    /// with the staging directory's error, since the part's copy checked the file, and the upload is aborted.
    ///
    /// - Given: a client whose credentials provider deletes the staged part copies as each presign asks it, so that the
    ///   session refuses each part task, on a manual clock with a jitter of one half, and a file of one part
    /// - When:
    ///    - it uploads the file, and the clock moves to each backoff's end, at 0.25, 0.75 and 1.75 s
    /// - Then:
    ///    - the part is copied once per attempt, four times, and no task is made; the value throws `.localFile`, "A part
    ///      of the file to upload could not be read from the transfer's staging directory."; one AbortMultipartUpload
    ///      was sent for `mpu-1`
    ///
    func testAPartWhoseTasksTheSessionKeepsRefusingEndsTheUpload() async throws {
        let credentials = CopyDeletingCredentialsProvider()
        let harness = try MultipartUploadHarness(for: self, credentialsProvider: credentials)
        credentials.directory = harness.staging.url
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 101, with: harness)

        for time in [0.25, 0.75, 1.75] {
            try await tick(harness, at: time)
        }

        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "localFile",
            description: "A part of the file to upload could not be read from the transfer's staging directory.",
            suggestion: "Start the upload again."
        ))
        await harness.quiesce()
        XCTAssertEqual(credentials.deleted, (1 ... 4).map { "\(operation.transferID).1.\($0).part" })
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A part's presign that fails for a reason that may pass, as a credentials provider error whose disposition is
    /// `.retryWithBackoff`, counts in the part's budget: the part backs off and is presigned again, with a new copy, and
    /// the upload completes with no abort.
    ///
    /// - Given: a client whose credentials provider throws `CredentialsError.unknown` once, then succeeds, on a manual
    ///   clock with a jitter of one half, and a file of one part
    /// - When:
    ///    - it uploads the file, the clock moves to 0.25 s, and the part's second attempt completes
    /// - Then:
    ///    - the first attempt made no task; the second sends a copy of its own; the value is the object, the provider
    ///      was asked twice, and no abort was sent
    ///
    func testAPartWhosePresignFailsForAPassingReasonIsRetried() async throws {
        let credentials = ScriptedCredentialsProvider([CredentialsError.unknown("The refresh failed.", "Retry later.")])
        let harness = try MultipartUploadHarness(for: self, credentialsProvider: credentials)
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 101, with: harness)

        try await tick(harness, at: 0.25)
        XCTAssertEqual(harness.transport.madeTags, [operation.partTag(1, 2)])
        XCTAssertEqual(harness.requests[operation.partTag(1, 2)]?.upload?.file, harness.staging.partFile(for: operation.partTag(1, 2)))
        harness.upload(1, attempt: 2, of: operation)
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(credentials.calls, 2)
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// A copy whose removal waited for its task goes once the session refuses the task, and the coordinator forgets it.
    ///
    /// - Given: an upload of two parts whose tasks are held while they are made
    /// - When:
    ///    - the upload is cancelled, the session then reports itself invalid, and the tasks are let go, which it refuses
    /// - Then:
    ///    - the value throws `.cancelled` while both copies are still there; once the tasks are refused, both copies are
    ///      gone, no task was made, and the coordinator holds no part file and no removal
    ///
    func testACopyWhoseTaskIsRefusedGoesThen() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(taskGate: gate))
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        let held = await waitUntil { harness.transport.waitingTaskCount == 2 }
        XCTAssertTrue(held)
        let copies = [1, 2].map { harness.staging.partFile(for: operation.partTag($0)) }

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.blockingIO.flush()
        XCTAssertEqual(copies.filter { FileManager.default.fileExists(atPath: $0.path) }, copies)
        harness.transport.emit(.invalidated)
        await gate.open()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(copies.filter { FileManager.default.fileExists(atPath: $0.path) }, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.transport.tasksMadeOnInvalidSessions, 2)
        let starting = await harness.coordinator.startingUploadFiles
        XCTAssertEqual(starting, [:])
        let deferred = await harness.coordinator.deferredRemovals
        XCTAssertEqual(deferred, [])
        harness.s3.assertConsumed()
    }

    // MARK: - Pause and the Complete

    /// A pause while the Complete is in flight is a no-op (T7): the upload shows in progress and completes with it.
    ///
    /// - Given: an upload of two parts whose CompleteMultipartUpload is held
    /// - When:
    ///    - both parts complete, it is paused, and the Complete returns
    /// - Then:
    ///    - after the pause the upload still shows every byte in progress, and no task was made; the value is the
    ///      object, with the Complete's ETag
    ///
    func testAPauseWhileCompletingIsANoOp() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete(eTag: "\"etag-mpu\"", after: gate)
        let size = 5 * mebibyte + 1
        let operation = try startUpload(of: size, with: harness)
        await harness.coordinator.quiesce()
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let completing = await waitUntil { harness.calls("CompleteMultipartUpload") == 1 }
        XCTAssertTrue(completing)

        operation.pause()
        await harness.coordinator.barrier()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: size, totalBytes: size, state: .inProgress))
        XCTAssertEqual(Set(harness.transport.madeTags), [operation.partTag(1), operation.partTag(2)])
        await gate.open()
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        harness.s3.assertConsumed()
    }

    /// A paused part whose task had finished before the pause reports its end with its 200, which keeps its ETag: a
    /// resume sends only the other part, and the Complete names both.
    ///
    /// - Given: an upload of two parts whose tasks run, part 2's finished without reporting it yet
    /// - When:
    ///    - it is paused, part 2's task then reports its 200, and it is resumed, and part 1's second attempt completes
    /// - Then:
    ///    - the resume made only part 1's second attempt; the Complete names parts 1 and 2, with part 2's first ETag
    ///
    func testAPausedPartThatFinishedFirstKeepsItsETag() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.partTag(2))

        operation.pause()
        await harness.quiesce()
        XCTAssertEqual(operation.state, .paused)
        harness.upload(2, of: operation)
        await harness.coordinator.quiesce()
        operation.resume()
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), [operation.partTag(1), operation.partTag(2), operation.partTag(1, 2)])
        harness.upload(1, attempt: 2, of: operation)
        _ = try await boundedValue(of: operation)

        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1, 2])
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\""])
        harness.s3.assertConsumed()
    }

    /// A failed Create fails the upload with its error, and sends no abort: no upload was made.
    ///
    /// - Given: a client whose CreateMultipartUpload throws S3's 403 `AccessDenied`
    /// - When:
    ///    - it uploads a file over the threshold
    /// - Then:
    ///    - the value throws `.accessDenied`; no part's task was made and no abort was sent
    ///
    func testAFailedCreateFailsTheUploadWithoutAnAbort() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.s3.always("CreateMultipartUpload") { (_: CreateMultipartUploadInput) -> CreateMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)

        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// A failed Complete fails the upload with its error, and aborts it.
    ///
    /// - Given: a client whose CompleteMultipartUpload throws S3's 400 `InvalidPart`
    /// - When:
    ///    - an upload's two parts complete
    /// - Then:
    ///    - the value throws `.service` with 400 and `InvalidPart`, and one AbortMultipartUpload was sent for `mpu-1`
    ///
    func testAFailedCompleteAbortsTheUpload() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.s3.always("CompleteMultipartUpload") { (_: CompleteMultipartUploadInput) -> CompleteMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 400, s3ErrorCode: "InvalidPart")
        }
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()

        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        XCTAssertEqual(error.caseName, "service")
        XCTAssertEqual(error.statusCode, 400)
        XCTAssertEqual(error.s3ErrorCode, "InvalidPart")
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A Complete that fails for a lost network connection is sent again from the Complete's own budget, after an
    /// equal-jitter backoff, and the upload completes with no abort.
    ///
    /// - Given: an upload of two parts whose CompleteMultipartUpload fails twice with `NSURLErrorNotConnectedToInternet`
    ///   and then succeeds, on a manual clock with a jitter of one half
    /// - When:
    ///    - both parts complete, and the clock moves to each backoff's end
    /// - Then:
    ///    - the Complete is sent again at 0.375 s, and again at 1.125 s, the upload waiting meanwhile; the value is the
    ///      object, after three Completes and no abort
    ///
    func testACompleteThatFailsForANetworkDropIsSentAgain() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        for _ in 1 ... 2 {
            harness.s3.once("CompleteMultipartUpload") { (_: CompleteMultipartUploadInput) -> CompleteMultipartUploadOutput in
                throw URLError(.notConnectedToInternet)
            }
        }
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()

        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        try await tick(harness, at: 0.375)
        XCTAssertEqual(harness.calls("CompleteMultipartUpload"), 2)
        XCTAssertEqual(operation.state, .waiting)
        try await tick(harness, at: 1.125)
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(harness.calls("CompleteMultipartUpload"), 3)
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// A Complete whose 200 names no object, as when its body was cut short after S3 answered 200, doesn't complete the
    /// upload: it is an unreadable response, sent again from the Complete's own budget, and the upload completes with
    /// the object of the answer that has its ETag.
    ///
    /// - Given: an upload of two parts whose CompleteMultipartUpload answers 200 first without an ETag, then with an
    ///   empty one, then with the object's, on a manual clock with a jitter of one half
    /// - When:
    ///    - both parts complete, and the clock moves to each backoff's end
    /// - Then:
    ///    - the Complete is sent again at 0.375 s, and again at 1.125 s, the upload waiting meanwhile; the value has the
    ///      third answer's ETag and version ID, after three Completes and no abort
    ///
    func testACompleteWhose200NamesNoObjectIsSentAgain() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        for eTag in [nil, ""] {
            harness.s3.once("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
                CompleteMultipartUploadOutput(bucket: input.bucket, eTag: eTag, key: input.key)
            }
        }
        harness.scriptComplete(eTag: "\"etag-mpu\"", versionID: "version-3")
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()

        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        try await tick(harness, at: 0.375)
        XCTAssertEqual(harness.calls("CompleteMultipartUpload"), 2)
        XCTAssertEqual(operation.state, .waiting)
        try await tick(harness, at: 1.125)
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(result.item.versionID, "version-3")
        XCTAssertEqual(harness.calls("CompleteMultipartUpload"), 3)
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// A Complete that S3 answers with `NoSuchUpload` may have completed, its first answer lost, so HeadObject decides:
    /// the object this upload made, whose ETag is the one its parts' ETags make, completes it, with no abort.
    ///
    /// - Given: an upload of two parts that S3 takes with hex ETags, whose CompleteMultipartUpload S3 answers with 404
    ///   `NoSuchUpload`, and whose HeadObject finds an object of the file's size, with the parts' multipart ETag, dated
    ///   a minute after the upload started
    /// - When:
    ///    - both parts complete
    /// - Then:
    ///    - HeadObject is sent for the key in the bucket; the value has that object's ETag and version ID and the
    ///      file's size; no abort was sent
    ///
    func testANoSuchUploadCompleteCompletesWithTheObjectHeadObjectFinds() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let size = 5 * mebibyte + 1
        let eTag = "\"\(MultipartFixture.multipartETag([MultipartFixture.hexETag(1), MultipartFixture.hexETag(2)]))\""
        harness.scriptCreate()
        scriptNoSuchUploadComplete(harness)
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(
                contentLength: Int(size),
                eTag: eTag,
                lastModified: Date(timeIntervalSinceReferenceDate: 60),
                versionId: "version-9"
            )
        }
        let operation = try startUpload(of: size, with: harness)
        await harness.coordinator.quiesce()

        uploadWithHexETags(harness, operation)
        let result = try await boundedValue(of: operation)
        await harness.coordinator.quiesce()

        let head = try XCTUnwrap(harness.s3.inputs("HeadObject", as: HeadObjectInput.self).first)
        XCTAssertEqual(head.bucket, "my-app-bucket")
        XCTAssertEqual(head.key, "public/video.mov")
        XCTAssertEqual(result.item.eTag, eTag)
        XCTAssertEqual(result.item.versionID, "version-9")
        XCTAssertEqual(result.item.size, size)
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// The size HeadObject's check compares is the response's own Content-Length, not the SDK's `Int`, which can't hold
    /// 2 GiB or more on arm64_32 and gives 0 there. CI can't run arm64_32, so a scripted HeadObject stands in.
    ///
    /// - Given: an upload of two parts that S3 takes with hex ETags, whose CompleteMultipartUpload S3 answers with
    ///   `NoSuchUpload`, and whose HeadObject records a response with the file's size as its Content-Length but returns
    ///   an output whose `contentLength` is 0, as the SDK does on arm64_32 for a larger object
    /// - When:
    ///    - both parts complete
    /// - Then:
    ///    - the upload completes with the object, which has the file's size
    ///
    func testHeadObjectsSizeIsTheResponsesNotTheSDKsInt() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let size = 5 * mebibyte + 1
        let eTag = "\"\(MultipartFixture.multipartETag([MultipartFixture.hexETag(1), MultipartFixture.hexETag(2)]))\""
        harness.scriptCreate()
        scriptNoSuchUploadComplete(harness)
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectRecorder.current?.record(HeadObjectHeaders(Headers(["Content-Length": "\(size)"])))
            return HeadObjectOutput(contentLength: 0, eTag: eTag, lastModified: Date(timeIntervalSinceReferenceDate: 60))
        }
        let operation = try startUpload(of: size, with: harness)
        await harness.coordinator.quiesce()

        uploadWithHexETags(harness, operation)
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, eTag)
        XCTAssertEqual(result.item.size, size)
        harness.s3.assertConsumed()
    }

    /// A Complete that S3 answers with `NoSuchUpload` fails the upload with that `.notFound` when HeadObject finds
    /// another object, and sends no abort, since S3 has no upload to abort.
    ///
    /// - Given: an upload of two parts that S3 takes with hex ETags, whose CompleteMultipartUpload S3 answers with
    ///   `NoSuchUpload`, and whose HeadObject finds an object of the file's size, dated after the upload started, with
    ///   another ETag of two parts
    /// - When:
    ///    - both parts complete
    /// - Then:
    ///    - the value throws `.notFound` with 404 and `NoSuchUpload`; no abort was sent
    ///
    func testANoSuchUploadCompleteFailsWhenHeadObjectFindsAnotherObject() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let size = 5 * mebibyte + 1
        harness.scriptCreate()
        scriptNoSuchUploadComplete(harness)
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(
                contentLength: Int(size),
                eTag: "\"5d41402abc4b2a76b9719d911017c592-2\"",
                lastModified: Date(timeIntervalSinceReferenceDate: 60),
                versionId: "version-9"
            )
        }
        let operation = try startUpload(of: size, with: harness)
        await harness.coordinator.quiesce()

        uploadWithHexETags(harness, operation)
        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        XCTAssertEqual(error.caseName, "notFound")
        XCTAssertEqual(error.statusCode, 404)
        XCTAssertEqual(error.s3ErrorCode, "NoSuchUpload")
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    /// A path from the identity ID, on a client without an identity ID provider, fails the upload with
    /// `.configuration` before its Create.
    ///
    /// - Given: a client with no identity ID provider, and a local file over the threshold
    /// - When:
    ///    - it uploads the file to a `fromIdentityID` path
    /// - Then:
    ///    - the value throws `.configuration`, as any request with such a path does; S3 got no call, and no task was
    ///      made
    ///
    func testAnIdentityPathWithoutAProviderFailsBeforeTheCreate() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)

        let operation = harness.client.uploadFile(path: .fromIdentityID { "private/\($0)/video.mov" }, local: local)

        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "configuration",
            description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
            suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
        ))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.s3.assertConsumed()
    }

    /// A part whose presign fails, as when the credentials provider throws, ends the upload with `.credentials`, and the
    /// upload S3 made is aborted.
    ///
    /// - Given: a client whose credentials provider throws, with S3's multipart calls scripted, so that only the parts'
    ///   presigns ask it
    /// - When:
    ///    - it uploads a file of two parts
    /// - Then:
    ///    - the value throws `.credentials`, with the provider's error underneath; no part's task was made, and one
    ///      AbortMultipartUpload was sent for `mpu-1`
    ///
    func testAPartWhosePresignFailsEndsTheUploadAndAbortsIt() async throws {
        let harness = try MultipartUploadHarness(for: self, credentialsProvider: FailingCredentialsProvider(error: FixtureError()))
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)

        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        XCTAssertEqual(error.caseName, "credentials")
        XCTAssertTrue(error.underlyingError is FixtureError, "\(error)")
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A part URL the SDK can't build fails the upload with `.configuration`, pointing at `configureClient`, since a
    /// retry can't help, and the upload S3 made is aborted.
    ///
    /// - Given: a client whose `configureClient` adds an interceptor that gives each presigned request a path without
    ///   a leading "/", so the SDK has no URL for it, with S3's multipart calls scripted
    /// - When:
    ///    - it uploads a file of one part
    /// - Then:
    ///    - the value throws `.configuration`, saying the client could not create the URL, with a suggestion to check
    ///      the endpoint and interceptors set in `configureClient`, and `Presigner.UnreadableURL` underneath; no task
    ///      was made, and one AbortMultipartUpload was sent for `mpu-1`
    ///
    func testAPartURLTheSDKCannotBuildIsAConfigurationError() async throws {
        let options = AmplifyS3ClientOptions(multipartUploadThreshold: 100, configureClient: { configuration in
            configuration.httpInterceptorProviders = [RelativePathInterceptorProvider()]
        })
        let harness = try MultipartUploadHarness(for: self, options: options)
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = try startUpload(of: 101, with: harness)

        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        assertS3Error(error, ExpectedS3Error(
            caseName: "configuration",
            description: "The client could not create the URL.",
            suggestion: "Check the endpoint and any HTTP interceptors set in configureClient: the S3 SDK could not build a "
                + "URL with them."
        ))
        XCTAssertTrue(error.underlyingError is Presigner.UnreadableURL, "\(String(describing: error.underlyingError))")
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    // MARK: - Retries

    /// A part's task that the system cancelled, which the coordinator didn't stop, is retried after a backoff, with a
    /// new copy of its bytes, and the upload completes.
    ///
    /// - Given: an upload of two parts whose tasks run, on a manual clock with a jitter of one half
    /// - When:
    ///    - part 1's task ends with `NSURLErrorCancelled`, the clock moves 0.25 s on, and both parts then complete
    /// - Then:
    ///    - part 1's second attempt ran, with a copy of its own; the upload completes, and the Complete names parts 1
    ///      and 2
    ///
    func testAPartTheSystemCancelledIsRetried() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()

        harness.transport.emit(.completed(operation.partTag(1), .failure(URLError(.cancelled))))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed, "The wake should sleep until 0.25 s: \(harness.clock.deadlines)")
        harness.clock.advance(to: seconds(0.25))
        let retried = await waitUntil { harness.transport.resumedTags.contains(operation.partTag(1, 2)) }
        XCTAssertTrue(retried, "\(harness.transport.resumedTags)")
        await harness.coordinator.quiesce()
        harness.upload(1, attempt: 2, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(harness.requests[operation.partTag(1, 2)]?.upload?.file, harness.staging.partFile(for: operation.partTag(1, 2)))
        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1, 2])
        harness.s3.assertConsumed()
    }

    /// A part whose URL expired is presigned again at once, keeping its copy.
    ///
    /// - Given: an upload of two parts whose tasks run, and a credentials provider that counts its calls
    /// - When:
    ///    - part 1's task gets S3's 403 `AccessDenied` "Request has expired", and then both parts complete
    /// - Then:
    ///    - part 1's second attempt started without a backoff, its URL presigned again, with the credentials asked again,
    ///      and sends the same copy as the first; the upload completes
    ///
    func testAnExpiredPartURLIsPresignedAgainWithTheSameCopy() async throws {
        let credentials = ScriptedCredentialsProvider()
        let harness = try MultipartUploadHarness(for: self, credentialsProvider: credentials)
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        let asked = credentials.calls

        let expired = uploadFailed(403, code: "AccessDenied", message: "Request has expired")
        harness.transport.emit(.completed(operation.partTag(1), expired))
        await harness.coordinator.quiesce()

        XCTAssertTrue(harness.transport.resumedTags.contains(operation.partTag(1, 2)), "\(harness.transport.resumedTags)")
        XCTAssertEqual(harness.clock.deadlines, [])
        XCTAssertEqual(credentials.calls, asked + 1)
        let files = [operation.partTag(1), operation.partTag(1, 2)].map { harness.requests[$0]?.upload?.file }
        XCTAssertEqual(files[0], files[1])
        harness.upload(1, attempt: 2, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)
        harness.s3.assertConsumed()
    }

    // MARK: - The stall watchdog

    /// A watchdog tick that comes late, as after the app was suspended, opens another observation window instead of
    /// stalling the upload, and progress then keeps it going.
    ///
    /// - Given: an upload of two parts with a stall timeout of 60 s, whose tasks run from 0 s
    /// - When:
    ///    - part 1's task reports its first byte; the clock moves to 50 s, where the window opens, then to 75 s, 15 s
    ///      after the window's end; part 1 then reports bytes, the clock moves to 85 s, and both parts complete
    /// - Then:
    ///    - the tick at 75 s opened another window, to 85 s, rather than failing the upload; the progress re-armed the
    ///      watchdog for a full interval, so the tick at 85 s, on time, doesn't stall the upload either, and the wake
    ///      then sleeps until 125 s; the upload completes
    ///
    func testALateWatchdogTickOpensAnotherWindow() async throws {
        let harness = try MultipartUploadHarness(for: self, options: .uploads(threshold: 100, stallTimeout: 60))
        harness.scriptCreate()
        harness.scriptComplete()
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        harness.transport.emit(.progress(operation.partTag(1), bytes: 1, total: 5 * mebibyte))
        await harness.coordinator.barrier()

        try await tick(harness, at: 50)
        try await tick(harness, at: 75, expecting: 60)
        let reopened = await waitUntil { harness.clock.deadlines == [seconds(85)] }
        XCTAssertTrue(reopened, "Another window should end at 85 s: \(harness.clock.deadlines)")
        XCTAssertEqual(operation.state, .inProgress)
        harness.transport.emit(.progress(operation.partTag(1), bytes: mebibyte, total: 5 * mebibyte))
        // Applied at 75 s, before the clock moves on.
        await harness.coordinator.barrier()
        try await tick(harness, at: 85)
        XCTAssertEqual(operation.state, .inProgress)
        let rearmed = await waitUntil { harness.clock.deadlines == [seconds(125)] }
        XCTAssertTrue(rearmed, "The progress at 75 s should re-arm the watchdog to 125 s: \(harness.clock.deadlines)")
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)

        _ = try await boundedValue(of: operation)
        harness.s3.assertConsumed()
    }

    /// A watchdog deadline that passes once every part is uploaded does nothing: the Complete decides.
    ///
    /// - Given: an upload of two parts with a stall timeout of 60 s whose CompleteMultipartUpload is held
    /// - When:
    ///    - part 1's task reports its first byte, both parts complete at 0 s, and the clock moves to 120 s, past the
    ///      watchdog's old deadlines
    /// - Then:
    ///    - the wake ticked, but the upload was neither stalled nor aborted, and completes with the Complete's result
    ///
    func testAWatchdogDeadlineThatPassesWhileCompletingDoesNothing() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, options: .uploads(threshold: 100, stallTimeout: 60))
        harness.scriptCreate()
        harness.scriptComplete(after: gate)
        let operation = try startUpload(of: 5 * mebibyte + 1, with: harness)
        await harness.coordinator.quiesce()
        harness.transport.emit(.progress(operation.partTag(1), bytes: 1, total: 5 * mebibyte))
        await harness.coordinator.barrier()
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let completing = await waitUntil { harness.calls("CompleteMultipartUpload") == 1 }
        XCTAssertTrue(completing)
        let armed = await waitUntil { harness.clock.deadlines == [seconds(50)] }
        XCTAssertTrue(armed, "The wake should still sleep until 50 s: \(harness.clock.deadlines)")

        harness.clock.advance(to: seconds(120))
        let ticked = await waitFor { await harness.coordinator.tickCount == 1 }
        XCTAssertTrue(ticked)
        await gate.open()
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(harness.calls("AbortMultipartUpload"), 0)
        harness.s3.assertConsumed()
    }

    // MARK: - The file

    /// A file that changes after the upload started fails its parts' copies with `.localFile`, and the upload is
    /// aborted, so the object never mixes two versions of the file.
    ///
    /// - Given: an upload of a file of 5 MiB and 1 byte whose CreateMultipartUpload is held
    /// - When:
    ///    - the file is replaced with one of 10 bytes, and the Create returns, so the parts are copied
    /// - Then:
    ///    - the value throws `.localFile`, "The file to upload changed after the upload started."; no part's task was
    ///      made, one AbortMultipartUpload was sent, and the copies left no file
    ///
    func testAFileThatChangesFailsItsPartsCopies() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate(after: gate)
        harness.scriptAbort()
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let creating = await waitUntil { harness.calls("CreateMultipartUpload") == 1 }
        XCTAssertTrue(creating)

        try Data(count: 10).write(to: local)
        await gate.open()

        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload changed after the upload started.",
            suggestion: "Start the upload again once nothing is writing to the file."
        ))
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    // MARK: - Helpers

    /// Submits a transfer, not persisted, whose machine asks for the aborts of `uploadIds` in order as it starts, then
    /// finishes; the handle it returns keeps the transfer observed.
    private func submitAborts(of uploadIds: [String], with harness: MultipartUploadHarness) -> TransferHandle<S3UploadResult> {
        let coordinator = harness.coordinator
        let target = BucketTarget(bucketName: "my-app-bucket", region: "us-east-1")
        let machine = AbortingMachine(aborts: uploadIds.map {
            MultipartUploadMachine.AbortRequest(key: "public/video.mov", target: target, uploadId: $0)
        })
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.inbox.yield(.submit(TransferRequest(
            id: machine.id,
            machine: machine,
            handle: handle,
            operation: nil,
            context: harness.client.core.context,
            isPersisted: false
        )))
        return handle
    }

    /// Starts an upload of a sparse local file of `size` bytes to `public/video.mov`.
    private func startUpload(of size: Int64, with harness: MultipartUploadHarness) throws -> S3Operation<S3UploadResult> {
        let local = try harness.locals.file("video.mov", size: size)
        return harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
    }

    /// Answers each CompleteMultipartUpload with S3's 404 `NoSuchUpload`.
    private func scriptNoSuchUploadComplete(_ harness: MultipartUploadHarness) {
        harness.s3.always("CompleteMultipartUpload") { (_: CompleteMultipartUploadInput) -> CompleteMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload", message: "The specified upload does not exist.")
        }
    }

    /// Completes parts 1 and 2 with S3's 200 and the hex ETags `MultipartFixture.hexETag(_:)` gives.
    private func uploadWithHexETags(_ harness: MultipartUploadHarness, _ operation: S3Operation<S3UploadResult>) {
        for part in 1 ... 2 {
            harness.transport.emit(.completed(operation.partTag(part), MultipartFixture.uploaded(part, hexETags: true)))
        }
    }

    /// Waits for the wake to sleep until `expected` seconds, `time` if not given, then moves the clock to `time` and
    /// waits for the tick to be applied.
    private func tick(
        _ harness: MultipartUploadHarness,
        at time: TimeInterval,
        expecting expected: TimeInterval? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = seconds(expected ?? time)
        let armed = await waitUntil { harness.clock.deadlines == [deadline] }
        XCTAssertTrue(armed, "The wake should sleep until \(deadline): \(harness.clock.deadlines)", file: file, line: line)
        let ticks = await harness.coordinator.tickCount
        harness.clock.advance(to: seconds(time))
        let ticked = await waitFor { await harness.coordinator.tickCount > ticks }
        XCTAssertTrue(ticked, file: file, line: line)
        await harness.coordinator.quiesce()
    }
}

// MARK: - A machine that aborts

/// A transfer that, as it starts, asks for `aborts` in order, then finishes cancelled.
private struct AbortingMachine: TransferMachine {
    let id = TransferID.new()
    let aborts: [MultipartUploadMachine.AbortRequest]
    var finished = false

    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: finished ? .cancelled : .waiting)
    }

    var deadline: UInt64? {
        nil
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        guard case .start = event, !finished else {
            return []
        }
        finished = true
        return aborts.map { .abortUpload($0) } + [.finish(.failure(UploadMachine.cancelled))]
    }
}

// MARK: - A provider that deletes the part copies

/// A credentials provider that, as each presign asks it, deletes the part copies staged in `directory`, so that the
/// session refuses the task each copy was for; `deleted` names them, in order.
///
/// - Note: `@unchecked Sendable`: `staging` and `names` are only touched while holding `lock`.
private final class CopyDeletingCredentialsProvider: AWSCredentialsProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var staging: URL?
    private var names: [String] = []

    var directory: URL? {
        get { locked { staging } }
        set { locked { staging = newValue } }
    }

    var deleted: [String] {
        locked { names }
    }

    func resolve() async throws -> AWSCredentials {
        if let directory, let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in files.sorted() where name.hasSuffix(".part") {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                locked { names.append(name) }
            }
        }
        return TestCredentials(accessKeyId: "AKIDEXAMPLE")
    }

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - An interceptor no URL can be built with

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
