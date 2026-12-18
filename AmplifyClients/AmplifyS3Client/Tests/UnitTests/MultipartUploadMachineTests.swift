//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The multipart upload machine on its own: what it asks of the coordinator for the Create, its parts, the Complete and
/// the abort, given events in orders a coordinator test can't fix.
final class MultipartUploadMachineTests: XCTestCase {
    private typealias Machine = MultipartUploadMachine
    private let mebibyte = MultipartFixture.mebibyte

    // MARK: - The Create

    /// An upload resolves its key, saves its first record, then creates the upload with the object's content type,
    /// metadata and encryption; once it is created, its parts all wait for slots.
    ///
    /// - Given: a machine for 20 parts of 5 MiB and one of 512 bytes, with metadata and SSE-KMS with a key
    /// - When:
    ///    - it starts, its key resolves, and the upload is created
    /// - Then:
    ///    - it asks to resolve the path, then to persist a waiting record and create the upload with the key, the
    ///      bucket, the content type, the metadata and the encryption, then to persist the record with the upload's ID;
    ///      its 21 parts are pending, none holds a slot, and it wants one; it shows 0 of the file's bytes, waiting
    ///
    func testAnUploadResolvesItsKeyThenCreatesTheUpload() throws {
        var machine = MultipartFixture.machine(parts: 21, lastPart: 512, metadata: ["camera": "X100"], encryption: .awsKMS(keyID: "key-1"))

        XCTAssertEqual(describe(machine.give([.start])), ["resolve key"])
        let resolved = machine.give([.resolved(key: MultipartFixture.key)])
        XCTAssertEqual(describe(resolved), ["persist waiting", "create"])
        guard case .createUpload(let create)? = resolved.last else {
            return XCTFail("Expected a Create: \(describe(resolved))")
        }
        XCTAssertEqual(create, Machine.CreateRequest(
            key: MultipartFixture.key,
            target: MultipartFixture.target,
            contentType: "video/quicktime",
            metadata: ["camera": "X100"],
            serverSideEncryption: .awsKMS(keyID: "key-1")
        ))
        XCTAssertNil(try XCTUnwrap(records(resolved).first).uploadId)

        let created = machine.give([.created(key: MultipartFixture.key, uploadId: MultipartFixture.uploadId)])

        XCTAssertEqual(describe(created), ["persist waiting"])
        XCTAssertEqual(try XCTUnwrap(records(created).first).uploadId, MultipartFixture.uploadId)
        XCTAssertEqual(machine.parts.count, 21)
        for number in 1 ... 21 {
            XCTAssertEqual(machine.parts[number]?.state, .pending, "\(number)")
        }
        XCTAssertEqual(machine.parts.firstPending, 1)
        XCTAssertEqual(machine.partSlots, 0)
        XCTAssertTrue(machine.wantsPartSlot)
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 20 * 5 * mebibyte + 512, state: .waiting))
    }

    /// A cancel while the Create is in flight waits for its result, then aborts the upload it made (T8); a Create that
    /// fails leaves nothing to abort.
    ///
    /// - Given: two machines whose Creates are in flight
    /// - When:
    ///    - each is cancelled; the first's Create returns `mpu-1`, and the second's fails
    /// - Then:
    ///    - each cancel asks to persist a cancelled record with no upload ID, and the upload shows waiting; the first
    ///      then persists its record with `mpu-1`, whose abort is pending, aborts `mpu-1` and finishes cancelled; the
    ///      second persists and finishes cancelled, with nothing to abort
    ///
    func testACancelWhileCreatingAbortsTheUploadTheCreateMakes() throws {
        var aborted = MultipartFixture.machine()
        aborted.give([.start, .resolved(key: MultipartFixture.key)])
        var failed = aborted

        for (name, cancel) in [("aborted", aborted.give([.command(.cancel)])), ("failed", failed.give([.command(.cancel)]))] {
            XCTAssertEqual(describe(cancel), ["persist cancelled"], name)
            let record = try XCTUnwrap(records(cancel).first)
            XCTAssertNil(record.uploadId, name)
            XCTAssertEqual(record.lastError?.caseName, "cancelled", name)
        }
        XCTAssertEqual(aborted.progress.state, .waiting)
        XCTAssertNil(aborted.deadline)

        let created = aborted.give([.created(key: MultipartFixture.key, uploadId: MultipartFixture.uploadId)])
        XCTAssertEqual(describe(created), ["persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertTrue(try XCTUnwrap(records(created).first).hasPendingAbort)
        guard case .abortUpload(let abort)? = created.dropLast().last else {
            return XCTFail("Expected an abort: \(describe(created))")
        }
        XCTAssertEqual(abort, Machine.AbortRequest(key: MultipartFixture.key, target: MultipartFixture.target, uploadId: "mpu-1"))

        let createFailed = failed.give([.createFailed(S3Error.service("S3 returned HTTP 500 InternalError.", "Retry."))])
        XCTAssertEqual(describe(createFailed), ["persist cancelled", "finish cancelled"])
        XCTAssertFalse(try XCTUnwrap(records(createFailed).first).hasPendingAbort)
    }

    // MARK: - Parts

    /// A part starts only with a slot, the lowest-numbered pending one first, with a copy of its bytes; the parts hold
    /// their slots until their tasks end.
    ///
    /// - Given: an upload of two parts of 5 MiB and one of 1 MiB, created
    /// - When:
    ///    - it is given four slots, then part 1's task runs and S3 takes part 1
    /// - Then:
    ///    - nothing starts before a slot; the first three slots copy parts 1, 2 and 3, each from where the one before
    ///      ends, with the file's attributes, and the parts hold 1, 2, then 3 slots; it then wants none, and the fourth
    ///      slot asks for nothing; once S3 has part 1, two slots are held
    ///
    func testAPartStartsOnlyWithASlot() {
        var machine = MultipartFixture.machine(parts: 3, lastPart: mebibyte)
        machine.create()
        XCTAssertEqual(machine.partSlots, 0)

        for (part, offset, length) in [(1, Int64(0), 5 * mebibyte), (2, 5 * mebibyte, 5 * mebibyte), (3, 10 * mebibyte, mebibyte)] {
            let actions = machine.give([.slotGranted])
            XCTAssertEqual(describe(actions), ["slice \(part).1"])
            guard case .slicePart(_, let slice)? = actions.first else {
                return XCTFail("Expected a copy: \(describe(actions))")
            }
            XCTAssertEqual(slice, Machine.PartSlice(
                source: MultipartFixture.local,
                offset: offset,
                length: length,
                attributes: attributes(size: 11 * mebibyte, modified: 7, inode: 42)
            ))
            XCTAssertEqual(machine.partSlots, part)
        }
        XCTAssertFalse(machine.wantsPartSlot)
        XCTAssertEqual(describe(machine.give([.slotGranted])), [])
        XCTAssertEqual(machine.partSlots, 3)

        machine.give([
            .partSliced(MultipartFixture.tag(1), MultipartFixture.file(1)),
            .presigned(MultipartFixture.tag(1), MultipartFixture.url(1)),
            .taskCreated(MultipartFixture.tag(1)),
            .completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))
        ])
        XCTAssertEqual(machine.partSlots, 2)
    }

    /// Each copy is presigned as an UploadPart of its number, and sent by a PUT of its staged file that carries none of
    /// the object's settings.
    ///
    /// - Given: an accelerated upload of two parts, created, whose first part's slot came
    /// - When:
    ///    - part 1's copy is made, its URL presigned and its task made
    /// - Then:
    ///    - it asks to presign part 1 of `mpu-1` for the key, accelerated; to start a PUT of the URL sending the copy,
    ///      with no headers and the responsive-data service type; and to resume it; the upload then shows in progress
    ///
    func testAPartsCopyIsPresignedThenSent() {
        var machine = MultipartFixture.machine(parts: 2, metadata: ["camera": "X100"], accelerate: true, encryption: .aes256)
        machine.create()
        machine.give([.slotGranted])

        let sliced = machine.give([.partSliced(MultipartFixture.tag(1), MultipartFixture.file(1))])
        XCTAssertEqual(describe(sliced), ["presign 1.1"])
        guard case .presignPart(_, let presign)? = sliced.first else {
            return XCTFail("Expected a presign: \(describe(sliced))")
        }
        XCTAssertEqual(presign, Machine.PartRequest(
            key: MultipartFixture.key,
            target: MultipartFixture.target,
            accelerate: true,
            uploadId: MultipartFixture.uploadId,
            partNumber: 1
        ))
        let presigned = machine.give([.presigned(MultipartFixture.tag(1), MultipartFixture.url(1))])
        XCTAssertEqual(describe(presigned), ["start task 1.1"])
        guard case .startTask(_, .upload(let request, let file))? = presigned.first else {
            return XCTFail("Expected an upload task: \(describe(presigned))")
        }
        XCTAssertEqual(file, MultipartFixture.file(1))
        XCTAssertEqual(request.url, MultipartFixture.url(1))
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.allHTTPHeaderFields ?? [:], [:])
        XCTAssertEqual(request.networkServiceType, .responsiveData)
        XCTAssertEqual(machine.progress.state, .waiting)

        XCTAssertEqual(describe(machine.give([.taskCreated(MultipartFixture.tag(1))])), ["resume task 1.1"])
        XCTAssertEqual(machine.progress.state, .inProgress)
    }

    /// Once S3 has every part, in whatever order, CompleteMultipartUpload names each by its number, in number order,
    /// with its ETag; each part's record is saved and its copy deleted as S3 takes it.
    ///
    /// - Given: an upload of three parts, all running
    /// - When:
    ///    - S3 takes part 3, then part 1, then part 2
    /// - Then:
    ///    - parts 3 and 1 each ask to persist the part's record and delete its copy; part 2 also asks to complete parts
    ///      1, 2 and 3 of `mpu-1`, with their ETags; the upload then completes, in progress with every byte counted
    ///
    func testCompleteNamesEveryPartByNumberInOrder() throws {
        var machine = MultipartFixture.machine(parts: 3)
        machine.create()
        for part in 1 ... 3 {
            machine.run(part)
        }

        let third = machine.give([.completed(MultipartFixture.tag(3), MultipartFixture.uploaded(3))])
        XCTAssertEqual(describe(third), ["persist part 3", "remove part-3.1"])
        guard case .persistPart(let record)? = third.first else {
            return XCTFail("Expected a part's record: \(describe(third))")
        }
        XCTAssertEqual(record, PartRecord(transferID: MultipartFixture.id, number: 3, size: 5 * mebibyte, eTag: "\"etag-3\""))
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))])), ["persist part 1", "remove part-1.1"])
        let last = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])

        XCTAssertEqual(describe(last), ["persist part 2", "remove part-2.1", "complete 1,2,3"])
        guard case .completeUpload(let complete)? = last.last else {
            return XCTFail("Expected a Complete: \(describe(last))")
        }
        XCTAssertEqual(complete, Machine.CompleteRequest(
            key: MultipartFixture.key,
            target: MultipartFixture.target,
            uploadId: MultipartFixture.uploadId,
            parts: [
                Machine.CompletedPart(number: 1, eTag: "\"etag-1\""),
                Machine.CompletedPart(number: 2, eTag: "\"etag-2\""),
                Machine.CompletedPart(number: 3, eTag: "\"etag-3\"")
            ]
        ))
        XCTAssertEqual(machine.phase, .completing(cancelRequested: false))
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 15 * mebibyte, totalBytes: 15 * mebibyte, state: .inProgress))
    }

    /// The uploaded object comes from CompleteMultipartUpload's ETag and version ID, and from the request.
    ///
    /// - Given: an upload of two parts as `video/quicktime` with the metadata `camera: X100`, completing
    /// - When:
    ///    - the Complete returns the ETag `"etag-object-2"` and the version ID `version-1`
    /// - Then:
    ///    - it persists a completed record and finishes with the item: the key, the file's size, that ETag and version
    ///      ID, the content type and the metadata, and no date; the final snapshot is every byte, completed
    ///
    func testTheResultComesFromTheCompleteAndTheRequest() throws {
        var machine = MultipartFixture.machine(parts: 2, lastPart: mebibyte, metadata: ["camera": "X100"])
        machine.create()
        machine.uploadEveryPart()

        let actions = machine.give([.uploadCompleted(eTag: "\"etag-object-2\"", versionID: "version-1")])

        XCTAssertEqual(describe(actions), ["persist completed", "finish completed"])
        guard case .finish(.success(.upload(let result)))? = actions.last else {
            return XCTFail("Expected an upload's result: \(describe(actions))")
        }
        XCTAssertEqual(result.item, S3Item(
            path: MultipartFixture.key,
            size: 6 * mebibyte,
            eTag: "\"etag-object-2\"",
            contentType: "video/quicktime",
            metadata: ["camera": "X100"],
            versionID: "version-1"
        ))
        XCTAssertNil(result.item.lastModified)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 6 * mebibyte, totalBytes: 6 * mebibyte, state: .completed))
    }

    /// An empty file is uploaded as one empty part.
    ///
    /// - Given: a machine for a file of 0 bytes, created
    /// - When:
    ///    - its one part is copied, sent and taken, and the Complete returns
    /// - Then:
    ///    - the copy is of 0 bytes at 0, the Complete names part 1, and the upload completes with an item of size 0
    ///
    func testAnEmptyFileIsUploadedAsOneEmptyPart() throws {
        var machine = MultipartFixture.machine(size: 0)
        machine.create()
        XCTAssertEqual(machine.parts.count, 1)

        let slot = machine.give([.slotGranted])
        guard case .slicePart(_, let slice)? = slot.first else {
            return XCTFail("Expected a copy: \(describe(slot))")
        }
        XCTAssertEqual(slice.offset, 0)
        XCTAssertEqual(slice.length, 0)
        machine.give([
            .partSliced(MultipartFixture.tag(1), MultipartFixture.file(1)),
            .presigned(MultipartFixture.tag(1), MultipartFixture.url(1)),
            .taskCreated(MultipartFixture.tag(1))
        ])
        let completed = machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))])
        XCTAssertEqual(describe(completed), ["persist part 1", "remove part-1.1", "complete 1"])
        let finished = machine.give([.uploadCompleted(eTag: "\"etag-object-1\"", versionID: nil)])

        guard case .finish(.success(.upload(let result)))? = finished.last else {
            return XCTFail("Expected an upload's result: \(describe(finished))")
        }
        XCTAssertEqual(result.item.size, 0)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 0, state: .completed))
    }

    /// A file that 10,000 parts of 5 GiB can't hold fails as the upload starts, before its key resolves.
    ///
    /// - Given: a machine for a file of 10,000 × 5 GiB and one byte
    /// - When:
    ///    - it starts
    /// - Then:
    ///    - it finishes with `.validation`, saying the file is too large, asking for nothing else, and shows failed
    ///
    func testAFileTooLargeFailsAsItStarts() throws {
        var machine = MultipartFixture.machine(size: 10_000 * PartPlan.maximumPartSize + 1)
        XCTAssertNil(machine.plan)

        let actions = machine.give([.start])

        XCTAssertEqual(describe(actions), ["finish validation"])
        assertS3Error(try XCTUnwrap(finishedError(actions)), ExpectedS3Error(
            caseName: "validation",
            description: "The file is too large to upload: a multipart upload holds at most 10,000 parts of 5 GiB.",
            suggestion: "Upload a file of at most 53,687,091,200,000 bytes."
        ))
        XCTAssertEqual(machine.progress.state, .failed)
    }

    // MARK: - Retries

    /// Each part has its own retry budget of 1 + 3 attempts: a failure of one part doesn't count against another's,
    /// and each retry waits out its backoff without the part's slot, then copies its bytes again.
    ///
    /// - Given: an upload of two parts, both running
    /// - When:
    ///    - both get a 500; after the backoff, part 1's second attempt gets a 500 and part 2's a 200; part 1's third
    ///      and fourth attempts get 500s
    /// - Then:
    ///    - each 500 asks only to delete the copy, and the parts wait 0.25 s, then part 1 0.5 s and 1 s, holding no
    ///      slot; each retry copies its part again with a new attempt; part 1's third 500, the upload's fourth, is
    ///      still retried; its fourth fails the upload with `.service` and S3's status and code, and aborts `mpu-1`
    ///
    func testEachPartHasItsOwnRetryBudget() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.run(2)
        let internalError = uploadFailed(500, code: "InternalError", message: "We encountered an internal error. Please try again.")

        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), internalError)])), ["remove part-1.1"])
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), internalError)])), ["remove part-2.1"])
        XCTAssertEqual(machine.partSlots, 0)
        XCTAssertEqual(machine.deadline, seconds(0.25))
        XCTAssertEqual(describe(machine.give([.due], at: 0.25)), [])
        XCTAssertEqual(describe(machine.give([.slotGranted], at: 0.25)), ["slice 1.2"])
        machine.give([
            .partSliced(MultipartFixture.tag(1, 2), MultipartFixture.file(1, 2)),
            .presigned(MultipartFixture.tag(1, 2), MultipartFixture.url(1)),
            .taskCreated(MultipartFixture.tag(1, 2))
        ], at: 0.25)
        machine.run(2, attempt: 2, at: 0.25)

        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1, 2), internalError)], at: 0.25)), ["remove part-1.2"])
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2, 2), MultipartFixture.uploaded(2))], at: 0.25)), [
            "persist part 2", "remove part-2.2"
        ])
        XCTAssertEqual(machine.deadline, seconds(0.75))
        machine.give([.due], at: 0.75)
        machine.run(1, attempt: 3, at: 0.75)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1, 3), internalError)], at: 0.75)), ["remove part-1.3"])
        XCTAssertEqual(machine.deadline, seconds(1.75))
        machine.give([.due], at: 1.75)
        machine.run(1, attempt: 4, at: 1.75)
        let actions = machine.give([.completed(MultipartFixture.tag(1, 4), internalError)], at: 1.75)

        XCTAssertEqual(describe(actions), ["remove part-1.4", "persist failed", "abort mpu-1", "finish service"])
        let error = try XCTUnwrap(finishedError(actions))
        XCTAssertEqual(error.statusCode, 500)
        XCTAssertEqual(error.s3ErrorCode, "InternalError")
    }

    /// A resume starts every part's retry count again: after a pause, a part gets 1 + 3 attempts once more.
    ///
    /// - Given: an upload whose part 1's first three attempts each got a 500, and whose backoff is over
    /// - When:
    ///    - it is paused and resumed, and part 1's next attempt also gets a 500
    /// - Then:
    ///    - the 500 asks only to delete the copy, and the part waits 0.25 s, as after a first failure, instead of
    ///      failing the upload
    ///
    func testAResumeStartsEveryPartsRetryCountAgain() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        let internalError = uploadFailed(500, code: "InternalError", message: "We encountered an internal error. Please try again.")
        var time: TimeInterval = 0
        for attempt in 1 ... 3 {
            machine.run(1, attempt: attempt, at: time)
            machine.give([.completed(MultipartFixture.tag(1, attempt), internalError)], at: time)
            time = TimeInterval(machine.deadline ?? 0) / 1_000_000_000
            machine.give([.due], at: time)
        }
        XCTAssertEqual(machine.parts[1]?.state, .pending)

        machine.give([.command(.pause), .command(.resume)], at: time)
        machine.run(1, attempt: 4, at: time)
        let actions = machine.give([.completed(MultipartFixture.tag(1, 4), internalError)], at: time)

        XCTAssertEqual(describe(actions), ["remove part-1.4"])
        XCTAssertEqual(machine.deadline, seconds(time + 0.25))
        XCTAssertEqual(machine.phase, .uploading)
    }

    /// A throttled part has a count of its own, 1 + 7 attempts, whose backoffs double up to the cap without the part's
    /// slot; only its eighth `SlowDown` fails the upload.
    ///
    /// - Given: an upload of two parts, created
    /// - When:
    ///    - part 1's first seven attempts each get S3's 503 `SlowDown`, each retried once its backoff is over, and its
    ///      eighth gets one too
    /// - Then:
    ///    - each of the first seven asks only to delete the copy, and the part waits 0.25, 0.5, 1, 2, 4, 8 and 10 s,
    ///      holding no slot; the eighth deletes its copy, persists a failed record, aborts `mpu-1` and finishes with
    ///      `.service`, S3's 503 and `SlowDown`
    ///
    func testAThrottledPartBacksOffToTheCapBeforeFailingTheUpload() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        let slowDown = uploadFailed(503, code: "SlowDown", message: "Please reduce your request rate.")
        var time: TimeInterval = 0
        for (attempt, wait) in zip(1 ... 7, [0.25, 0.5, 1, 2, 4, 8, 10]) {
            machine.run(1, attempt: attempt, at: time)
            let actions = machine.give([.completed(MultipartFixture.tag(1, attempt), slowDown)], at: time)
            XCTAssertEqual(describe(actions), ["remove part-1.\(attempt)"])
            XCTAssertEqual(machine.partSlots, 0)
            XCTAssertEqual(machine.parts[1]?.state, .backingOff(until: seconds(time + wait)))
            time += wait
            machine.give([.due], at: time)
        }
        machine.run(1, attempt: 8, at: time)
        let actions = machine.give([.completed(MultipartFixture.tag(1, 8), slowDown)], at: time)

        XCTAssertEqual(describe(actions), ["remove part-1.8", "persist failed", "abort mpu-1", "finish service"])
        let error = try XCTUnwrap(finishedError(actions))
        XCTAssertEqual(error.statusCode, 503)
        XCTAssertEqual(error.s3ErrorCode, "SlowDown")
    }

    /// A running part's task that ends without a response, as for a lost connection or a task the system cancelled, is
    /// retried from the part's own budget: a lost connection from its count of 1 + 9 attempts, after half to all of
    /// each bound, and a cancelled task as a 500 is; the fourth cancelled end fails the upload with its error.
    ///
    /// - Given: an upload of two parts, both running
    /// - When:
    ///    - part 1's task ends with `NSURLErrorNetworkConnectionLost` and part 2's with `NSURLErrorCancelled`; part 2's
    ///      next three attempts end as its first did, and part 1's next one gets a 200
    /// - Then:
    ///    - each of the first two ends asks only to delete its copy and gives up its part's slot; part 1 waits 0.375 s
    ///      and part 2 0.25 s; part 2's second and third ends are retried too; its fourth deletes its copy, persists a
    ///      failed record, aborts `mpu-1` and finishes with `.unknown`, the URL error underneath
    ///
    func testARunningPartsTaskThatEndsWithoutAResponseIsRetried() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.run(2)
        let lost = Result<TaskResponse, any Error>.failure(URLError(.networkConnectionLost))
        let cancelled = Result<TaskResponse, any Error>.failure(URLError(.cancelled))

        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), lost)])), ["remove part-1.1"])
        XCTAssertEqual(machine.partSlots, 1)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), cancelled)])), ["remove part-2.1"])
        XCTAssertEqual(machine.partSlots, 0)
        XCTAssertEqual(machine.parts[1]?.state, .backingOff(until: seconds(0.375)))
        XCTAssertEqual(machine.parts[2]?.state, .backingOff(until: seconds(0.25)))
        XCTAssertEqual(machine.deadline, seconds(0.25))

        machine.give([.due], at: 0.25)
        machine.run(2, attempt: 2, at: 0.25)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2, 2), cancelled)], at: 0.25)), ["remove part-2.2"])
        XCTAssertEqual(machine.parts[2]?.state, .backingOff(until: seconds(0.75)))
        machine.give([.due], at: 0.375)
        machine.run(1, attempt: 2, at: 0.375)
        machine.give([.completed(MultipartFixture.tag(1, 2), MultipartFixture.uploaded(1))], at: 0.375)
        machine.give([.due], at: 0.75)
        machine.run(2, attempt: 3, at: 0.75)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2, 3), cancelled)], at: 0.75)), ["remove part-2.3"])
        XCTAssertEqual(machine.deadline, seconds(1.75))
        machine.give([.due], at: 1.75)
        machine.run(2, attempt: 4, at: 1.75)
        let actions = machine.give([.completed(MultipartFixture.tag(2, 4), cancelled)], at: 1.75)

        XCTAssertEqual(describe(actions), ["remove part-2.4", "persist failed", "abort mpu-1", "finish unknown"])
        let error = try XCTUnwrap(finishedError(actions))
        XCTAssertEqual((error.underlyingError as? URLError)?.code, .cancelled)
    }

    /// A part outlasts a network that is down for 10 s: a lost or missing connection has its own count, 1 + 9 attempts
    /// after half to all of each bound, so a part fails only after 45.75 to 91.5 s of backoffs.
    ///
    /// - Given: an upload of two parts, part 2 uploaded and part 1 running
    /// - When:
    ///    - part 1's task ends with `NSURLErrorNetworkConnectionLost`, and its next ones with
    ///      `NSURLErrorNotConnectedToInternet` until the clock passes 10 s, and then its PUT gets a 200; and, in a second
    ///      upload, part 1's attempts end with no connection ten times
    /// - Then:
    ///    - each end without a connection asks only to delete the copy, and the part waits 0.375, 0.75, 1.5, 3 and 6 s,
    ///      holding no slot; then S3 takes it and the upload completes, with nothing aborted; in the second, the waits go
    ///      on with 12, 15, 15 and 15 s, and the tenth end persists a failed record, aborts `mpu-1` and finishes with
    ///      `.unknown`, the URL error underneath
    ///
    func testAPartOutlastsATenSecondNetworkDrop() throws {
        let waits: [TimeInterval] = [0.375, 0.75, 1.5, 3, 6, 12, 15, 15, 15]
        for retried in [5, 9] {
            var machine = MultipartFixture.machine(parts: 2)
            machine.create()
            machine.run(1)
            machine.run(2)
            var actions = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])
            var time: TimeInterval = 0
            for (index, wait) in waits.prefix(retried).enumerated() {
                let attempt = index + 1
                if attempt > 1 {
                    actions += machine.give([.due], at: time)
                    machine.run(1, attempt: attempt, at: time)
                }
                let error = URLError(attempt == 1 ? .networkConnectionLost : .notConnectedToInternet)
                let ended = machine.give([.completed(MultipartFixture.tag(1, attempt), .failure(error))], at: time)
                XCTAssertEqual(describe(ended), ["remove part-1.\(attempt)"])
                XCTAssertEqual(machine.partSlots, 0)
                XCTAssertEqual(machine.parts[1]?.state, .backingOff(until: seconds(time + wait)))
                actions += ended
                time += wait
            }
            XCTAssertGreaterThan(time, 10)
            actions += machine.give([.due], at: time)
            machine.run(1, attempt: retried + 1, at: time)

            if retried == 5 {
                let uploaded = machine.give([.completed(MultipartFixture.tag(1, 6), MultipartFixture.uploaded(1))], at: time)
                XCTAssertEqual(describe(uploaded), ["persist part 1", "remove part-1.6", "complete 1,2"])
                actions += uploaded + machine.give([.uploadCompleted(eTag: "\"etag-object-2\"", versionID: nil)], at: time)
                XCTAssertEqual(machine.phase, .finished(.completed))
                XCTAssertFalse(describe(actions).contains("abort mpu-1"))
            } else {
                let last = machine.give([.completed(MultipartFixture.tag(1, 10), .failure(URLError(.notConnectedToInternet)))], at: time)
                XCTAssertEqual(describe(last), ["remove part-1.10", "persist failed", "abort mpu-1", "finish unknown"])
                let error = try XCTUnwrap(finishedError(last))
                XCTAssertEqual((error.underlyingError as? URLError)?.code, .notConnectedToInternet)
                XCTAssertEqual(time, 68.625)
            }
        }
    }

    /// An expired URL is presigned again at once, uncounted, keeping the part's copy and its slot.
    ///
    /// - Given: an upload whose part 1 runs
    /// - When:
    ///    - its task gets S3's 403 `AccessDenied` "Request has expired", and the new URL arrives
    /// - Then:
    ///    - it asks to presign attempt 2 of part 1 at once, with no backoff, still holding the slot; the new task sends
    ///      the same copy
    ///
    func testAnExpiredURLIsPresignedAgainAtOnce() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)

        let expired = uploadFailed(403, code: "AccessDenied", message: "Request has expired")
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), expired)])), ["presign 1.2"])
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(machine.partSlots, 1)
        let presigned = machine.give([.presigned(MultipartFixture.tag(1, 2), MultipartFixture.url(1))])

        guard case .startTask(_, .upload(_, let file))? = presigned.first else {
            return XCTFail("Expected an upload task: \(describe(presigned))")
        }
        XCTAssertEqual(file, MultipartFixture.file(1))
    }

    /// A part's presign that fails for a reason that may pass is retried from the part's own budget, as its failed task
    /// is: the part gives up its slot and its copy, waits out its backoff, and copies its bytes again.
    ///
    /// - Given: three uploads of two parts, whose part 1's URL is being presigned
    /// - When:
    ///    - the presign fails with a credentials refresh that failed on the network, with a locked credentials store,
    ///      or with a timeout the provider threw; the first upload is then due at 0.25 s and given slots, and S3 takes
    ///      both parts
    /// - Then:
    ///    - each failure asks only to delete part 1's copy, persisting and aborting nothing, and part 1 waits until
    ///      0.25 s, holding no slot, while the upload goes on; at 0.25 s a slot copies part 1 again as attempt 2, and
    ///      once S3 has both parts the upload completes them
    ///
    func testAPartWhosePresignFailsForAPassingReasonIsRetried() {
        var presigning = MultipartFixture.machine(parts: 2)
        presigning.create()
        presigning.give([.slotGranted, .partSliced(MultipartFixture.tag(1), MultipartFixture.file(1))])
        let failures = [
            S3ErrorMapper.credentials(CredentialsError.unknown("The refresh failed.", "Retry.", URLError(.notConnectedToInternet))),
            S3ErrorMapper.credentials(CredentialsError.storageUnavailable(.locked, "The keychain is locked.", "Unlock the device.")),
            S3ErrorMapper.credentials(URLError(.timedOut))
        ]
        var retried: [Machine] = []
        for failure in failures {
            var machine = presigning
            XCTAssertEqual(describe(machine.give([.presignFailed(MultipartFixture.tag(1), failure)])), ["remove part-1.1"], "\(failure)")
            XCTAssertEqual(machine.parts[1]?.state, .backingOff(until: seconds(0.25)), "\(failure)")
            XCTAssertEqual(machine.partSlots, 0, "\(failure)")
            XCTAssertEqual(machine.phase, .uploading, "\(failure)")
            retried.append(machine)
        }
        var machine = retried[0]

        machine.give([.due], at: 0.25)
        XCTAssertEqual(describe(machine.give([.slotGranted], at: 0.25)), ["slice 1.2"])
        machine.give([
            .partSliced(MultipartFixture.tag(1, 2), MultipartFixture.file(1, 2)),
            .presigned(MultipartFixture.tag(1, 2), MultipartFixture.url(1)),
            .taskCreated(MultipartFixture.tag(1, 2)),
            .completed(MultipartFixture.tag(1, 2), MultipartFixture.uploaded(1))
        ], at: 0.25)
        machine.run(2, at: 0.25)
        let last = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))], at: 0.25)
        XCTAssertEqual(describe(last), ["persist part 2", "remove part-2.1", "complete 1,2"])
    }

    /// A part's presigns and its tasks share its budget: whichever fails, its fourth failure fails the upload with that
    /// failure's error and aborts it, and a resume starts the count again.
    ///
    /// - Given: an upload of two parts
    /// - When:
    ///    - part 1's presign fails with a credentials refresh that failed, its next attempt's task gets a 500, and its
    ///      third attempt's presign fails; then, afresh, its fourth attempt's task gets a 500, or its fourth presign
    ///      fails, or the upload is paused and resumed before the fourth presign fails
    /// - Then:
    ///    - the first three failures wait 0.25, 0.5 and 1 s; the fourth deletes the copy, persists a failed record,
    ///      aborts `mpu-1` and finishes with `.service`, or with `.credentials` and the provider's error underneath;
    ///      after the resume, the presign's failure waits 0.25 s instead
    ///
    func testAPartsPresignAndPUTFailuresShareItsBudget() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        let refresh = S3ErrorMapper.credentials(CredentialsError.unknown("The refresh failed.", "Retry."))
        let internalError = uploadFailed(500, code: "InternalError", message: "We encountered an internal error. Please try again.")
        let tag = MultipartFixture.tag
        let file = MultipartFixture.file

        machine.give([.slotGranted, .partSliced(tag(1, 1), file(1, 1)), .presignFailed(tag(1, 1), refresh)])
        XCTAssertEqual(machine.deadline, seconds(0.25))
        machine.give([.due], at: 0.25)
        machine.run(1, attempt: 2, at: 0.25)
        machine.give([.completed(tag(1, 2), internalError)], at: 0.25)
        XCTAssertEqual(machine.deadline, seconds(0.75))
        machine.give([.due], at: 0.75)
        machine.give([.slotGranted, .partSliced(tag(1, 3), file(1, 3)), .presignFailed(tag(1, 3), refresh)], at: 0.75)
        XCTAssertEqual(machine.deadline, seconds(1.75))
        machine.give([.due], at: 1.75)

        var put = machine
        put.run(1, attempt: 4, at: 1.75)
        let putFailed = put.give([.completed(tag(1, 4), internalError)], at: 1.75)
        XCTAssertEqual(describe(putFailed), ["remove part-1.4", "persist failed", "abort mpu-1", "finish service"])
        var presign = machine
        let presignFailed = presign.give([.slotGranted, .partSliced(tag(1, 4), file(1, 4)), .presignFailed(tag(1, 4), refresh)], at: 1.75)
        XCTAssertEqual(describe(presignFailed), ["remove part-1.4", "persist failed", "abort mpu-1", "finish credentials"])
        XCTAssertTrue(try XCTUnwrap(finishedError(presignFailed)).underlyingError is CredentialsError)
        var resumed = machine
        resumed.give([.command(.pause), .command(.resume)], at: 1.75)
        let again = resumed.give([.slotGranted, .partSliced(tag(1, 4), file(1, 4)), .presignFailed(tag(1, 4), refresh)], at: 1.75)
        XCTAssertEqual(describe(again), ["remove part-1.4"])
        XCTAssertEqual(resumed.deadline, seconds(2))
    }

    /// A part's presign that fails for good ends the upload at once, with the abort: a signed-out user, an expired
    /// session, a misconfigured provider, an error of the provider's own or none.
    ///
    /// - Given: five uploads of two parts, whose part 1's URL is being presigned
    /// - When:
    ///    - each presign fails with `.credentials` over `.notSignedIn`, `.sessionExpired`, `.notConfigured`, an error
    ///      of the provider's own, or nothing
    /// - Then:
    ///    - each deletes the copy, persists a failed record, aborts `mpu-1` and finishes with `.credentials`
    ///
    func testAPartWhosePresignFailsForGoodEndsTheUploadAtOnce() {
        var presigning = MultipartFixture.machine(parts: 2)
        presigning.create()
        presigning.give([.slotGranted, .partSliced(MultipartFixture.tag(1), MultipartFixture.file(1))])
        let failures: [(String, Error)] = [
            ("not signed in", S3ErrorMapper.credentials(CredentialsError.notSignedIn("Not signed in.", "Sign in."))),
            ("session expired", S3ErrorMapper.credentials(CredentialsError.sessionExpired("Expired.", "Sign in again."))),
            ("not configured", S3ErrorMapper.credentials(CredentialsError.notConfigured("No identity pool.", "Configure one."))),
            ("the provider's own", S3ErrorMapper.credentials(FixtureError())),
            ("nothing", S3Error.credentials("No credentials.", "Sign in."))
        ]
        for (name, failure) in failures {
            var machine = presigning
            let actions = machine.give([.presignFailed(MultipartFixture.tag(1), failure)])
            XCTAssertEqual(describe(actions), ["remove part-1.1", "persist failed", "abort mpu-1", "finish credentials"], name)
        }
    }

    /// A part's task that the session refuses counts in the part's budget, and its next attempt copies the part again
    /// for a new task; the fourth refusal fails the upload with it, and aborts it.
    ///
    /// - Given: an upload of two parts
    /// - When:
    ///    - part 1's task is refused for a closing session, then for a missing file, then for a closing session, each
    ///      attempt's backoff waited out; its fourth attempt's task is refused for a missing file
    /// - Then:
    ///    - each of the first three refusals asks only to delete that attempt's copy, holding no slot, and waits 0.25,
    ///      0.5 and 1 s; the next slot copies part 1 again as attempt 2, 3, then 4; the fourth refusal deletes the
    ///      copy, persists a failed record, aborts `mpu-1` and finishes with `.localFile`, naming the staging
    ///      directory, not the file
    ///
    func testARefusedPartTaskIsCopiedAgain() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        let tag = MultipartFixture.tag
        var time: TimeInterval = 0
        var waits: [TimeInterval] = []
        for (index, refusal) in [LiveSession.closing, LiveSession.missingUploadFile, LiveSession.closing].enumerated() {
            let attempt = index + 1
            XCTAssertEqual(describe(machine.give([.slotGranted], at: time)), ["slice 1.\(attempt)"])
            machine.give([.partSliced(tag(1, attempt), MultipartFixture.file(1, attempt)), .presigned(tag(1, attempt), MultipartFixture.url(1))], at: time)
            XCTAssertEqual(describe(machine.give([.taskFailed(tag(1, attempt), refusal)], at: time)), ["remove part-1.\(attempt)"])
            XCTAssertEqual(machine.partSlots, 0)
            let until = TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000
            waits.append(until - time)
            time = until
            machine.give([.due], at: time)
        }
        XCTAssertEqual(waits, [0.25, 0.5, 1])
        XCTAssertEqual(describe(machine.give([.slotGranted], at: time)), ["slice 1.4"])
        machine.give([.partSliced(tag(1, 4), MultipartFixture.file(1, 4)), .presigned(tag(1, 4), MultipartFixture.url(1))], at: time)

        let actions = machine.give([.taskFailed(tag(1, 4), LiveSession.missingUploadFile)], at: time)

        XCTAssertEqual(describe(actions), ["remove part-1.4", "persist failed", "abort mpu-1", "finish localFile"])
        assertS3Error(try XCTUnwrap(finishedError(actions)), ExpectedS3Error(
            caseName: "localFile",
            description: "A part of the file to upload could not be read from the transfer's staging directory.",
            suggestion: "Start the upload again."
        ))
    }

    /// A part whose task can't read its staged copy, gone or unreadable, is copied again from the file for its next
    /// attempt, from the part's own budget, as a refused task is: the file itself was checked as the copy was made.
    ///
    /// - Given: an upload of two parts, whose part 1 runs
    /// - When:
    ///    - its task ends with `NSURLErrorFileDoesNotExist`, then its next ones with
    ///      `NSURLErrorNoPermissionsToReadFile` and `NSURLErrorFileIsDirectory`, each after its backoff; its fourth
    ///      attempt's task ends with `NSURLErrorFileDoesNotExist`
    /// - Then:
    ///    - each of the first three asks only to delete that attempt's copy and waits 0.25, 0.5 and 1 s, and the next
    ///      slot copies part 1 again as attempt 2, 3, then 4; the fourth deletes the copy, persists a failed record,
    ///      aborts `mpu-1` and finishes with `.localFile`, naming the staging directory, not the file, with the URL
    ///      error underneath
    ///
    func testAPartWhoseCopyIsLostIsCopiedAgain() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        var time: TimeInterval = 0
        var waits: [TimeInterval] = []
        for (index, code) in [URLError.Code.fileDoesNotExist, .noPermissionsToReadFile, .fileIsDirectory].enumerated() {
            let attempt = index + 1
            machine.run(1, attempt: attempt, at: time)
            let ended = machine.give([.completed(MultipartFixture.tag(1, attempt), .failure(URLError(code)))], at: time)
            XCTAssertEqual(describe(ended), ["remove part-1.\(attempt)"], "\(code)")
            let until = TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000
            waits.append(until - time)
            time = until
            machine.give([.due], at: time)
        }
        XCTAssertEqual(waits, [0.25, 0.5, 1])
        XCTAssertEqual(describe(machine.give([.slotGranted], at: time)), ["slice 1.4"])
        machine.give([
            .partSliced(MultipartFixture.tag(1, 4), MultipartFixture.file(1, 4)),
            .presigned(MultipartFixture.tag(1, 4), MultipartFixture.url(1)),
            .taskCreated(MultipartFixture.tag(1, 4))
        ], at: time)

        let actions = machine.give([.completed(MultipartFixture.tag(1, 4), .failure(URLError(.fileDoesNotExist)))], at: time)

        XCTAssertEqual(describe(actions), ["remove part-1.4", "persist failed", "abort mpu-1", "finish localFile"])
        let error = try XCTUnwrap(finishedError(actions))
        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "A part of the file to upload could not be read from the transfer's staging directory.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual((error.underlyingError as? URLError)?.code, .fileDoesNotExist)
    }

    /// A part that fails for good fails the upload with its error: the other parts' tasks stop, its record is saved
    /// as failed with the upload's ID for the abort, and once they end the upload is aborted.
    ///
    /// - Given: an upload of two parts, both running
    /// - When:
    ///    - part 1's task gets S3's 403 `AccessDenied`, then part 2's stopped task ends
    /// - Then:
    ///    - the 403 asks to delete part 1's copy, persist a failed record with `mpu-1` and `.accessDenied`, and stop part
    ///      2's task; part 2's end asks to delete its copy, persist the failed record, abort `mpu-1` and finish with
    ///      `.accessDenied`, S3's status and code
    ///
    func testAFailedPartFailsTheUploadWithItsError() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.run(2)

        let denied = machine.give([.completed(MultipartFixture.tag(1), uploadFailed(403, code: "AccessDenied", message: "Access Denied"))])
        XCTAssertEqual(describe(denied), ["remove part-1.1", "persist failed", "stop task 2.1"])
        let record = try XCTUnwrap(records(denied).first)
        XCTAssertEqual(record.uploadId, MultipartFixture.uploadId)
        XCTAssertEqual(record.lastError?.caseName, "accessDenied")
        XCTAssertTrue(record.hasPendingAbort)
        XCTAssertEqual(machine.progress.state, .waiting)

        let ended = machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))])
        XCTAssertEqual(describe(ended), ["remove part-2.1", "persist failed", "abort mpu-1", "finish accessDenied"])
        let error = try XCTUnwrap(finishedError(ended))
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
    }

    /// A copy that fails is a `.localFile` error: with the file checks' texts, or one about free storage for a staged
    /// copy the device had no room for; an `S3Error` passes through.
    ///
    /// - Given: five uploads whose part 1 is being copied
    /// - When:
    ///    - the copies fail with the file missing, with the file changed, with `EACCES`, with `ENOSPC`, and with a
    ///      `.localFile` error of their own
    /// - Then:
    ///    - each finishes with `.localFile` and aborts `mpu-1`: "The file to upload is missing.", "The file to upload
    ///      changed after the upload started.", "The file to upload could not be read." with `EACCES` underneath, one
    ///      about the staging directory and free storage with `ENOSPC` underneath, and the error as it was
    ///
    func testACopyThatFailsIsALocalFileError() throws {
        let own = S3Error.localFile("The part could not be copied.", "Start the upload again.")
        let cases: [(Error, String, String)] = [
            (UploadSource.Failure.missing, "The file to upload is missing.", "Check that the file exists, then start the upload again."),
            (UploadSource.Failure.changed, "The file to upload changed after the upload started.", "Start the upload again once nothing is writing to the file."),
            (POSIXError(.EACCES), "The file to upload could not be read.", "Check that the app can read the file, and that its "
                + "protection lets it be read when the upload runs, then start the upload again."),
            (POSIXError(.ENOSPC), "A part of the file to upload could not be copied into the transfer's staging directory.",
             "Check that the device has free storage, then start the upload again."),
            (own, own.errorDescription, own.recoverySuggestion)
        ]
        for (cause, description, suggestion) in cases {
            var machine = MultipartFixture.machine(parts: 2)
            machine.create()
            machine.give([.slotGranted])

            let actions = machine.give([.sliceFailed(MultipartFixture.tag(1), cause)])

            XCTAssertEqual(describe(actions), ["persist failed", "abort mpu-1", "finish localFile"], description)
            let error = try XCTUnwrap(finishedError(actions))
            assertS3Error(error, ExpectedS3Error(caseName: "localFile", description: description, suggestion: suggestion))
            if let posix = cause as? POSIXError {
                XCTAssertEqual((error.underlyingError as? POSIXError)?.code, posix.code)
            }
        }
    }

    /// A part that S3 takes without an ETag, or with an empty one, can't be named in the Complete, so it fails the
    /// upload; a stopped task's such 2xx doesn't count, and its part is sent again.
    ///
    /// - Given: two uploads whose part 1 runs, and one whose part 1's task was stopped by a pause
    /// - When:
    ///    - the running tasks get a 200 with no `ETag`, and one with an empty `ETag`; the stopped task gets a 200 with
    ///      an empty `ETag`, and the upload is resumed and given a slot
    /// - Then:
    ///    - each running task's 200 deletes the copy, persists a failed record, aborts `mpu-1` and finishes with
    ///      `.unknown`, saying so; the stopped task's 200 only deletes its copy, and the slot copies part 1 again
    ///
    func testAPartWithoutAnETagFailsTheUpload() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        var stopped = machine
        stopped.give([.command(.pause)])

        for headers in [[:], ["ETag": ""]] {
            var running = machine
            let actions = running.give([.completed(MultipartFixture.tag(1), .success(TaskResponse(statusCode: 200, headers: headers)))])

            XCTAssertEqual(describe(actions), ["remove part-1.1", "persist failed", "abort mpu-1", "finish unknown"], "\(headers)")
            assertS3Error(try XCTUnwrap(finishedError(actions)), ExpectedS3Error(
                caseName: "unknown",
                description: "S3 took a part of the upload without returning its ETag.",
                suggestion: "Start the upload again."
            ))
        }
        let empty = TaskResponse(statusCode: 200, headers: ["ETag": ""])
        XCTAssertEqual(describe(stopped.give([.completed(MultipartFixture.tag(1), .success(empty))])), ["remove part-1.1"])
        XCTAssertEqual(stopped.parts[1]?.state, .pending)
        stopped.give([.command(.resume)])
        XCTAssertEqual(describe(stopped.give([.slotGranted])), ["slice 1.2"])
    }

    // MARK: - Cancel and abort

    /// A cancel stops the running parts' tasks, and the upload is aborted only once each has reported its end (T6); its
    /// cancelled record is saved at once, with the upload's ID.
    ///
    /// - Given: an upload of three parts: 1 and 2 running, 3 being copied
    /// - When:
    ///    - it is cancelled, then part 1's stopped task ends, then part 2's
    /// - Then:
    ///    - the cancel asks to persist a cancelled record with `mpu-1` and to stop tasks 1 and 2, and the upload shows
    ///      waiting; part 1's end asks only to delete its copy; part 2's to delete its copy, persist the record, abort
    ///      `mpu-1` and finish cancelled; no slot is held at the end
    ///
    func testACancelAbortsOnceThePartsTasksHaveEnded() throws {
        var machine = MultipartFixture.machine(parts: 3)
        machine.create()
        machine.run(1)
        machine.run(2)
        machine.give([.slotGranted])

        let cancel = machine.give([.command(.cancel)])
        XCTAssertEqual(describe(cancel), ["persist cancelled", "stop task 1.1", "stop task 2.1"])
        XCTAssertEqual(try XCTUnwrap(records(cancel).first).uploadId, MultipartFixture.uploadId)
        XCTAssertEqual(machine.progress.state, .waiting)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), .failure(URLError(.cancelled)))])), ["remove part-1.1"])

        let last = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])

        XCTAssertEqual(describe(last), ["remove part-2.1", "persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(machine.partSlots, 0)
        XCTAssertEqual(machine.progress.state, .cancelled)
    }

    /// An abort waits at most 30 s for a stopped task to report its end (T6); after that it goes ahead, and the task's
    /// late end is absorbed.
    ///
    /// - Given: an upload whose part 1 runs
    /// - When:
    ///    - it is cancelled at 10 s, it is due at 39 s and at 40 s, and then the task's end comes
    /// - Then:
    ///    - its deadline is 40 s; at 39 s it asks for nothing; at 40 s it deletes the copy, persists the cancelled
    ///      record, aborts `mpu-1` and finishes cancelled; the late end asks for nothing
    ///
    func testAnAbortWaitsAtMost30SecondsForTheStoppedTasks() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)

        XCTAssertEqual(describe(machine.give([.command(.cancel)], at: 10)), ["persist cancelled", "stop task 1.1"])
        XCTAssertEqual(machine.deadline, seconds(40))
        XCTAssertEqual(describe(machine.give([.due], at: 39)), [])
        XCTAssertEqual(machine.phase, .aborting(awaitingCreate: false))

        XCTAssertEqual(describe(machine.give([.due], at: 40)), ["remove part-1.1", "persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))], at: 41)), [])
    }

    /// A cancel while completing lets the Complete, which can't be stopped, decide: the upload completes with the
    /// object if S3 made it, and is cancelled and aborted if the Complete fails. The cancel is saved at once, with the
    /// upload's ID, so a relaunch before the Complete returns aborts the upload instead of completing it.
    ///
    /// - Given: two uploads of two parts, completing
    /// - When:
    ///    - each is cancelled, and cancelled again; the first's Complete returns, and the second's fails
    /// - Then:
    ///    - the first cancel asks to persist a cancelled record with `mpu-1`, whose abort is pending, and the second
    ///      asks for nothing; the upload stays completing, in progress; the first persists a completed record and
    ///      finishes with the object; the second persists a cancelled record, aborts `mpu-1` and finishes cancelled
    ///
    func testACancelWhileCompletingLetsTheCompleteDecide() throws {
        var completed = MultipartFixture.machine(parts: 2)
        completed.create()
        completed.uploadEveryPart()
        var failed = completed

        let saved = completed.give([.command(.cancel)])
        XCTAssertEqual(describe(saved), ["persist cancelled"])
        let record = try XCTUnwrap(records(saved).first)
        XCTAssertEqual(record.uploadId, MultipartFixture.uploadId)
        XCTAssertEqual(record.lastError?.caseName, "cancelled")
        XCTAssertTrue(record.hasPendingAbort)
        XCTAssertEqual(describe(completed.give([.command(.cancel)])), [])
        XCTAssertEqual(describe(failed.give([.command(.cancel)])), ["persist cancelled"])
        XCTAssertEqual(describe(failed.give([.command(.cancel)])), [])
        XCTAssertEqual(completed.phase, .completing(cancelRequested: true))
        XCTAssertEqual(completed.progress.state, .inProgress)

        let made = completed.give([.uploadCompleted(eTag: "\"etag-object-2\"", versionID: nil)])
        XCTAssertEqual(describe(made), ["persist completed", "finish completed"])
        guard case .finish(.success(.upload(let result)))? = made.last else {
            return XCTFail("Expected an upload's result: \(describe(made))")
        }
        XCTAssertEqual(result.item.eTag, "\"etag-object-2\"")
        XCTAssertEqual(completed.progress.state, .completed)

        let refused = failed.give([.completeFailed(S3Error.service("S3 returned HTTP 400 InvalidPart.", "Retry the operation."))])
        XCTAssertEqual(describe(refused), ["persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(try XCTUnwrap(records(refused).first).lastError?.caseName, "cancelled")
        XCTAssertEqual(failed.progress.state, .cancelled)
    }

    // MARK: - The Complete's failures

    /// A Complete that fails for a network drop is sent again, from a budget of its own, after a backoff of half to all
    /// of its bound; meanwhile the upload waits with every byte counted, and nothing is aborted.
    ///
    /// - Given: an upload of two parts, completing
    /// - When:
    ///    - the Complete fails with `NSURLErrorNotConnectedToInternet` at 0 s; the upload is due at 0.3 s and at
    ///      0.375 s; the next Complete fails the same way; the upload is due at 1.125 s, and the Complete returns
    /// - Then:
    ///    - the failure asks for nothing: the Complete waits until 0.375 s, and the upload shows every byte, waiting;
    ///      at 0.3 s nothing is asked, and at 0.375 s the Complete is sent again with the same request, in progress;
    ///      the second failure waits 0.75 s, until 1.125 s, when it is sent once more; its result persists a completed
    ///      record and finishes with the object; no abort is asked for, and the Complete's budget counts two failures
    ///
    func testACompleteThatFailsForANetworkDropIsSentAgain() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.uploadEveryPart()
        let total = 2 * MultipartFixture.partSize
        let offline = S3ErrorMapper.map(URLError(.notConnectedToInternet), action: completeAction)

        XCTAssertEqual(describe(machine.give([.completeFailed(offline)])), [])
        XCTAssertEqual(machine.phase, .completingBackoff(until: seconds(0.375)))
        XCTAssertEqual(machine.deadline, seconds(0.375))
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: total, totalBytes: total, state: .waiting))
        XCTAssertEqual(describe(machine.give([.due], at: 0.3)), [])
        let again = machine.give([.due], at: 0.375)

        XCTAssertEqual(describe(again), ["complete 1,2"])
        guard case .completeUpload(let request)? = again.first else {
            return XCTFail("Expected a Complete: \(describe(again))")
        }
        XCTAssertEqual(request, Machine.CompleteRequest(
            key: MultipartFixture.key,
            target: MultipartFixture.target,
            uploadId: MultipartFixture.uploadId,
            parts: [Machine.CompletedPart(number: 1, eTag: "\"etag-1\""), Machine.CompletedPart(number: 2, eTag: "\"etag-2\"")]
        ))
        XCTAssertEqual(machine.progress.state, .inProgress)
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(describe(machine.give([.completeFailed(offline)], at: 0.375)), [])
        XCTAssertEqual(machine.deadline, seconds(1.125))
        XCTAssertEqual(describe(machine.give([.due], at: 1.125)), ["complete 1,2"])
        let made = machine.give([.uploadCompleted(eTag: "\"etag-object-2\"", versionID: "version-1")], at: 1.2)
        XCTAssertEqual(describe(made), ["persist completed", "finish completed"])
        XCTAssertEqual(machine.completeBudget.failures, 2)
    }

    /// A Complete is sent at most ten times while it fails for a reason that may pass, each retry after half to all of
    /// a bound that doubles up to 20 s; the tenth failure fails the upload and aborts it. A failure that won't pass
    /// fails it at once.
    ///
    /// - Given: three uploads of two parts, completing
    /// - When:
    ///    - the first's Complete gets S3's 503 `SlowDown` ten times, each sent again once its backoff is over; the
    ///      second's gets 400 `InvalidPart`, and the third's 403 `AccessDenied`
    /// - Then:
    ///    - the first nine ask for nothing and wait 0.375, 0.75, 1.5, 3, 6, 12, 15, 15 and 15 s, each followed by the
    ///      Complete again; the tenth persists a failed record, aborts `mpu-1` and finishes with `.service`, 503 and
    ///      `SlowDown`; the 400 and the 403 each do that on their first failure, with `.service` and `.accessDenied`
    ///
    func testACompleteIsSentAtMostTenTimes() throws {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.uploadEveryPart()
        let slowDown = S3ErrorMapper.map(TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown"), action: completeAction)
        var now: UInt64 = 0
        var waits: [TimeInterval] = []
        for attempt in 1 ... 9 {
            XCTAssertEqual(describe(machine.transition(.completeFailed(slowDown), context: context(at: now))), [], "\(attempt)")
            let until = try XCTUnwrap(machine.deadline, "\(attempt)")
            waits.append(TimeInterval(until - now) / 1_000_000_000)
            now = until
            XCTAssertEqual(describe(machine.transition(.due, context: context(at: now))), ["complete 1,2"], "\(attempt)")
        }
        let last = machine.transition(.completeFailed(slowDown), context: context(at: now))

        XCTAssertEqual(waits, [0.375, 0.75, 1.5, 3, 6, 12, 15, 15, 15])
        XCTAssertEqual(describe(last), ["persist failed", "abort mpu-1", "finish service"])
        let error = try XCTUnwrap(finishedError(last))
        XCTAssertEqual(error.statusCode, 503)
        XCTAssertEqual(error.s3ErrorCode, "SlowDown")
        for (status, code, caseName) in [(400, "InvalidPart", "service"), (403, "AccessDenied", "accessDenied")] {
            var refused = MultipartFixture.machine(parts: 2)
            refused.create()
            refused.uploadEveryPart()
            let failure = TransferResponseFailure(statusCode: status, s3ErrorCode: code, message: "Refused.")

            let actions = refused.give([.completeFailed(S3ErrorMapper.map(failure, action: completeAction))])

            XCTAssertEqual(describe(actions), ["persist failed", "abort mpu-1", "finish \(caseName)"], code)
            XCTAssertEqual(try XCTUnwrap(finishedError(actions)).s3ErrorCode, code)
        }
    }

    /// While the Complete waits to be sent again, a pause and a resume are no-ops (T7), and a cancel ends the upload at
    /// once, since no Complete is in flight. A cancel while a Complete is in flight lets it decide, so a failure then
    /// cancels the upload, with no backoff.
    ///
    /// - Given: an upload of two parts whose Complete failed with `NSURLErrorNotConnectedToInternet` at 0 s, and one
    ///   whose Complete is in flight
    /// - When:
    ///    - the first, afresh, is paused at 0.1 s and resumed at 0.2 s, then due at 0.375 s; or cancelled at 0.1 s,
    ///      then due at 0.375 s; the second is cancelled, and its Complete then fails the same way
    /// - Then:
    ///    - the pause and the resume ask for nothing, and the upload keeps waiting until 0.375 s, when the Complete is
    ///      sent again; the cancel persists a cancelled record with `mpu-1`, aborts it and finishes cancelled, and the
    ///      later `.due` asks for nothing; the second's failure persists a cancelled record, aborts `mpu-1` and
    ///      finishes cancelled, counting nothing in the Complete's budget
    ///
    func testAPauseOrCancelWhileTheCompleteWaitsToBeSentAgain() throws {
        var inFlight = MultipartFixture.machine(parts: 2)
        inFlight.create()
        inFlight.uploadEveryPart()
        var waiting = inFlight
        let offline = S3ErrorMapper.map(URLError(.notConnectedToInternet), action: completeAction)
        waiting.give([.completeFailed(offline)])

        var paused = waiting
        XCTAssertEqual(describe(paused.give([.command(.pause)], at: 0.1)), [])
        XCTAssertEqual(paused.progress.state, .waiting)
        XCTAssertEqual(describe(paused.give([.command(.resume)], at: 0.2)), [])
        XCTAssertEqual(paused.phase, .completingBackoff(until: seconds(0.375)))
        XCTAssertEqual(describe(paused.give([.due], at: 0.375)), ["complete 1,2"])

        var cancelled = waiting
        let cancel = cancelled.give([.command(.cancel)], at: 0.1)
        XCTAssertEqual(describe(cancel), ["persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(try XCTUnwrap(records(cancel).first).uploadId, MultipartFixture.uploadId)
        XCTAssertEqual(describe(cancelled.give([.due], at: 0.375)), [])
        XCTAssertEqual(cancelled.progress.state, .cancelled)

        inFlight.give([.command(.cancel)])
        let failed = inFlight.give([.completeFailed(offline)])
        XCTAssertEqual(describe(failed), ["persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(inFlight.completeBudget, RetryBudget())
    }

    /// A Complete that S3 answers with `NoSuchUpload` may have completed, its first answer lost, so HeadObject decides
    /// before anything is reported, and nothing is aborted: the upload's own object completes it, and anything else, or
    /// a HeadObject that fails, fails it with S3's `NoSuchUpload`.
    ///
    /// - Given: an upload of two parts with S3's hex ETags, completing
    /// - When:
    ///    - the Complete fails with `NoSuchUpload`; then, afresh, HeadObject finds an object with the parts' multipart
    ///      ETag, the file's size and the upload's start as its date, or one whose ETag ends in -13, or HeadObject
    ///      fails
    /// - Then:
    ///    - the failure asks for HeadObject of the key in the bucket, and the upload waits, with no deadline, its
    ///      Complete's budget unspent; the object persists a completed record without the upload ID and finishes with
    ///      the item, which has HeadObject's ETag and version ID; the other object and the failure persist a failed
    ///      record without the upload ID and finish with `.notFound` and `NoSuchUpload`; none asks for an abort
    ///
    func testACompleteWithNoSuchUploadIsConfirmedWithHeadObject() throws {
        var made = MultipartFixture.machine(parts: 2)
        made.create()
        made.uploadEveryPart(hexETags: true)
        let size = 2 * MultipartFixture.partSize

        let asked = made.give([.completeFailed(MultipartFixture.noSuchUpload)])
        XCTAssertEqual(describe(asked), ["head object"])
        guard case .headObject(let request)? = asked.first else {
            return XCTFail("Expected a HeadObject: \(describe(asked))")
        }
        XCTAssertEqual(request, Machine.HeadRequest(key: MultipartFixture.key, target: MultipartFixture.target))
        XCTAssertEqual(made.phase, .confirming(paused: false, cancelRequested: false))
        XCTAssertEqual(made.progress.state, .waiting)
        XCTAssertNil(made.deadline)
        XCTAssertEqual(made.completeBudget, RetryBudget())
        var other = made
        var unknown = made

        let completed = made.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size))])
        XCTAssertEqual(describe(completed), ["persist completed", "finish completed"])
        XCTAssertNil(try XCTUnwrap(records(completed).first).uploadId)
        guard case .finish(.success(.upload(let result)))? = completed.last else {
            return XCTFail("Expected an upload's result: \(describe(completed))")
        }
        XCTAssertEqual(result.item.eTag, MultipartFixture.object(parts: 2, size: size).eTag)
        XCTAssertEqual(result.item.versionID, "version-1")
        XCTAssertEqual(result.item.size, size)

        let notOurs = other.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size, eTag: "\"abc-13\""))])
        let failed = unknown.give([.headFailed(S3ErrorMapper.map(URLError(.timedOut), action: "read the object"))])
        for (name, actions) in [("other", notOurs), ("unknown", failed)] {
            XCTAssertEqual(describe(actions), ["persist failed", "finish notFound"], name)
            XCTAssertNil(try XCTUnwrap(records(actions).first).uploadId, name)
            XCTAssertEqual(try XCTUnwrap(finishedError(actions)).s3ErrorCode, "NoSuchUpload", name)
        }
    }

    /// HeadObject's object counts only if the upload made it: its ETag is the one the upload's parts make, in any case
    /// and with or without quotes, it has the file's size, and S3 dated it no earlier than 15 minutes before the upload
    /// started. There is no fallback: parts whose ETags aren't S3's hex can't be matched.
    ///
    /// - Given: an upload of two parts with S3's hex ETags, whose Complete S3 answered with `NoSuchUpload`, and one
    ///   whose parts' ETags aren't hex
    /// - When:
    ///    - HeadObject finds, afresh, an object of another size; one dated an hour, or 15 minutes and a second, before
    ///      the start; one with no date; one with no ETag; one of the file's size dated at the start whose ETag ends in
    ///      -2 but isn't the parts'; one dated 15 minutes before, or 10; one whose ETag is in capitals, or unquoted;
    ///      and, for the other upload, one with an ETag ending in -2
    /// - Then:
    ///    - the other size, the old dates, no date, no ETag, the wrong ETag and the other upload's object fail it with
    ///      `.notFound`; the dates 15 and 10 minutes before, the capitals and the unquoted ETag complete it
    ///
    func testHeadObjectTakesOnlyAnObjectThisUploadMade() {
        var confirming = MultipartFixture.machine(parts: 2)
        confirming.create()
        confirming.uploadEveryPart(hexETags: true)
        confirming.give([.completeFailed(MultipartFixture.noSuchUpload)])
        let size = 2 * MultipartFixture.partSize
        let ours = MultipartFixture.object(parts: 2, size: size).eTag ?? ""
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let rows: [(String, Machine.HeadedObject, String)] = [
            ("another size", MultipartFixture.object(parts: 2, size: size + 1), "notFound"),
            ("an hour before", MultipartFixture.object(parts: 2, size: size, lastModified: start - 3_600), "notFound"),
            ("15 minutes and a second before", MultipartFixture.object(parts: 2, size: size, lastModified: start - 901), "notFound"),
            ("no date", MultipartFixture.object(parts: 2, size: size, lastModified: nil), "notFound"),
            ("no ETag", Machine.HeadedObject(eTag: nil, versionID: nil, size: size, lastModified: start), "notFound"),
            ("another ETag of 2 parts", MultipartFixture.object(parts: 2, size: size, eTag: "\"5d41402abc4b2a76b9719d911017c592-2\""), "notFound"),
            ("15 minutes before", MultipartFixture.object(parts: 2, size: size, lastModified: start - 900), "completed"),
            ("10 minutes before", MultipartFixture.object(parts: 2, size: size, lastModified: start - 600), "completed"),
            ("in capitals", MultipartFixture.object(parts: 2, size: size, eTag: ours.uppercased()), "completed"),
            ("unquoted", MultipartFixture.object(parts: 2, size: size, eTag: ours.replacingOccurrences(of: "\"", with: "")), "completed")
        ]
        for (name, object, outcome) in rows {
            var machine = confirming
            let actions = machine.give([.objectHeaded(object)])
            XCTAssertEqual(describe(actions), ["persist \(outcome == "completed" ? "completed" : "failed")", "finish \(outcome)"], name)
        }

        var unmatched = MultipartFixture.machine(parts: 2)
        unmatched.create()
        unmatched.uploadEveryPart()
        unmatched.give([.completeFailed(MultipartFixture.noSuchUpload)])
        let actions = unmatched.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size, eTag: "\"abc-2\""))])
        XCTAssertEqual(describe(actions), ["persist failed", "finish notFound"])
    }

    /// The multipart ETag is the MD5 of the parts' 16-byte digests in part order, in lowercase hex, then "-" and the
    /// parts' count; parts whose ETags aren't each 32 hex digits have none.
    ///
    /// - Given: the MD5s of "hello" and "world" as part ETags, quoted or not, in any case
    /// - When:
    ///    - the multipart ETag is computed for both, for the first alone, and for parts with another ETag or none
    /// - Then:
    ///    - both give 065947336a2f2a95ba8899f3675c3be6-2, the first alone 62109206880d38a4010a98e11243924a-1, and an
    ///      ETag of 31 or 33 digits, one with a character that isn't hex, a multipart ETag, or no parts give `nil`
    ///
    func testTheMultipartETagIsTheMD5OfItsPartsDigests() {
        let hello = "5d41402abc4b2a76b9719d911017c592"
        let world = "7d793037a0760186574b0282f2f435e7"
        func parts(_ eTags: String...) -> [Machine.CompletedPart] {
            eTags.enumerated().map { Machine.CompletedPart(number: $0.offset + 1, eTag: $0.element) }
        }

        XCTAssertEqual(Machine.multipartETag(of: parts("\"\(hello)\"", "\"\(world)\"")), "065947336a2f2a95ba8899f3675c3be6-2")
        XCTAssertEqual(Machine.multipartETag(of: parts(hello.uppercased(), world)), "065947336a2f2a95ba8899f3675c3be6-2")
        XCTAssertEqual(Machine.multipartETag(of: parts(hello)), "62109206880d38a4010a98e11243924a-1")
        XCTAssertEqual(MultipartFixture.multipartETag(["\"\(hello)\"", world]), "065947336a2f2a95ba8899f3675c3be6-2")
        for eTag in [String(hello.dropLast()), hello + "0", "+" + hello.dropFirst(), "abc-2", ""] {
            XCTAssertNil(Machine.multipartETag(of: parts(eTag, world)), eTag)
        }
        XCTAssertNil(Machine.multipartETag(of: []))
    }

    /// A cancel while HeadObject is in flight lets it decide, as a cancel while completing lets the Complete: the
    /// upload's own object completes it, and anything else cancels it, with no abort; a pause shows paused, and
    /// HeadObject still decides.
    ///
    /// - Given: uploads of two parts with S3's hex ETags, whose Complete S3 answered with `NoSuchUpload`, and one
    ///   cancelled while completing
    /// - When:
    ///    - the first ones are cancelled; the other's Complete then gets `NoSuchUpload`; HeadObject finds the upload's
    ///      object, or another, or fails; and one is paused and resumed, then paused again before HeadObject finds the
    ///      upload's object
    /// - Then:
    ///    - each cancel asks for nothing, the upload waiting, and the Complete cancelled meanwhile asks for HeadObject;
    ///      the upload's object completes each; another object or a failed HeadObject persists a cancelled record
    ///      without the upload ID and finishes cancelled, with no abort; while paused it shows paused, a resume takes
    ///      it back to waiting, and the object then completes the paused upload
    ///
    func testACancelWhileConfirmingLetsHeadObjectDecide() throws {
        var completing = MultipartFixture.machine(parts: 2)
        completing.create()
        completing.uploadEveryPart(hexETags: true)
        let size = 2 * MultipartFixture.partSize
        var confirming = completing
        confirming.give([.completeFailed(MultipartFixture.noSuchUpload)])

        var cancelled = confirming
        XCTAssertEqual(describe(cancelled.give([.command(.cancel)])), [])
        XCTAssertEqual(cancelled.phase, .confirming(paused: false, cancelRequested: true))
        XCTAssertEqual(cancelled.progress.state, .waiting)
        var cancelledFirst = completing
        cancelledFirst.give([.command(.cancel)])
        XCTAssertEqual(describe(cancelledFirst.give([.completeFailed(MultipartFixture.noSuchUpload)])), ["head object"])
        XCTAssertEqual(cancelledFirst.phase, .confirming(paused: false, cancelRequested: true))

        for (name, machine) in [("cancelled", cancelled), ("cancelled first", cancelledFirst)] {
            var ours = machine
            XCTAssertEqual(describe(ours.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size))])), [
                "persist completed", "finish completed"
            ], name)
            var other = machine
            let notOurs = other.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size, eTag: "\"abc-13\""))])
            var failed = machine
            let unknown = failed.give([.headFailed(FixtureError())])
            for actions in [notOurs, unknown] {
                XCTAssertEqual(describe(actions), ["persist cancelled", "finish cancelled"], name)
                XCTAssertNil(try XCTUnwrap(records(actions).first).uploadId, name)
            }
        }

        var paused = confirming
        XCTAssertEqual(describe(paused.give([.command(.pause)])), [])
        XCTAssertEqual(paused.progress.state, .paused)
        XCTAssertEqual(describe(paused.give([.command(.resume)])), [])
        XCTAssertEqual(paused.progress.state, .waiting)
        paused.give([.command(.pause)])
        XCTAssertEqual(describe(paused.give([.objectHeaded(MultipartFixture.object(parts: 2, size: size))])), [
            "persist completed", "finish completed"
        ])
    }

    // MARK: - Pause and resume

    /// A pause stops the running parts' tasks, and drops the copies and the parts whose tasks don't run yet; a resume,
    /// once the tasks have ended, starts each part again with a new attempt, and the bytes counted stay.
    ///
    /// - Given: an upload of three parts: part 1 running with 1 MiB sent, part 2 presigning, part 3 being copied
    /// - When:
    ///    - it is paused; part 3's copy comes back, and part 1's stopped task ends; it is resumed and given three slots
    /// - Then:
    ///    - the pause asks to persist a paused record, stop task 1 and delete part 2's copy, and it shows paused, due
    ///      at 30 s for part 1's stopped task, holding only its slot and wanting none; part 3's dropped copy comes back
    ///      stale and is deleted; part 1's end deletes its copy; the resume asks to persist a waiting record; the slots
    ///      copy parts 1, 2 and 3 as attempt 2; 1 MiB stays counted
    ///
    func testAPauseStopsThePartsAndAResumeStartsThemAgain() {
        var machine = MultipartFixture.machine(parts: 3)
        machine.create()
        machine.run(1)
        machine.give([.progress(MultipartFixture.tag(1), bytes: mebibyte, total: 5 * mebibyte)])
        machine.give([.slotGranted, .partSliced(MultipartFixture.tag(2), MultipartFixture.file(2)), .slotGranted])

        XCTAssertEqual(describe(machine.give([.command(.pause)])), ["persist paused", "stop task 1.1", "remove part-2.1"])
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: mebibyte, totalBytes: 15 * mebibyte, state: .paused))
        XCTAssertEqual(machine.deadline, seconds(30))
        XCTAssertEqual(machine.partSlots, 1)
        XCTAssertFalse(machine.wantsPartSlot)
        XCTAssertEqual(describe(machine.give([.partSliced(MultipartFixture.tag(3), MultipartFixture.file(3))])), ["remove part-3.1"])
        XCTAssertEqual(machine.partSlots, 1)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), .failure(URLError(.cancelled)))])), ["remove part-1.1"])

        XCTAssertEqual(describe(machine.give([.command(.resume)])), ["persist waiting"])
        for part in 1 ... 3 {
            XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice \(part).2"])
        }
        XCTAssertEqual(machine.progress.transferredBytes, mebibyte)
    }

    /// A pause drops a part's copy in flight, as a stop does, so the paused upload holds no slot for it: the copy comes
    /// back stale, deleted if it finished and ignored if it failed, and a resume copies the part again as its next
    /// attempt.
    ///
    /// - Given: an upload of two parts, whose part 1 is being copied
    /// - When:
    ///    - it is paused; then, afresh, the copy comes back while paused; it is resumed before the copy comes back; or
    ///      the copy fails while paused, as for a file that changed
    /// - Then:
    ///    - the pause asks only to persist a paused record; part 1 is pending, no slot is held and none is wanted
    ///    - the copy back while paused is deleted, and after the resume the slot copies part 1 as attempt 2
    ///    - resumed first, the slot copies part 1 as attempt 2; the old copy back then is deleted, and its failure
    ///      changes nothing, leaving attempt 2's copy in flight, which is presigned as it comes back
    ///    - the failure while paused asks for nothing, and the upload stays paused
    ///
    func testAPauseDropsACopyInFlight() {
        let old = MultipartFixture.tag(1)
        var paused = MultipartFixture.machine(parts: 2)
        paused.create()
        paused.give([.slotGranted])

        XCTAssertEqual(describe(paused.give([.command(.pause)])), ["persist paused"])
        XCTAssertEqual(paused.parts[1]?.state, .pending)
        XCTAssertEqual(paused.partSlots, 0)
        XCTAssertFalse(paused.wantsPartSlot)

        var backWhilePaused = paused
        XCTAssertEqual(describe(backWhilePaused.give([.partSliced(old, MultipartFixture.file(1))])), ["remove part-1.1"])
        XCTAssertEqual(describe(backWhilePaused.give([.command(.resume)])), ["persist waiting"])
        XCTAssertEqual(describe(backWhilePaused.give([.slotGranted])), ["slice 1.2"])

        var resumed = paused
        XCTAssertEqual(describe(resumed.give([.command(.resume)])), ["persist waiting"])
        XCTAssertEqual(describe(resumed.give([.slotGranted])), ["slice 1.2"])
        XCTAssertEqual(describe(resumed.give([.partSliced(old, MultipartFixture.file(1))])), ["remove part-1.1"])
        XCTAssertEqual(resumed.parts[1]?.state, .slicing(MultipartFixture.tag(1, 2)))
        XCTAssertEqual(describe(resumed.give([.sliceFailed(old, MultipartUploadMachine.cancelled)])), [])
        XCTAssertEqual(resumed.parts[1]?.state, .slicing(MultipartFixture.tag(1, 2)))
        let copy = MultipartFixture.file(1, 2)
        XCTAssertEqual(describe(resumed.give([.partSliced(MultipartFixture.tag(1, 2), copy)])), ["presign 1.2"])

        var failedWhilePaused = paused
        XCTAssertEqual(describe(failedWhilePaused.give([.sliceFailed(old, UploadSource.Failure.changed)])), [])
        XCTAssertEqual(failedWhilePaused.phase, .paused)
        XCTAssertEqual(failedWhilePaused.progress.state, .paused)
    }

    /// A copy that a pause dropped and that fails leaves its part to the resume instead of failing the paused upload,
    /// whatever the error: the resume's copy checks the file again, and fails the upload if the file is still not as
    /// the upload found it.
    ///
    /// - Given: two uploads of two parts, whose part 1 is being copied, paused
    /// - When:
    ///    - the copies fail, with `EPERM`, as for a file its protection keeps closed while the device is locked, and
    ///      with the file changed; each upload is then resumed and given a slot; the second's new copy fails the same
    ///      way
    /// - Then:
    ///    - each failure asks for nothing: the upload stays paused, and part 1 is pending, holding no slot; the resume
    ///      asks to persist a waiting record, and the slot copies part 1 again as attempt 2; the second's failure while
    ///      uploading persists a failed record, aborts `mpu-1` and finishes with `.localFile`
    ///
    func testACopyThatFailsWhilePausedLeavesItsPartToTheResume() {
        var paused = MultipartFixture.machine(parts: 2)
        paused.create()
        paused.give([.slotGranted, .command(.pause)])
        var locked = paused
        var changed = paused

        XCTAssertEqual(describe(locked.give([.sliceFailed(MultipartFixture.tag(1), POSIXError(.EPERM))])), [])
        XCTAssertEqual(describe(changed.give([.sliceFailed(MultipartFixture.tag(1), UploadSource.Failure.changed)])), [])
        for (name, machine) in [("locked", locked), ("changed", changed)] {
            XCTAssertEqual(machine.phase, .paused, name)
            XCTAssertEqual(machine.parts[1]?.state, .pending, name)
            XCTAssertEqual(machine.partSlots, 0, name)
        }
        XCTAssertEqual(describe(locked.give([.command(.resume)])), ["persist waiting"])
        XCTAssertEqual(describe(locked.give([.slotGranted])), ["slice 1.2"])
        changed.give([.command(.resume), .slotGranted])

        let failed = changed.give([.sliceFailed(MultipartFixture.tag(1, 2), UploadSource.Failure.changed)])

        XCTAssertEqual(describe(failed), ["persist failed", "abort mpu-1", "finish localFile"])
    }

    /// A part whose stopped task outlives a resume stays stopped, holding its slot, until its task reports its end or
    /// its 30 s run out (T6): a 200 still counts, and a failure, the 30 s, or a resume after them start the part again.
    ///
    /// - Given: an upload of two parts, whose part 1 ran and was paused at 0 s, its task not yet ended
    /// - When:
    ///    - afresh, it is resumed at 0 s, then the task reports a 200, or a cancel, or the upload is due at 30 s; and it
    ///      is resumed at 31 s
    /// - Then:
    ///    - the resume at 0 s asks to persist a waiting record, and part 1 is still stopped, holding its slot, with part
    ///      2 next to start and a deadline of 30 s; the 200 persists part 1 and deletes its copy; the cancel, the `.due`
    ///      and the resume at 31 s, which also persists a waiting record, delete the copy, leaving part 1 next to start,
    ///      no slot held and no deadline
    ///
    func testAStopThatOutlivesAResumeEndsWithItsTaskOrAt30Seconds() {
        var paused = MultipartFixture.machine(parts: 2)
        paused.create()
        paused.run(1)
        paused.give([.command(.pause)])

        var resumed = paused
        XCTAssertEqual(describe(resumed.give([.command(.resume)])), ["persist waiting"])
        XCTAssertEqual(resumed.parts[1]?.state, .stopping(MultipartFixture.tag(1), file: MultipartFixture.file(1), until: seconds(30)))
        XCTAssertEqual(resumed.partSlots, 1)
        XCTAssertEqual(resumed.parts.firstPending, 2)
        XCTAssertEqual(resumed.deadline, seconds(30))

        var reported = resumed
        XCTAssertEqual(describe(reported.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))])), [
            "persist part 1", "remove part-1.1"
        ])
        XCTAssertEqual(reported.parts[1]?.state, .uploaded(eTag: "\"etag-1\""))

        var cancelled = resumed
        XCTAssertEqual(describe(cancelled.give([.completed(MultipartFixture.tag(1), .failure(URLError(.cancelled)))])), ["remove part-1.1"])
        var due = resumed
        XCTAssertEqual(describe(due.give([.due], at: 30)), ["remove part-1.1"])
        var late = paused
        XCTAssertEqual(describe(late.give([.command(.resume)], at: 31)), ["persist waiting", "remove part-1.1"])
        for (name, machine) in [("cancelled", cancelled), ("due", due), ("late", late)] {
            XCTAssertEqual(machine.parts[1]?.state, .pending, name)
            XCTAssertEqual(machine.parts.firstPending, 1, name)
            XCTAssertEqual(machine.partSlots, 0, name)
            XCTAssertNil(machine.deadline, name)
        }
    }

    /// A paused upload takes a stopped task that doesn't report its end as ended once its 30 s run out, as an uploading
    /// or aborting one does (T6), so the part's slot isn't held for as long as the pause lasts.
    ///
    /// - Given: an upload of two parts, part 1 running, paused at 0 s
    /// - When:
    ///    - it is due at 30 s, its stopped task not having reported its end; it is resumed and given a slot
    /// - Then:
    ///    - paused, its deadline is 30 s and it holds part 1's slot; at 30 s it deletes part 1's copy, holds no slot,
    ///      has no deadline and stays paused; the resume's slot copies part 1 again, as attempt 2
    ///
    func testAPausedUploadTakesAStopAsEndedAt30Seconds() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.give([.command(.pause)])
        XCTAssertEqual(machine.deadline, seconds(30))
        XCTAssertEqual(machine.partSlots, 1)

        XCTAssertEqual(describe(machine.give([.due], at: 30)), ["remove part-1.1"])
        XCTAssertEqual(machine.parts[1]?.state, .pending)
        XCTAssertEqual(machine.partSlots, 0)
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(machine.phase, .paused)
        XCTAssertEqual(describe(machine.give([.command(.resume)], at: 31)), ["persist waiting"])
        XCTAssertEqual(describe(machine.give([.slotGranted], at: 31)), ["slice 1.2"])
    }

    /// A part whose task finished before a pause could stop it keeps the ETag S3 gave it, and isn't sent again.
    ///
    /// - Given: an upload of two parts, both running
    /// - When:
    ///    - it is paused; part 1's stopped task reports a 200, and part 2's a cancel; it is resumed, and given two slots
    /// - Then:
    ///    - part 1's report persists its record and deletes its copy; part 2's deletes its copy; the first slot copies
    ///      part 2 again, and the second asks for nothing
    ///
    func testAStoppedPartThatFinishedFirstKeepsItsETag() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.run(2)
        machine.give([.command(.pause)])

        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))])), ["persist part 1", "remove part-1.1"])
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))])), ["remove part-2.1"])
        XCTAssertEqual(machine.parts[1]?.state, .uploaded(eTag: "\"etag-1\""))
        machine.give([.command(.resume)])

        XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice 2.2"])
        XCTAssertEqual(describe(machine.give([.slotGranted])), [])
    }

    /// A paused upload whose last running part's task had finished first completes: S3 has every part, so only the
    /// Complete is left, which a pause can't stop (T7).
    ///
    /// - Given: an upload of two parts, part 1 uploaded and part 2 running
    /// - When:
    ///    - it is paused, then part 2's stopped task reports a 200, then it is paused and resumed
    /// - Then:
    ///    - the report asks to persist part 2's record, delete its copy and complete parts 1 and 2; the upload is
    ///      completing, in progress, and the pause and the resume each ask for nothing and leave it completing
    ///
    func testAPausedUploadCompletesOnceS3HasEveryPart() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))])
        machine.run(2)
        XCTAssertEqual(describe(machine.give([.command(.pause)])), ["persist paused", "stop task 2.1"])

        let actions = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])

        XCTAssertEqual(describe(actions), ["persist part 2", "remove part-2.1", "complete 1,2"])
        XCTAssertEqual(machine.phase, .completing(cancelRequested: false))
        XCTAssertEqual(machine.progress.state, .inProgress)
        for command in [TransferCommand.pause, .resume] {
            XCTAssertEqual(describe(machine.give([.command(command)])), [], "\(command)")
            XCTAssertEqual(machine.phase, .completing(cancelRequested: false), "\(command)")
        }
    }

    // MARK: - The watchdog

    /// The stall watchdog is armed only while a part's task runs: from its first progress report and on each later
    /// one, gone between parts and while paused; its window's end is a stall, which fails the upload and aborts it.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout, each part's task sending a byte as it starts
    /// - When:
    ///    - part 1 runs from 0 s, reports progress at 10 s, and S3 takes it at 20 s; part 2 runs from 30 s; the upload is
    ///      paused at 40 s, part 2's task ends at 41 s, and it is resumed at 50 s; part 2 runs again from 60 s; it is
    ///      due at 110 s and 120 s; then part 2's stopped task ends
    /// - Then:
    ///    - there is no deadline until part 1 runs; then 50 s, then 60 s; none once S3 has part 1, then 80 s; while
    ///      paused, the watchdog's none, leaving part 2's stop bound, 70 s; none before part 2 runs again; then 110 s;
    ///      at 110 s the window opens until 120 s; at 120 s the upload fails: it persists a failed record and stops
    ///      task 2.2; its end aborts `mpu-1` and finishes with `.transfer`, reason `.stall`, naming 60 seconds
    ///
    func testTheWatchdogIsArmedOnlyWhileAPartRuns() throws {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.give([.slotGranted, .partSliced(MultipartFixture.tag(1), MultipartFixture.file(1)), .presigned(MultipartFixture.tag(1), MultipartFixture.url(1))])
        XCTAssertNil(machine.deadline)
        machine.give([.taskCreated(MultipartFixture.tag(1)), .progress(MultipartFixture.tag(1), bytes: 1, total: nil)], at: 0)
        XCTAssertEqual(machine.deadline, seconds(50))
        machine.give([.progress(MultipartFixture.tag(1), bytes: mebibyte, total: nil)], at: 10)
        XCTAssertEqual(machine.deadline, seconds(60))
        machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))], at: 20)
        XCTAssertNil(machine.deadline)
        machine.runSending(2, at: 30)
        XCTAssertEqual(machine.deadline, seconds(80))

        machine.give([.command(.pause)], at: 40)
        XCTAssertNil(machine.watchdog?.deadline)
        XCTAssertEqual(machine.deadline, seconds(70))
        machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))], at: 41)
        machine.give([.command(.resume)], at: 50)
        XCTAssertNil(machine.deadline)
        machine.runSending(2, attempt: 2, at: 60)
        XCTAssertEqual(machine.deadline, seconds(110))

        XCTAssertEqual(describe(machine.give([.due], at: 110)), [])
        XCTAssertEqual(machine.deadline, seconds(120))
        XCTAssertEqual(describe(machine.give([.due], at: 120)), ["persist failed", "stop task 2.2"])
        let ended = machine.give([.completed(MultipartFixture.tag(2, 2), .failure(URLError(.cancelled)))], at: 121)

        XCTAssertEqual(describe(ended), ["remove part-2.2", "persist failed", "abort mpu-1", "finish transfer"])
        let error = try XCTUnwrap(finishedError(ended))
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(error.errorDescription, "The upload made no progress for 60 seconds, so it was stopped.")
    }

    /// The watchdog is disarmed when the only running part's attempt fails, while the part waits out its backoff or
    /// its URL is presigned again, so no stall is found while no task runs.
    ///
    /// - Given: an upload of two parts with a 60 s stall timeout, whose part 1 runs from 0 s, each of its tasks
    ///   sending a byte as it starts
    /// - When:
    ///    - part 1 gets a 503 at 10 s, and is due at 10.25 s; its next attempt runs from 20 s and gets S3's 403 "Request
    ///      has expired" at 30 s; the new URL's task runs from 40 s
    /// - Then:
    ///    - the 503 disarms the watchdog, leaving the backoff's end, 10.25 s, then no deadline; the next attempt arms it
    ///      until 70 s, the expired URL disarms it, and the new task arms it until 90 s
    ///
    func testTheWatchdogIsDisarmedWhileTheOnlyPartWaitsToRetry() {
        var machine = MultipartFixture.machine(parts: 2, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.runSending(1)
        XCTAssertEqual(machine.deadline, seconds(50))

        machine.give([.completed(MultipartFixture.tag(1), uploadFailed(503, code: "SlowDown", message: "Slow down."))], at: 10)
        XCTAssertNil(machine.watchdog?.deadline)
        XCTAssertEqual(machine.deadline, seconds(10.25))
        machine.give([.due], at: 10.25)
        XCTAssertNil(machine.deadline)

        machine.runSending(1, attempt: 2, at: 20)
        XCTAssertEqual(machine.deadline, seconds(70))
        let expired = uploadFailed(403, code: "AccessDenied", message: "Request has expired")
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(1, 2), expired)], at: 30)), ["presign 1.3"])
        XCTAssertNil(machine.deadline)
        machine.give([.presigned(MultipartFixture.tag(1, 3), MultipartFixture.url(1)), .taskCreated(MultipartFixture.tag(1, 3))], at: 40)
        machine.give([.progress(MultipartFixture.tag(1, 3), bytes: 1, total: nil)], at: 40)
        XCTAssertEqual(machine.deadline, seconds(90))
    }

    /// The watchdog stops once every running part's task has sent its whole body, as a single PUT's does: URLSession's
    /// request timeout then bounds the wait for S3's responses. A part still sending keeps it armed, and a report below
    /// a part's size, as for a body sent again, arms it again.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout, whose parts 1 and 2 run from 0 s, each part's task
    ///   sending a byte as it starts
    /// - When:
    ///    - part 1 reports its whole 5 MiB at 10 s, and part 2 1 MiB at 20 s and its whole 5 MiB at 30 s; it is due at
    ///      200 s; S3 takes part 1 at 210 s; part 2 reports 2 MiB at 220 s, then its whole body again at 230 s; S3 takes
    ///      part 2 at 240 s, and part 3 runs from 250 s
    /// - Then:
    ///    - part 1's whole body arms the watchdog until 60 s, since part 2 still sends; part 2's 1 MiB arms it until
    ///      70 s, and its whole body disarms it; nothing is asked at 200 s; S3 taking part 1 leaves it disarmed, though
    ///      part 2's task runs; part 2's 2 MiB arms it until 270 s, and its whole body disarms it again; part 3's task
    ///      arms it until 300 s
    ///
    func testTheWatchdogStopsOnceEveryRunningPartsBodyIsSent() {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.runSending(1)
        machine.runSending(2)
        let size = MultipartFixture.partSize

        machine.give([.progress(MultipartFixture.tag(1), bytes: size, total: size)], at: 10)
        XCTAssertEqual(machine.deadline, seconds(60))
        machine.give([.progress(MultipartFixture.tag(2), bytes: mebibyte, total: size)], at: 20)
        XCTAssertEqual(machine.deadline, seconds(70))
        machine.give([.progress(MultipartFixture.tag(2), bytes: size, total: size)], at: 30)
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(describe(machine.give([.due], at: 200)), [])
        let uploaded = machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))], at: 210)
        XCTAssertEqual(describe(uploaded), ["persist part 1", "remove part-1.1"])
        XCTAssertNil(machine.deadline)

        machine.give([.progress(MultipartFixture.tag(2), bytes: 2 * mebibyte, total: size)], at: 220)
        XCTAssertEqual(machine.deadline, seconds(270))
        machine.give([.progress(MultipartFixture.tag(2), bytes: size, total: size)], at: 230)
        XCTAssertNil(machine.deadline)
        machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))], at: 240)
        machine.runSending(3, at: 250)
        XCTAssertEqual(machine.deadline, seconds(300))
    }

    /// A part's task is watched from its first progress report, not from when it is made: URLSession may hold it back,
    /// past its connections per host, in a background session's deferral or until the device is online, and that isn't
    /// a stall. Only a part partway through its body keeps the watchdog armed.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout
    /// - When:
    ///    - parts 1 and 2 run from 0 s and send nothing; it is due at 50 s and 60 s; part 2 reports no bytes at 70 s;
    ///      part 1 reports 1 MiB at 80 s and its whole body at 90 s, and S3 takes it at 100 s
    /// - Then:
    ///    - there is no deadline, nothing is asked at 50 s or 60 s, and it is still uploading; part 2's report of no
    ///      bytes leaves no deadline; part 1's 1 MiB arms the watchdog until 130 s, and its whole body disarms it,
    ///      though part 2's task runs; S3 taking part 1 leaves it disarmed
    ///
    func testAPartsTaskWithNoProgressLeavesNoStallDeadline() {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.run(1)
        machine.run(2)
        let size = MultipartFixture.partSize
        XCTAssertNil(machine.deadline)

        XCTAssertEqual(describe(machine.give([.due], at: 50)), [])
        XCTAssertEqual(describe(machine.give([.due], at: 60)), [])
        XCTAssertEqual(machine.phase, .uploading)
        machine.give([.progress(MultipartFixture.tag(2), bytes: 0, total: size)], at: 70)
        XCTAssertNil(machine.deadline)

        machine.give([.progress(MultipartFixture.tag(1), bytes: mebibyte, total: size)], at: 80)
        XCTAssertEqual(machine.deadline, seconds(130))
        machine.give([.progress(MultipartFixture.tag(1), bytes: size, total: size)], at: 90)
        XCTAssertNil(machine.deadline)
        let uploaded = machine.give([.completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1))], at: 100)
        XCTAssertEqual(describe(uploaded), ["persist part 1", "remove part-1.1"])
        XCTAssertNil(machine.deadline)
    }

    /// A part that has sent bytes and then sends none for the stall timeout stalls the upload, though another part's
    /// task, which URLSession holds back, runs: that task doesn't put the stall off.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout, whose part 1 runs from 0 s
    /// - When:
    ///    - part 1 reports 1 MiB at 10 s, then nothing; part 2 runs from 20 s and sends nothing; it is due at 60 s and
    ///      70 s; then the stopped tasks end
    /// - Then:
    ///    - part 1's report arms the watchdog until 60 s, and part 2's task leaves it there; at 60 s the window opens
    ///      until 70 s; at 70 s the upload fails: it persists a failed record and stops tasks 1.1 and 2.1; the last
    ///      one's end aborts `mpu-1` and finishes with `.transfer`, reason `.stall`, naming 60 seconds
    ///
    func testAPartThatSentBytesAndThenStopsStillStalls() throws {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.run(1)
        machine.give([.progress(MultipartFixture.tag(1), bytes: mebibyte, total: MultipartFixture.partSize)], at: 10)
        XCTAssertEqual(machine.deadline, seconds(60))
        machine.run(2, at: 20)
        XCTAssertEqual(machine.deadline, seconds(60))

        XCTAssertEqual(describe(machine.give([.due], at: 60)), [])
        XCTAssertEqual(machine.deadline, seconds(70))
        XCTAssertEqual(describe(machine.give([.due], at: 70)), ["persist failed", "stop task 1.1", "stop task 2.1"])
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))], at: 71)), ["remove part-2.1"])
        let ended = machine.give([.completed(MultipartFixture.tag(1), .failure(URLError(.cancelled)))], at: 72)

        XCTAssertEqual(describe(ended), ["remove part-1.1", "persist failed", "abort mpu-1", "finish transfer"])
        let error = try XCTUnwrap(finishedError(ended))
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(error.errorDescription, "The upload made no progress for 60 seconds, so it was stopped.")
    }

    /// While parts run, the deadline is the earliest of the watchdog's and the parts' own: a part's failure leaves the
    /// watchdog armed for the others, and a part's completion starts its interval again.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout, all running from 0 s, each part's task sending a
    ///   byte as it starts
    /// - When:
    ///    - part 1 gets a 503 at 1 s and part 2 at 1.1 s; each is due at its backoff's end, and both run again from
    ///      10 s; S3 takes part 3 at 20 s
    /// - Then:
    ///    - with both backing off, the deadline is part 1's backoff's end, 1.25 s, then part 2's, 1.35 s, then the
    ///      watchdog's, still 50 s; the parts running again arm it until 60 s, and part 3's completion until 70 s
    ///
    func testTheDeadlineIsTheEarliestOfTheWatchdogsAndTheBackoffs() {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        for part in 1 ... 3 {
            machine.runSending(part)
        }
        let slowDown = uploadFailed(503, code: "SlowDown", message: "Slow down.")

        machine.give([.completed(MultipartFixture.tag(1), slowDown)], at: 1)
        machine.give([.completed(MultipartFixture.tag(2), slowDown)], at: 1.1)
        XCTAssertEqual(machine.deadline, seconds(1.25))
        machine.give([.due], at: 1.25)
        XCTAssertEqual(machine.deadline, seconds(1.35))
        machine.give([.due], at: 1.35)
        XCTAssertEqual(machine.deadline, seconds(50))

        machine.runSending(1, attempt: 2, at: 10)
        machine.runSending(2, attempt: 2, at: 10)
        XCTAssertEqual(machine.deadline, seconds(60))
        machine.give([.completed(MultipartFixture.tag(3), MultipartFixture.uploaded(3))], at: 20)
        XCTAssertEqual(machine.deadline, seconds(70))
    }

    /// The retry deadline, which a `handleBackgroundEvents` call waits for, is the end of a backoff after which a
    /// request is sent again, a part's or the Complete's: never the watchdog's deadline, nor a stopped task's bound.
    ///
    /// - Given: an upload of three parts with a 60 s stall timeout, whose parts 1 to 3 run from 0 s, each part's task
    ///   sending a byte as it starts, and an upload of two parts, completing
    /// - When:
    ///    - part 2 gets S3's 503 `SlowDown` at 1 s, and part 1 at 2 s; the upload is paused at 2 s, which stops part
    ///      3's task until 32 s, and resumed at 2 s; the other upload's Complete fails with
    ///      `NSURLErrorNotConnectedToInternet` at 0 s, and the upload is due at the backoff's end
    /// - Then:
    ///    - while all three run, the deadline is the watchdog's, 50 s, and there is no retry deadline; after part 2's
    ///      503 it is part 2's backoff's end, 1.25 s, which stays the earliest after part 1's, whose backoff ends at
    ///      2.25 s; there is none while paused, nor once resumed, when the deadline is part 3's stop bound, 32 s; the
    ///      other's is its Complete's backoff's end, 0.375 s, its deadline too, and there is none once it is sent again
    ///
    func testTheRetryDeadlineIsAPartsOrTheCompletesBackoff() {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 60))
        machine.create()
        machine.runSending(1)
        machine.runSending(2)
        machine.runSending(3)
        XCTAssertEqual(machine.deadline, seconds(50))
        XCTAssertNil(machine.retryDeadline)
        let slowDown = uploadFailed(503, code: "SlowDown", message: "Slow down.")

        machine.give([.completed(MultipartFixture.tag(2), slowDown)], at: 1)
        XCTAssertEqual(machine.retryDeadline, seconds(1.25))
        machine.give([.completed(MultipartFixture.tag(1), slowDown)], at: 2)
        XCTAssertEqual(machine.retryDeadline, seconds(1.25))
        XCTAssertEqual(machine.parts[1]?.state.retryDeadline, seconds(2.25))
        machine.give([.command(.pause)], at: 2)
        XCTAssertNil(machine.retryDeadline)
        machine.give([.command(.resume)], at: 2)

        XCTAssertEqual(machine.deadline, seconds(32))
        XCTAssertNil(machine.retryDeadline)

        var completing = MultipartFixture.machine(parts: 2)
        completing.create()
        completing.uploadEveryPart()
        XCTAssertNil(completing.retryDeadline)
        let offline = S3ErrorMapper.map(URLError(.notConnectedToInternet), action: completeAction)
        XCTAssertEqual(describe(completing.give([.completeFailed(offline)])), [])
        XCTAssertEqual(completing.deadline, seconds(0.375))
        XCTAssertEqual(completing.retryDeadline, seconds(0.375))
        XCTAssertEqual(describe(completing.give([.due], at: 0.375)), ["complete 1,2"])
        XCTAssertNil(completing.retryDeadline)
    }

    /// A stall that comes as a stopped task's 30 s run out takes that task as ended too (T6), so the abort waits only
    /// for the stall's own stop, and its deadline is later than the `.due`.
    ///
    /// - Given: an upload of three parts with a 20 s stall timeout, whose part 1 ran and was paused and resumed at 0 s,
    ///   its task not yet ended, and whose part 2 runs from 10 s, each part's task sending a byte as it starts
    /// - When:
    ///    - it is due at 20 s and at 30 s
    /// - Then:
    ///    - at 20 s the window opens, until 30 s; at 30 s the upload stalls: it deletes part 1's copy, persists a failed
    ///      record and stops task 2.1, and is aborting, with part 1 pending and task 2.1's bound, 60 s, as its deadline
    ///
    func testAStallAlsoEndsAStopWhoseTimeIsUp() {
        var machine = MultipartFixture.machine(parts: 3, watchdog: StallWatchdog(timeout: 20))
        machine.create()
        machine.runSending(1)
        machine.give([.command(.pause), .command(.resume)])
        machine.runSending(2, at: 10)
        XCTAssertEqual(machine.deadline, seconds(20))

        XCTAssertEqual(describe(machine.give([.due], at: 20)), [])
        XCTAssertEqual(machine.deadline, seconds(30))
        let stalled = machine.give([.due], at: 30)

        XCTAssertEqual(describe(stalled), ["remove part-1.1", "persist failed", "stop task 2.1"])
        XCTAssertNil(finishedError(stalled))
        XCTAssertEqual(machine.phase, .aborting(awaitingCreate: false))
        XCTAssertEqual(machine.parts[1]?.state, .pending)
        XCTAssertEqual(machine.deadline, seconds(60))
    }

    // MARK: - Progress

    /// Progress counts the bytes of the parts S3 has and those the running parts have sent, and never decreases (T9),
    /// as V2's parts did: four parts each half sent are half the upload.
    ///
    /// - Given: an upload of four parts of 5 MiB, all running
    /// - When:
    ///    - each reports 2.5 MiB; part 1 gets a 503, and its retry reports 1 MiB; S3 takes part 2
    /// - Then:
    ///    - with each half sent, it shows 10 of 20 MiB, in progress, half done, with no part pending, four slots held
    ///      and none uploaded; the 503 and the retry's 1 MiB leave 10 MiB; part 2's completion makes it 11 MiB
    ///
    func testProgressCountsEveryPartsBytesAndNeverDecreases() throws {
        var machine = MultipartFixture.machine(parts: 4)
        machine.create()
        for part in 1 ... 4 {
            machine.run(part)
        }
        for part in 1 ... 4 {
            machine.give([.progress(MultipartFixture.tag(part), bytes: 5 * mebibyte / 2, total: 5 * mebibyte)])
        }

        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 10 * mebibyte, totalBytes: 20 * mebibyte, state: .inProgress))
        XCTAssertEqual(machine.progress.fractionCompleted, 0.5)
        XCTAssertNil(machine.parts.firstPending)
        XCTAssertEqual(machine.partSlots, 4)
        XCTAssertEqual(machine.parts.uploadedCount, 0)

        machine.give([.completed(MultipartFixture.tag(1), uploadFailed(503, code: "SlowDown", message: "Slow down."))])
        XCTAssertEqual(machine.progress.transferredBytes, 10 * mebibyte)
        machine.give([.due], at: 0.25)
        machine.run(1, attempt: 2, at: 0.25)
        machine.give([.progress(MultipartFixture.tag(1, 2), bytes: mebibyte, total: 5 * mebibyte)], at: 0.25)
        XCTAssertEqual(machine.progress.transferredBytes, 10 * mebibyte)

        machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))], at: 0.25)
        XCTAssertEqual(machine.progress.transferredBytes, 11 * mebibyte)
    }

    /// A part's progress counts at most its size, and never less than its task reported before.
    ///
    /// - Given: an upload of two parts of 5 MiB, both running
    /// - When:
    ///    - part 1 reports 3 MiB, then 1 MiB; part 2 reports 1 MiB, then 6 MiB
    /// - Then:
    ///    - it shows 3 MiB, still 3 MiB, 4 MiB, then 8 MiB, of 10 MiB
    ///
    func testAPartsProgressIsCountedWithinItsSize() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.run(2)

        let reports = [(1, 3 * mebibyte, 3 * mebibyte), (1, mebibyte, 3 * mebibyte), (2, mebibyte, 4 * mebibyte), (2, 6 * mebibyte, 8 * mebibyte)]
        for (part, bytes, shown) in reports {
            machine.give([.progress(MultipartFixture.tag(part), bytes: bytes, total: 5 * mebibyte)])
            XCTAssertEqual(machine.progress.transferredBytes, shown, "part \(part) at \(bytes)")
        }
        XCTAssertEqual(machine.progress.totalBytes, 10 * mebibyte)
    }

    // MARK: - Stale events and slots

    /// Events of a part's earlier attempt change nothing (T5), each given while the part's next attempt is in the
    /// state that handles its kind; only a late copy's file is deleted.
    ///
    /// - Given: an upload whose part 1 got a 503, and whose attempt 2 is then copied, presigned, made, run, and stopped
    ///   by a pause and a resume
    /// - When:
    ///    - attempt 1's copy and copy failure come while attempt 2 is copied; its URL and presign failure while it is
    ///      presigned; its task and task failure while it is made; its progress and completions while it runs; and its
    ///      completions again while it is stopped; then a copy for a part the upload hasn't
    /// - Then:
    ///    - each copy asks to delete its file; nothing else asks for anything, and none changes part 1's state or the
    ///      snapshot
    ///
    func testEventsOfAnEarlierAttemptAreIgnored() {
        var machine = MultipartFixture.machine(parts: 2)
        machine.create()
        machine.run(1)
        machine.give([.completed(MultipartFixture.tag(1), uploadFailed(503, code: "SlowDown", message: "Slow down."))])
        machine.give([.due, .slotGranted], at: 0.25)
        let stale = MultipartFixture.tag(1)
        let next = MultipartFixture.tag(1, 2)
        let ends: [Result<TaskResponse, any Error>] = [MultipartFixture.uploaded(1), .failure(URLError(.cancelled))]

        /// Gives each of `events` at 0.25 s, and checks that it asks for `expected` and changes nothing else.
        func assertIgnored(_ events: [Machine.Event], asking expected: [String] = [], line: UInt = #line) {
            for event in events {
                let state = machine.parts[1]?.state
                let snapshot = machine.progress
                XCTAssertEqual(describe(machine.give([event], at: 0.25)), expected, "\(event)", line: line)
                XCTAssertEqual(machine.parts[1]?.state, state, "\(event)", line: line)
                XCTAssertEqual(machine.progress, snapshot, "\(event)", line: line)
            }
        }

        XCTAssertEqual(machine.parts[1]?.state, .slicing(next))
        assertIgnored([.partSliced(stale, MultipartFixture.file(1))], asking: ["remove part-1.1"])
        assertIgnored([.sliceFailed(stale, FixtureError())])

        machine.give([.partSliced(next, MultipartFixture.file(1, 2))], at: 0.25)
        XCTAssertEqual(machine.parts[1]?.state, .presigning(next, file: MultipartFixture.file(1, 2)))
        assertIgnored([.presigned(stale, MultipartFixture.url(1)), .presignFailed(stale, FixtureError())])

        machine.give([.presigned(next, MultipartFixture.url(1))], at: 0.25)
        XCTAssertEqual(machine.parts[1]?.state, .starting(next, file: MultipartFixture.file(1, 2)))
        assertIgnored([.taskCreated(stale), .taskFailed(stale, FixtureError())])

        machine.give([.taskCreated(next)], at: 0.25)
        XCTAssertEqual(machine.parts[1]?.state, .running(next, file: MultipartFixture.file(1, 2), sent: 0))
        assertIgnored([.progress(stale, bytes: mebibyte, total: nil)] + ends.map { .completed(stale, $0) })

        machine.give([.command(.pause), .command(.resume)], at: 0.25)
        XCTAssertEqual(machine.parts[1]?.state, .stopping(next, file: MultipartFixture.file(1, 2), until: seconds(30.25)))
        assertIgnored(ends.map { .completed(stale, $0) })
        assertIgnored([.partSliced(MultipartFixture.tag(7), MultipartFixture.file(7))], asking: ["remove part-7.1"])
    }

    /// A slot given to an upload that wants one always starts a part, which holds it, so the coordinator's count stays
    /// right; one given to an upload that wants none changes nothing.
    ///
    /// - Given: an upload of five parts, created
    /// - When:
    ///    - it is given a slot while it wants one, then one more
    /// - Then:
    ///    - each of the first five copies the next part and adds a held slot; then it wants none, and the last changes
    ///      nothing
    ///
    func testASlotAnUploadWantsAlwaysStartsAPart() {
        var machine = MultipartFixture.machine(parts: 5)
        machine.create()

        var granted = 0
        while machine.wantsPartSlot, granted < 10 {
            let held = machine.partSlots
            XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice \(granted + 1).1"])
            XCTAssertEqual(machine.partSlots, held + 1)
            granted += 1
        }

        XCTAssertEqual(granted, 5)
        XCTAssertEqual(describe(machine.give([.slotGranted])), [])
        XCTAssertEqual(machine.partSlots, 5)
    }

    // MARK: - The records

    /// Its records hold what a relaunch needs: the key, the local file with its size, modification date and inode
    /// number, the content type, the metadata, the encryption, acceleration and the part size, and S3's upload ID once
    /// created; each part's record has its number, size and ETag, and the completed record the object's ETag and version
    /// ID.
    ///
    /// - Given: an upload of a 5 MiB part and a 1 MiB one, from a file with inode number 42, as `video/quicktime` with
    ///   `camera: X100`, SSE-KMS with a key, accelerated
    /// - When:
    ///    - its key resolves, the upload is created, it is paused and resumed, S3 takes both parts, and the Complete
    ///      returns
    /// - Then:
    ///    - it persists waiting, waiting, paused, waiting and completed records, all `uploadFile`s with those fields, the
    ///      first without an upload ID and the rest with `mpu-1`, and the last with the object's ETag and version ID;
    ///      the parts' records are 5 MiB and 1 MiB, with their ETags
    ///
    func testItsRecordsHoldWhatARelaunchNeeds() throws {
        var machine = MultipartFixture.machine(
            parts: 2,
            lastPart: mebibyte,
            metadata: ["camera": "X100"],
            accelerate: true,
            encryption: .awsKMS(keyID: "key-1")
        )
        var actions = machine.give([.start, .resolved(key: MultipartFixture.key)])
        actions += machine.give([.created(key: MultipartFixture.key, uploadId: MultipartFixture.uploadId)])
        actions += machine.give([.command(.pause)])
        actions += machine.give([.command(.resume)])
        for part in 1 ... 2 {
            machine.run(part)
            actions += machine.give([.completed(MultipartFixture.tag(part), MultipartFixture.uploaded(part))])
        }
        actions += machine.give([.uploadCompleted(eTag: "\"etag-object-2\"", versionID: "version-1")])

        let saved = records(actions)
        XCTAssertEqual(saved.map(\.state), [.waiting, .waiting, .paused, .waiting, .completed])
        for record in saved {
            XCTAssertEqual(record.id, MultipartFixture.id)
            XCTAssertEqual(record.kind, .uploadFile)
            XCTAssertEqual(record.key, MultipartFixture.key)
            XCTAssertEqual(record.source, MultipartFixture.local)
            XCTAssertEqual(record.size, 6 * mebibyte)
            XCTAssertEqual(record.sourceModificationDate, Date(timeIntervalSinceReferenceDate: 7))
            XCTAssertEqual(record.sourceInode, 42)
            XCTAssertEqual(record.contentType, "video/quicktime")
            XCTAssertEqual(record.metadata, ["camera": "X100"])
            XCTAssertEqual(record.serverSideEncryption, .awsKMS(keyID: "key-1"))
            XCTAssertTrue(record.useAccelerateEndpoint)
            XCTAssertEqual(record.partSize, 5 * mebibyte)
            XCTAssertNil(record.destination)
            XCTAssertNil(record.lastError)
        }
        XCTAssertEqual(saved.map(\.uploadId), [nil, "mpu-1", "mpu-1", "mpu-1", "mpu-1"])
        XCTAssertEqual(saved.last?.eTag, "\"etag-object-2\"")
        XCTAssertEqual(saved.last?.versionID, "version-1")

        let parts = actions.compactMap { action -> PartRecord? in
            guard case .persistPart(let part) = action else {
                return nil
            }
            return part
        }
        XCTAssertEqual(parts, [
            PartRecord(transferID: MultipartFixture.id, number: 1, size: 5 * mebibyte, eTag: "\"etag-1\""),
            PartRecord(transferID: MultipartFixture.id, number: 2, size: mebibyte, eTag: "\"etag-2\"")
        ])
    }

    // MARK: - Helpers

    /// The action phrase the Complete's effect maps its errors with.
    private let completeAction = "complete the multipart upload"

    /// The context at `now` on the clock, in nanoseconds, with a jitter of one half.
    private func context(at now: UInt64) -> TransferMachineContext {
        TransferMachineContext(now: now, date: Date(timeIntervalSinceReferenceDate: 0), retryPolicy: RetryPolicy(random: { 0.5 }))
    }
}
