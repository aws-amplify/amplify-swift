//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The multipart upload machine rebuilt from what an earlier launch saved: the fixture's upload of a 15 MiB file in
/// three 5 MiB parts, as upload `mpu-1` unless told otherwise, its link to the earlier launch's tasks, its check against
/// S3's parts, and the HeadObject that tells whether an upload S3 no longer has completed.
final class MultipartUploadMachineReattachTests: XCTestCase {
    private typealias Machine = MultipartUploadMachine

    private let partSize = MultipartFixture.partSize

    // MARK: - The rebuild

    /// The rebuilt machine starts from its record: the stored parts of the plan's sizes count as S3's, and a record
    /// whose part size gives another plan isn't one to go on from.
    ///
    /// - Given: records of the upload with part 1 stored, with part 2 stored at another size than the plan's, and one
    ///   with a part size the plan wouldn't keep
    /// - When:
    ///    - each is rebuilt
    /// - Then:
    ///    - the first waits for its tasks, with part 1 uploaded, its bytes counted, and parts 2 and 3 pending; the last
    ///      is `nil`
    ///
    func testTheRebuiltMachineStartsFromItsRecord() {
        let machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), PartRecord(transferID: MultipartFixture.id, number: 2, size: 10, eTag: "\"etag-2\"")])

        XCTAssertEqual(machine.phase.name, "reattaching")
        XCTAssertEqual((1 ... 3).map { machine.parts[$0]?.state }, [.uploaded(eTag: "\"etag-1\""), .pending, .pending])
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: partSize, totalBytes: 3 * partSize, state: .waiting))
        XCTAssertNil(rebuiltMachine(partSize: 4 * 1_024 * 1_024))
    }

    // MARK: - The link

    /// With no upload ID, the earlier launch was creating the upload: it creates it again, or, paused, stays paused.
    ///
    /// - Given: an upload saved in progress with no upload ID, and one saved paused with none
    /// - When:
    ///    - each is linked, with no task
    /// - Then:
    ///    - the first sends CreateMultipartUpload and is creating; the second asks for nothing and is paused
    ///
    func testWithNoUploadIDTheLinkCreatesTheUploadAgainUnlessPaused() {
        var running = rebuilt(uploadId: nil)
        var paused = rebuilt(state: .paused, uploadId: nil)

        XCTAssertEqual(describe(running.give([linked([])])), ["create"])
        XCTAssertEqual(running.phase.name, "creating")
        XCTAssertEqual(describe(paused.give([linked([])])), [])
        XCTAssertEqual(paused.phase.name, "paused")
    }

    /// The link adopts the task of each pending part's latest attempt, no older attempt's or uploaded part's, and sends
    /// ListParts; every part's next attempt goes past the ones seen, and no part starts until the check is through.
    ///
    /// - Given: an upload with part 1 stored, linked with tasks of part 1's attempt 1, part 2's attempts 1 and 2, and an
    ///   event of part 3's attempt 4, with no task
    /// - When:
    ///    - it is linked, then given a slot, then S3's parts, the stored one alone, and then a slot again
    /// - Then:
    ///    - the link resumes part 2's attempt 2 alone, and lists the parts; the first slot starts nothing; once the
    ///      check is through, the record is saved as the upload goes on, in progress, and the slot starts part 3's
    ///      attempt 5
    ///
    func testTheLinkAdoptsEachPendingPartsLatestTaskAndListsTheParts() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        let tags = [MultipartFixture.tag(1, 1), MultipartFixture.tag(2, 1), MultipartFixture.tag(2, 2)]

        XCTAssertEqual(describe(machine.give([linked(tags, lastAttempts: [1: 1, 2: 2, 3: 4])])), ["resume task 2.2", "list parts"])
        XCTAssertEqual(machine.phase.name, "reconciling")
        XCTAssertEqual(machine.parts[2]?.state, .running(MultipartFixture.tag(2, 2), file: MultipartFixture.file(2, 2), sent: 0))
        XCTAssertEqual(describe(machine.give([.slotGranted])), [])
        XCTAssertEqual(describe(machine.give([listed([(1, "\"etag-1\"")])])), ["persist inProgress"])
        XCTAssertEqual(machine.phase.name, "uploading")
        XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice 3.5"])
    }

    /// A paused upload adopts no task; it lists its parts, and stays paused.
    ///
    /// - Given: an upload saved paused, linked with its part 2's task
    /// - When:
    ///    - it is linked, and given S3's parts, none
    /// - Then:
    ///    - the link only lists the parts, and the upload is then paused
    ///
    func testAPausedUploadAdoptsNoTaskAndStaysPaused() {
        var machine = rebuilt(state: .paused)

        XCTAssertEqual(describe(machine.give([linked([MultipartFixture.tag(2)])])), ["list parts"])
        XCTAssertEqual(machine.phase.name, "reconciling paused")
        XCTAssertEqual(describe(machine.give([listed([])])), [])
        XCTAssertEqual(machine.phase.name, "paused")
    }

    /// A paused upload is still checked: it completes if S3 has every part, and if S3 no longer has the upload,
    /// HeadObject decides, paused or not.
    ///
    /// - Given: an upload saved paused with every part stored, and one saved paused with part 1 stored
    /// - When:
    ///    - each is linked; S3 lists the first's three parts, and answers the second's ListParts with `NoSuchUpload`,
    ///      then fails its HeadObject
    /// - Then:
    ///    - the first completes, naming its three parts, with no resume; the second confirms while paused, then
    ///      fails with `.notFound`
    ///
    func testAPausedUploadIsStillCheckedAndCanCompleteOrFail() {
        var complete = rebuilt(state: .paused, stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\""), part(3, eTag: "\"etag-3\"")])
        var gone = rebuilt(state: .paused, stored: [part(1, eTag: "\"etag-1\"")])

        XCTAssertEqual(describe(complete.give([linked([])])), ["list parts"])
        XCTAssertEqual(describe(complete.give([listed([(1, "\"etag-1\""), (2, "\"etag-2\""), (3, "\"etag-3\"")])])), ["complete 1,2,3"])
        gone.give([linked([])])
        XCTAssertEqual(describe(gone.give([.listPartsFailed(Self.noSuchUpload)])), ["head object"])
        XCTAssertEqual(gone.phase.name, "confirming paused")
        XCTAssertEqual(describe(gone.give([.headFailed(TransferResponseFailure(statusCode: 404))])), ["persist failed", "finish notFound"])
    }

    // MARK: - The check against S3's parts

    /// S3's parts win for ETags the store lacks, and a stored part S3 lacks is sent again; a part of another size is not
    /// the plan's.
    ///
    /// - Given: an upload with parts 1 and 2 stored, linked with no task
    /// - When:
    ///    - S3 lists part 1 with another ETag, part 3 with an ETag, and part 2 at another size
    /// - Then:
    ///    - parts 1 and 3 are saved with S3's ETags; part 2 is pending again; the upload uploads, its record saved as
    ///      it goes on, and its slot starts part 2
    ///
    func testS3sPartsWinAndAStoredPartS3LacksIsSentAgain() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")])
        machine.give([linked([])])

        let actions = machine.give([.partsListed([
            Machine.ListedPart(number: 1, eTag: "\"etag-1b\"", size: partSize),
            Machine.ListedPart(number: 2, eTag: "\"etag-2\"", size: 10),
            Machine.ListedPart(number: 3, eTag: "\"etag-3\"", size: nil)
        ])])

        XCTAssertEqual(describe(actions), ["persist part 1", "persist part 3", "persist waiting"])
        XCTAssertEqual((1 ... 3).map { machine.parts[$0]?.state }, [
            .uploaded(eTag: "\"etag-1b\""),
            .pending,
            .uploaded(eTag: "\"etag-3\"")
        ])
        XCTAssertEqual(machine.phase.name, "uploading")
        XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice 2.1"])
    }

    /// An adopted part's end counts while the parts are checked, but the upload completes only once the check is
    /// through.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task
    /// - When:
    ///    - part 2's task completes, then S3 lists all three parts
    /// - Then:
    ///    - the completion saves part 2 and asks for nothing more; the check then completes the upload, naming the
    ///      three parts
    ///
    func testAnAdoptedPartsEndCompletesTheUploadOnlyAfterTheCheck() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)])])

        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])), ["persist part 2", "remove part-2.1"])
        XCTAssertEqual(machine.phase.name, "reconciling")
        let actions = machine.give([listed([(1, "\"etag-1\""), (2, "\"etag-2\""), (3, "\"etag-3\"")])])
        XCTAssertEqual(describe(actions), ["complete 1,2,3"])
    }

    /// A part whose own task brings its ETag while ListParts is in flight keeps it: S3 may have made its answer before
    /// the part arrived, so the answer neither sends the part again nor names another ETag for it.
    ///
    /// - Given: two uploads with parts 1 and 3 stored, each of which adopted part 2's task
    /// - When:
    ///    - each's part 2 task completes with `etag-2`; then S3 lists the first's parts 1 and 3 only, and the second's
    ///      three parts, part 2 with an older ETag
    /// - Then:
    ///    - each completes, naming part 2 by its task's ETag, with no part sent again
    ///
    func testAPartItsTaskUploadsWhileListPartsIsInFlightKeepsItsETag() throws {
        var lacking = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        var stale = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        lacking.give([linked([MultipartFixture.tag(2)]), .completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])
        stale.give([linked([MultipartFixture.tag(2)]), .completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))])

        let lackingActions = lacking.give([listed([(1, "\"etag-1\""), (3, "\"etag-3\"")])])
        let staleActions = stale.give([listed([(1, "\"etag-1\""), (2, "\"stale-2\""), (3, "\"etag-3\"")])])

        for actions in [lackingActions, staleActions] {
            XCTAssertEqual(describe(actions), ["complete 1,2,3"])
            XCTAssertEqual(try XCTUnwrap(completeRequest(actions)).parts.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3\""])
        }
    }

    /// An adopted part whose URL expired starts no attempt while ListParts is in flight: it waits, pending, and is
    /// copied and presigned again once the check is through, if S3 lacks it.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task and is checking its parts
    /// - When:
    ///    - part 2's task ends with S3's 403 "Request has expired", then S3 lists parts 1 and 3, and a slot comes
    /// - Then:
    ///    - the 403 only removes part 2's copy, with no presign, and the upload still checks its parts; the check saves
    ///      the upload, and the slot then copies part 2 for its attempt 2
    ///
    func testAnExpiredURLWhileCheckingStartsNoAttemptUntilTheCheckIsThrough() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)])])

        let expired = uploadFailed(403, code: "AccessDenied", message: "Request has expired")
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), expired)])), ["remove part-2.1"])
        XCTAssertEqual(machine.phase.name, "reconciling")
        XCTAssertEqual(machine.parts[2]?.state, .pending)
        XCTAssertEqual(describe(machine.give([listed([(1, "\"etag-1\""), (3, "\"etag-3\"")])])), ["persist waiting"])
        XCTAssertEqual(machine.phase.name, "uploading")
        XCTAssertEqual(describe(machine.give([.slotGranted])), ["slice 2.2"])
    }

    /// A stopped part's task that had finished counts after a pause and a resume while ListParts is in flight, as it
    /// would while uploading: its part isn't sent again when the check is skipped.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task and is checking its parts
    /// - When:
    ///    - it is paused, which stops part 2's task, and resumed; the stopped task's 200 comes; then ListParts fails
    ///      with S3's 403
    /// - Then:
    ///    - the 200 saves part 2 and deletes its copy; the failed check completes the upload, naming the three parts,
    ///      and starts no part
    ///
    func testAStoppedPartsEndCountsAfterAPauseAndAResumeWhileChecking() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)])])
        XCTAssertEqual(describe(machine.give([.command(.pause)], at: 1)), ["persist paused", "stop task 2.1"])
        XCTAssertEqual(describe(machine.give([.command(.resume)], at: 2)), ["persist waiting"])

        let ended = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))], at: 3)

        XCTAssertEqual(describe(ended), ["persist part 2", "remove part-2.1"])
        XCTAssertEqual(machine.parts[2]?.state, .uploaded(eTag: "\"etag-2\""))
        XCTAssertEqual(describe(machine.give([.listPartsFailed(Self.accessDenied)], at: 4)), ["complete 1,2,3"])
    }

    /// A stopped part's task that had finished counts while the upload stays paused during the check too: the part is
    /// saved, and a check that finds the rest completes the paused upload (T7).
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task and is checking its parts
    /// - When:
    ///    - it is paused, which stops part 2's task; the stopped task's 200 comes while it is still paused; then S3
    ///      lists parts 1 and 3
    /// - Then:
    ///    - the 200 saves part 2 and deletes its copy, and the upload still checks, paused; the check completes it,
    ///      naming the three parts, with no resume
    ///
    func testAStoppedPartsEndCountsWhilePausedAndChecking() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)])])
        XCTAssertEqual(describe(machine.give([.command(.pause)], at: 1)), ["persist paused", "stop task 2.1"])

        let ended = machine.give([.completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))], at: 2)

        XCTAssertEqual(describe(ended), ["persist part 2", "remove part-2.1"])
        XCTAssertEqual(machine.phase.name, "reconciling paused")
        XCTAssertEqual(describe(machine.give([listed([(1, "\"etag-1\""), (3, "\"etag-3\"")])], at: 3)), ["complete 1,2,3"])
    }

    /// A ListParts that S3 refuses is a check skipped; its `NoSuchUpload` sends HeadObject.
    ///
    /// - Given: two linked uploads with part 1 stored
    /// - When:
    ///    - one's ListParts fails with S3's 403, the other's with its 404 `NoSuchUpload`
    /// - Then:
    ///    - the first uploads, from its stored part, its record saved as it goes on; the second asks for the object's
    ///      headers and confirms
    ///
    func testAFailedListPartsIsSkippedButNoSuchUploadIsConfirmed() {
        var refused = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        var gone = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        refused.give([linked([])])
        gone.give([linked([])])

        XCTAssertEqual(describe(refused.give([.listPartsFailed(Self.accessDenied)])), ["persist waiting"])
        XCTAssertEqual(refused.phase.name, "uploading")
        XCTAssertEqual(describe(gone.give([.listPartsFailed(Self.noSuchUpload)])), ["head object"])
        XCTAssertEqual(gone.phase.name, "confirming")
    }

    /// A ListParts that fails for a reason that may pass is sent again after its backoff, and its answer then checks
    /// the parts.
    ///
    /// - Given: two linked uploads with parts 1 and 2 stored, checking their parts
    /// - When:
    ///    - one's ListParts fails with S3's 503 `SlowDown`, the other's with a timeout; each is given `.due` at its
    ///      deadline, and S3 then lists parts 1 and 2
    /// - Then:
    ///    - each failure asks for nothing, and keeps the upload checking until 0.25 s, its backoff's end, which is its
    ///      retry deadline too; `.due` there asks for ListParts again, with neither left; the answer saves the upload
    ///      and starts it, which sends part 3
    ///
    func testATransientListPartsFailureIsSentAgainAfterItsBackoff() {
        let stored = [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")]
        let failures = [
            S3ErrorMapper.map(TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown"), action: "x"),
            S3ErrorMapper.map(URLError(.timedOut), action: "x")
        ]

        for failure in failures {
            var machine = rebuilt(stored: stored)
            machine.give([linked([])])

            XCTAssertEqual(describe(machine.give([.listPartsFailed(failure)])), [], "\(failure)")
            XCTAssertEqual(machine.phase.name, "reconciling", "\(failure)")
            XCTAssertEqual(machine.deadline, seconds(0.25), "\(failure)")
            XCTAssertEqual(machine.retryDeadline, seconds(0.25), "\(failure)")
            XCTAssertEqual(describe(machine.give([.due], at: 0.25)), ["list parts"], "\(failure)")
            XCTAssertNil(machine.deadline, "\(failure)")
            XCTAssertNil(machine.retryDeadline, "\(failure)")
            XCTAssertEqual(describe(machine.give([listed([(1, "\"etag-1\""), (2, "\"etag-2\"")])], at: 1)), ["persist waiting"], "\(failure)")
            XCTAssertEqual(machine.phase.name, "uploading", "\(failure)")
            XCTAssertTrue(machine.wantsPartSlot, "\(failure)")
        }
    }

    /// A ListParts that keeps failing for a reason that may pass keeps the upload waiting: once its budget is spent it
    /// is sent again every 10 to 20 s, and the Complete is sent only once S3 answers. A refusal still skips the check.
    ///
    /// - Given: two linked uploads with every part stored, checking their parts
    /// - When:
    ///    - one's ListParts times out `RetryPolicy.maximumAttempts + 2` times, each followed by `.due` at its deadline,
    ///      and S3 then lists every part; the other's gets S3's 403 `AccessDenied`
    /// - Then:
    ///    - the first asks for nothing but ListParts again, at each deadline, the last three 15 s after their failure
    ///      with a jitter of one half, waiting throughout, and asks for the Complete only once S3 answers; the second
    ///      asks for the Complete at once
    ///
    func testAListPartsThatKeepsFailingForAReasonThatMayPassKeepsTheUploadWaiting() {
        let stored = (1 ... 3).map { part($0, eTag: "\"etag-\($0)\"") }
        var machine = rebuilt(stored: stored)
        var refused = rebuilt(stored: stored)
        machine.give([linked([])])
        refused.give([linked([])])
        let timeout = S3ErrorMapper.map(URLError(.timedOut), action: "x")

        var now: TimeInterval = 0
        var waits: [TimeInterval] = []
        for _ in 1 ... RetryPolicy.maximumAttempts + 2 {
            XCTAssertEqual(describe(machine.give([.listPartsFailed(timeout)], at: now)), [])
            guard let deadline = machine.deadline else {
                return XCTFail("Expected ListParts' backoff")
            }
            waits.append(TimeInterval(deadline) / 1_000_000_000 - now)
            now = TimeInterval(deadline) / 1_000_000_000
            XCTAssertEqual(machine.progress.state, .waiting)
            XCTAssertEqual(describe(machine.give([.due], at: now)), ["list parts"])
        }

        XCTAssertEqual(waits, [0.25, 0.5, 1, 15, 15, 15])
        let complete = machine.give([listed((1 ... 3).map { ($0, "\"etag-\($0)\"") })], at: now)
        XCTAssertEqual(describe(complete), ["complete 1,2,3"])
        XCTAssertEqual(describe(refused.give([.listPartsFailed(Self.accessDenied)])), ["complete 1,2,3"])
    }

    /// Once startup cleanup has failed a rebuilt upload, a ListParts that keeps failing for a reason that may pass is
    /// sent again only within its budget: a spent budget ends the upload with the cleanup's error, as a refusal would,
    /// instead of sending ListParts every 10 to 20 s, since the parts S3 lacks can't be sent without the file.
    ///
    /// - Given: an upload with parts 1 and 2 of three stored, checking its parts, whose ListParts has timed out
    ///   `RetryPolicy.maximumAttempts` times, each followed by `.due` at its deadline, so its budget is spent
    /// - When:
    ///    - it is given `.fail` with `.localFile`, and ListParts then times out again
    /// - Then:
    ///    - the last wait before `.fail` is 15 s, past the budget; `.fail` asks for nothing; the timeout saves the
    ///      upload failed, aborts `mpu-1` and finishes with `.localFile`
    ///
    func testFailWhileCheckingEndsTheUploadOnceListPartsSpendsItsBudget() throws {
        let failure = UploadSource.failure(UploadSource.Failure.missing)
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")])
        machine.give([linked([])])
        let timeout = S3ErrorMapper.map(URLError(.timedOut), action: "x")
        var now: TimeInterval = 0
        var waits: [TimeInterval] = []
        for _ in 1 ... RetryPolicy.maximumAttempts {
            XCTAssertEqual(describe(machine.give([.listPartsFailed(timeout)], at: now)), [])
            let deadline = TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000
            waits.append(deadline - now)
            now = deadline
            XCTAssertEqual(describe(machine.give([.due], at: now)), ["list parts"])
        }

        XCTAssertEqual(waits.last, 15)
        XCTAssertEqual(describe(machine.give([.fail(failure)], at: now)), [])
        let ended = machine.give([.listPartsFailed(timeout)], at: now)
        XCTAssertEqual(describe(ended), ["persist failed", "abort mpu-1", "finish localFile"])
    }

    /// A pause while ListParts is checked keeps its retries, and bounds the stopped tasks as a paused upload does (T6):
    /// a stopped task that never reports its end is taken as ended after 30 s.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task and is checking its parts
    /// - When:
    ///    - it is paused, its ListParts times out, it is given `.due` at 0.25 s, and then at 30 s
    /// - Then:
    ///    - the pause stops part 2's task; the deadline is ListParts' backoff, also its retry deadline, then the stop's
    ///      bound, which isn't one; `.due` at 0.25 s asks for ListParts again, and at 30 s takes the stopped task as
    ///      ended, leaving part 2 pending
    ///
    func testAPausedCheckSendsListPartsAgainAndBoundsItsStoppedTasks() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)])])

        XCTAssertEqual(describe(machine.give([.command(.pause)])), ["persist paused", "stop task 2.1"])
        XCTAssertEqual(machine.deadline, seconds(30))
        XCTAssertNil(machine.retryDeadline)
        XCTAssertEqual(describe(machine.give([.listPartsFailed(S3ErrorMapper.map(URLError(.timedOut), action: "x"))])), [])
        XCTAssertEqual(machine.deadline, seconds(0.25))
        XCTAssertEqual(machine.retryDeadline, seconds(0.25))
        XCTAssertEqual(describe(machine.give([.due], at: 0.25)), ["list parts"])
        XCTAssertEqual(machine.deadline, seconds(30))
        XCTAssertNil(machine.retryDeadline)
        XCTAssertEqual(describe(machine.give([.due], at: 30)), ["remove part-2.1"])
        XCTAssertEqual(machine.parts[2]?.state, .pending)
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(machine.phase.name, "reconciling paused")
    }

    /// In an upload found in the store, a part's `NoSuchUpload` goes to HeadObject, as ListParts' does, since its check
    /// may have been skipped: the other parts' tasks are stopped, and nothing is aborted.
    ///
    /// - Given: an upload with part 1 stored, which adopted parts 2 and 3's tasks, and whose ListParts S3 refused
    /// - When:
    ///    - part 2's task gets S3's 404 `NoSuchUpload`, part 3's stopped task then ends, and HeadObject finds another
    ///      upload's object
    /// - Then:
    ///    - the 404 removes part 2's copy, stops part 3's task and asks for the object's headers, and the upload
    ///      confirms; part 3's end only removes its copy; the upload then fails with `.notFound`, with no abort
    ///
    func testAPartsNoSuchUploadInARebuiltUploadIsConfirmed() throws {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        machine.give([linked([MultipartFixture.tag(2), MultipartFixture.tag(3)]), .listPartsFailed(Self.accessDenied)])
        XCTAssertEqual(machine.phase.name, "uploading")

        let gone = uploadFailed(404, code: "NoSuchUpload", message: "The specified upload does not exist.")
        let confirming = machine.give([.completed(MultipartFixture.tag(2), gone)])

        XCTAssertEqual(describe(confirming), ["remove part-2.1", "stop task 3.1", "head object"])
        XCTAssertEqual(machine.phase.name, "confirming")
        let stopped = machine.give([.completed(MultipartFixture.tag(3), .failure(URLError(.cancelled)))])
        XCTAssertEqual(describe(stopped), ["remove part-3.1"])
        let ended = machine.give([.objectHeaded(object(eTag: "\"abc-3\""))])
        XCTAssertEqual(describe(ended), ["persist failed", "finish notFound"])
        XCTAssertEqual(try XCTUnwrap(finishedError(ended)).s3ErrorCode, "NoSuchUpload")
        XCTAssertEqual(aborts(confirming + stopped + ended), [])
    }

    // MARK: - An upload S3 no longer has

    /// An object the upload made completes it, with that ETag and version ID; one whose ETag isn't the one its parts
    /// make, or none, fails it with `NoSuchUpload`. Neither sends an abort.
    ///
    /// - Given: three uploads confirming, after S3's `NoSuchUpload`, with every part's ETag stored
    /// - When:
    ///    - their objects' ETags are the parts' multipart ETag, or end in `-13`, or HeadObject fails
    /// - Then:
    ///    - the first completes with the object; the others fail with `.notFound`, S3's 404 `NoSuchUpload`; none asks
    ///      for an abort, and each record has no upload ID
    ///
    func testHeadObjectTellsWhetherTheUploadCompleted() throws {
        var completed = confirming()
        var other = confirming()
        var missing = confirming()

        let done = completed.give([.objectHeaded(object(versionID: "version-9"))])
        let notIt = other.give([.objectHeaded(object(eTag: "\"abc-13\""))])
        let failed = missing.give([.headFailed(TransferResponseFailure(statusCode: 404))])

        XCTAssertEqual(describe(done), ["persist completed", "finish completed"])
        XCTAssertEqual(completed.item, S3Item(
            path: MultipartFixture.key,
            size: 3 * partSize,
            eTag: Self.partsETag,
            contentType: "video/quicktime",
            versionID: "version-9"
        ))
        for actions in [notIt, failed] {
            XCTAssertEqual(describe(actions), ["persist failed", "finish notFound"])
            let error = try XCTUnwrap(finishedError(actions))
            XCTAssertEqual(error.s3ErrorCode, "NoSuchUpload")
        }
        XCTAssertEqual(records(done + notIt + failed).map(\.uploadId), [nil, nil, nil])
    }

    /// An object with the multipart ETag of the upload's parts is the upload's only if it has the file's size and S3
    /// made it no earlier than 15 minutes before the upload started. An object of as many parts and the file's size
    /// whose ETag isn't the one the stored parts make is another upload's, whenever S3 made it, and so is any object
    /// while a part's ETag isn't stored.
    ///
    /// - Given: uploads confirming, after S3's `NoSuchUpload`, whose record says they started at the reference date,
    ///   with every part's ETag stored, and one with only parts 1 and 2's
    /// - When:
    ///    - their objects, each with the parts' multipart ETag, have another size, were made an hour before the start,
    ///      or have no date; two of the file's size, with another ETag ending in -3, were made 10 minutes before the
    ///      start, as by an earlier upload, or an hour after it, as by another device's; and the one with two parts
    ///      stored finds an object of the file's size, with an ETag ending in -3, made at the start; the last one,
    ///      with the parts' ETag, was made 10 minutes before the start
    /// - Then:
    ///    - all but the last fail with `.notFound`, S3's 404 `NoSuchUpload`; the last completes
    ///
    func testHeadObjectTakesOnlyAnObjectTheUploadMade() {
        let objects = [
            object(size: 3 * partSize - 1),
            object(lastModified: Date(timeIntervalSinceReferenceDate: -3_600)),
            Machine.HeadedObject(eTag: Self.partsETag, versionID: nil, size: 3 * partSize, lastModified: nil),
            object(eTag: "\"0123456789abcdef0123456789abcdef-3\"", lastModified: Date(timeIntervalSinceReferenceDate: -600)),
            object(eTag: "\"fedcba9876543210fedcba9876543210-3\"", lastModified: Date(timeIntervalSinceReferenceDate: 3_600))
        ]

        for headed in objects {
            var machine = confirming()
            let actions = machine.give([.objectHeaded(headed)])
            XCTAssertEqual(describe(actions), ["persist failed", "finish notFound"], "\(headed)")
            XCTAssertEqual(finishedError(actions)?.s3ErrorCode, "NoSuchUpload")
        }
        var twoStored = rebuilt(stored: (1 ... 2).map { part($0, eTag: MultipartFixture.hexETag($0)) })
        twoStored.give([linked([]), .listPartsFailed(Self.noSuchUpload)])
        XCTAssertEqual(twoStored.phase.name, "confirming")
        XCTAssertEqual(describe(twoStored.give([.objectHeaded(object())])), ["persist failed", "finish notFound"])
        var skewed = confirming()
        let done = skewed.give([.objectHeaded(object(lastModified: Date(timeIntervalSinceReferenceDate: -600)))])
        XCTAssertEqual(describe(done), ["persist completed", "finish completed"])
    }

    /// S3's `NoSuchUpload` stops the adopted parts' tasks, since S3 has no upload to take their parts: a part's 404
    /// then ends nothing, and a cancel meanwhile is still decided by HeadObject, with no abort.
    ///
    /// - Given: an upload with part 1 stored, which adopted part 2's task and is checking its parts
    /// - When:
    ///    - ListParts fails with S3's `NoSuchUpload`, the upload is cancelled, part 2's task then ends with S3's 404
    ///      `NoSuchUpload`, and HeadObject finds another object
    /// - Then:
    ///    - the failure stops part 2's task and asks for the object's headers; the cancel asks for nothing; the 404
    ///      only deletes part 2's copy; HeadObject's answer finishes the upload cancelled, with no abort
    ///
    func testNoSuchUploadStopsTheAdoptedPartsSoHeadObjectDecides() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        machine.give([linked([MultipartFixture.tag(2)])])

        XCTAssertEqual(describe(machine.give([.listPartsFailed(Self.noSuchUpload)])), ["stop task 2.1", "head object"])
        XCTAssertEqual(describe(machine.give([.command(.cancel)])), [])
        let gone = TaskResponse(statusCode: 404, body: Data("<Error><Code>NoSuchUpload</Code></Error>".utf8))
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), .success(gone))])), ["remove part-2.1"])
        let ended = machine.give([.objectHeaded(object(eTag: "\"abc-13\""))])

        XCTAssertEqual(describe(ended), ["persist cancelled", "finish cancelled"])
        XCTAssertEqual(aborts(ended), [])
    }

    // MARK: - Commands

    /// A pause or a resume while waiting for the link, the check or HeadObject asks for nothing but what saves it, and
    /// a pause while checking stops the adopted parts' tasks.
    ///
    /// - Given: a machine waiting for its link, one checking its parts with part 2's task adopted, and one confirming
    /// - When:
    ///    - each is paused and resumed
    /// - Then:
    ///    - waiting for the link and confirming, neither asks for anything; checking, the pause saves it paused and
    ///      stops part 2's task, and the resume saves it again
    ///
    func testAPauseAndAResumeInTheReattachPhases() {
        var waiting = rebuilt()
        var checking = rebuilt()
        checking.give([linked([MultipartFixture.tag(2)])])
        var confirmingUpload = confirming()

        XCTAssertEqual(describe(waiting.give([.command(.pause)])), [])
        XCTAssertEqual(waiting.phase.name, "reattaching paused")
        XCTAssertEqual(describe(waiting.give([.command(.resume)])), [])
        XCTAssertEqual(describe(checking.give([.command(.pause)])), ["persist paused", "stop task 2.1"])
        XCTAssertEqual(checking.phase.name, "reconciling paused")
        XCTAssertEqual(describe(checking.give([.command(.resume)])), ["persist waiting"])
        XCTAssertEqual(describe(confirmingUpload.give([.command(.pause)])), [])
        XCTAssertEqual(confirmingUpload.phase.name, "confirming paused")
        XCTAssertEqual(describe(confirmingUpload.give([.command(.resume)])), [])
        XCTAssertEqual(confirmingUpload.phase.name, "confirming")
    }

    /// A cancel while waiting for the link aborts the upload at once, and one while checking once the adopted parts'
    /// tasks end; one while confirming lets HeadObject decide, as a Complete decides a cancel while completing.
    ///
    /// - Given: a machine waiting for its link, one checking its parts with part 2's task adopted, and three confirming
    /// - When:
    ///    - each is cancelled, the second's stopped task ends, and the confirming ones' HeadObject finds the object the
    ///      upload made, another object, or fails
    /// - Then:
    ///    - the first finishes cancelled with the abort of `mpu-1`; the second saves the cancel, stops the task, then
    ///      finishes with the abort; the cancel asks the confirming ones for nothing; the first of them then completes,
    ///      and the others finish cancelled; none of them asks for an abort
    ///
    func testACancelInTheReattachPhases() {
        var waiting = rebuilt()
        var checking = rebuilt()
        checking.give([linked([MultipartFixture.tag(2)])])
        var made = confirming()
        var other = confirming()
        var unknown = confirming()

        XCTAssertEqual(describe(waiting.give([.command(.cancel)])), ["persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(describe(checking.give([.command(.cancel)])), ["persist cancelled", "stop task 2.1"])
        let ended = checking.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))])
        XCTAssertEqual(describe(ended), ["remove part-2.1", "persist cancelled", "abort mpu-1", "finish cancelled"])
        XCTAssertEqual(describe(made.give([.command(.cancel)])), [])
        XCTAssertEqual(made.phase.name, "confirming cancelled")
        other.give([.command(.cancel)])
        unknown.give([.command(.cancel)])
        XCTAssertEqual(describe(made.give([.objectHeaded(object())])), ["persist completed", "finish completed"])
        XCTAssertEqual(describe(other.give([.objectHeaded(object(eTag: "\"abc-13\""))])), ["persist cancelled", "finish cancelled"])
        XCTAssertEqual(describe(unknown.give([.headFailed(TransferResponseFailure(statusCode: 403))])), ["persist cancelled", "finish cancelled"])
    }

    // MARK: - Startup cleanup

    /// Startup cleanup's `.fail` ends a rebuilt upload as a cancel would, with its error: at once in place of its link,
    /// with the abort of an upload it has; while it checks its parts, once S3 lists them without every part and the
    /// parts' tasks it adopted end; once the Create comes back, while it creates; and not while HeadObject or the
    /// Complete decides.
    ///
    /// - Given: an upload in place of its link with `mpu-1`, one with no upload ID, one checking its parts with part 2's
    ///   task adopted, one creating its upload, one waiting for HeadObject, and one completing
    /// - When:
    ///    - each is given `.fail` with `.localFile`, and then S3 lists no part for the checking one, and the stopped task,
    ///      the Create, HeadObject and the Complete come back
    /// - Then:
    ///    - the first two save themselves failed and finish, the first with the abort of `mpu-1`; the checking one asks
    ///      for nothing until S3's parts are listed, then saves itself failed and stops the task, and finishes with the
    ///      abort once the task ends; the creating one saves itself failed, then finishes with the abort of the upload
    ///      the Create made; the last two ask for nothing, and end as HeadObject and the Complete decide
    ///
    func testFailEndsARebuiltUploadAsACancelWould() {
        let failure = UploadSource.failure(UploadSource.Failure.changed)
        var unlinked = rebuilt()
        var noUpload = rebuilt(uploadId: nil)
        var checking = rebuilt()
        checking.give([linked([MultipartFixture.tag(2)])])
        var creating = rebuilt(uploadId: nil)
        creating.give([linked([])])
        var heading = confirming()
        var completing = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\""), part(3, eTag: "\"etag-3\"")])
        completing.give([linked([]), listed([(1, "\"etag-1\""), (2, "\"etag-2\""), (3, "\"etag-3\"")])])
        XCTAssertEqual(completing.phase.name, "completing")

        XCTAssertEqual(describe(unlinked.give([.fail(failure)])), ["persist failed", "abort mpu-1", "finish localFile"])
        XCTAssertEqual(describe(noUpload.give([.fail(failure)])), ["persist failed", "finish localFile"])
        XCTAssertEqual(describe(checking.give([.fail(failure)])), [])
        XCTAssertEqual(describe(checking.give([listed([])])), ["persist failed", "stop task 2.1"])
        let ended = checking.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))])
        XCTAssertEqual(describe(ended), ["remove part-2.1", "persist failed", "abort mpu-1", "finish localFile"])
        XCTAssertEqual(describe(creating.give([.fail(failure)])), ["persist failed"])
        XCTAssertEqual(describe(creating.give([.created(key: MultipartFixture.key, uploadId: "mpu-2")])), ["persist failed", "abort mpu-2", "finish localFile"])
        XCTAssertEqual(describe(heading.give([.fail(failure)])), [])
        XCTAssertEqual(describe(heading.give([.headFailed(TransferResponseFailure(statusCode: 404))])), ["persist failed", "finish notFound"])
        XCTAssertEqual(describe(completing.give([.fail(failure)])), [])
        XCTAssertEqual(describe(completing.give([.uploadCompleted(eTag: "\"etag-mpu\"", versionID: nil)])), ["persist completed", "finish completed"])
    }

    /// Startup cleanup's `.fail` leaves a rebuilt upload whose Complete waits to be sent again as it leaves one whose
    /// Complete is in flight: S3 has every part, so the Complete decides.
    ///
    /// - Given: a rebuilt upload with every part stored, whose ListParts listed them, and whose Complete then failed with
    ///   no network connection, so it waits to send it again
    /// - When:
    ///    - it is given `.fail` with `.localFile`, then `.due` at the backoff's end, and the Complete succeeds
    /// - Then:
    ///    - `.fail` asks for nothing and leaves it waiting; `.due` sends the Complete again, naming the three parts,
    ///      which completes the upload
    ///
    func testFailLeavesAnUploadWhoseCompleteWaitsToBeSentAgain() throws {
        let failure = UploadSource.failure(UploadSource.Failure.missing)
        let stored = (1 ... 3).map { part($0, eTag: "\"etag-\($0)\"") }
        var machine = rebuilt(stored: stored)
        machine.give([linked([]), listed((1 ... 3).map { ($0, "\"etag-\($0)\"") })])
        let offline = S3ErrorMapper.map(URLError(.notConnectedToInternet), action: "x")
        XCTAssertEqual(describe(machine.give([.completeFailed(offline)])), [])
        XCTAssertEqual(machine.phase.name, "completing backoff")
        let retryAt = TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000

        XCTAssertEqual(describe(machine.give([.fail(failure)])), [])
        XCTAssertEqual(machine.phase.name, "completing backoff")
        XCTAssertEqual(describe(machine.give([.due], at: retryAt)), ["complete 1,2,3"])
        let completed = machine.give([.uploadCompleted(eTag: "\"etag-mpu\"", versionID: nil)], at: retryAt)
        XCTAssertEqual(describe(completed), ["persist completed", "finish completed"])
    }

    /// While a rebuilt upload checks its parts, startup cleanup's `.fail` waits for S3's answer, which decides: the
    /// upload completes if S3 has every part, or, if ListParts fails otherwise, every part's ETag is stored; HeadObject
    /// decides if S3 has no such upload; and otherwise the upload ends with the error, paused or not, with its abort.
    ///
    /// - Given: five rebuilt uploads checking their parts: one with parts 1 and 2 stored, one with every part's ETag
    ///   stored, one with part 1 stored, one saved paused with part 1 stored, and one with all three parts stored
    /// - When:
    ///    - each is given `.fail` with `.localFile`; then S3 lists all three parts for the first, has no such upload for
    ///      the second, whose object HeadObject finds made by the upload, lists part 1 alone for the third, and refuses
    ///      the fourth's and the fifth's ListParts with its 403
    /// - Then:
    ///    - `.fail` asks for nothing; the first saves part 3 and completes the upload with all three parts; the second
    ///      asks for the object's headers, then completes; the third and fourth save themselves failed and finish with
    ///      `.localFile` and the abort of `mpu-1`; the fifth completes with its three stored parts, which need no file
    ///
    func testFailWhileCheckingWaitsForS3sAnswer() {
        let failure = UploadSource.failure(UploadSource.Failure.missing)
        var complete = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")])
        var gone = rebuilt(stored: (1 ... 3).map { part($0, eTag: MultipartFixture.hexETag($0)) })
        var lacking = rebuilt(stored: [part(1, eTag: "\"etag-1\"")])
        var paused = rebuilt(state: .paused, stored: [part(1, eTag: "\"etag-1\"")])
        var stored = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\""), part(3, eTag: "\"etag-3\"")])
        complete.give([linked([])])
        gone.give([linked([])])
        lacking.give([linked([])])
        paused.give([linked([])])
        stored.give([linked([])])

        XCTAssertEqual(describe(complete.give([.fail(failure)])), [])
        XCTAssertEqual(describe(gone.give([.fail(failure)])), [])
        XCTAssertEqual(describe(lacking.give([.fail(failure)])), [])
        XCTAssertEqual(describe(paused.give([.fail(failure)])), [])
        XCTAssertEqual(describe(stored.give([.fail(failure)])), [])
        let everyPart = complete.give([listed([(1, "\"etag-1\""), (2, "\"etag-2\""), (3, "\"etag-3\"")])])
        XCTAssertEqual(describe(everyPart), ["persist part 3", "complete 1,2,3"])
        XCTAssertEqual(describe(gone.give([.listPartsFailed(Self.noSuchUpload)])), ["head object"])
        XCTAssertEqual(describe(gone.give([.objectHeaded(object())])), ["persist completed", "finish completed"])
        XCTAssertEqual(describe(lacking.give([listed([(1, "\"etag-1\"")])])), ["persist failed", "abort mpu-1", "finish localFile"])
        XCTAssertEqual(describe(paused.give([.listPartsFailed(Self.accessDenied)])), ["persist failed", "abort mpu-1", "finish localFile"])
        XCTAssertEqual(describe(stored.give([.listPartsFailed(Self.accessDenied)])), ["complete 1,2,3"])
    }

    // MARK: - The stall watchdog

    /// A rebuilt upload takes the stall watchdog of the client whose context it takes, armed if a part's task runs and
    /// has sent some of its body but not all, and keeps the first it takes. One whose adopted task has sent nothing,
    /// which URLSession may still hold back, is watched from the task's first progress report.
    ///
    /// - Given: uploads checking their parts with part 2's task adopted, which had sent 1 MiB of its 5 MiB, none, or
    ///   all of it, and one with no task
    /// - When:
    ///    - each takes a 60 s watchdog at 5 s, and the first then a 10 s one; at 20 s, the task that had sent nothing
    ///      reports 1 MiB sent
    /// - Then:
    ///    - the first's watchdog is the 60 s one, armed to open its window at 55 s, and its part and progress count
    ///      the task's 1 MiB; the others' are not armed, and the second's report then arms it, to open at 70 s
    ///
    func testARebuiltUploadTakesItsContextsStallWatchdog() {
        let tag = MultipartFixture.tag(2)
        var adopted = rebuilt()
        adopted.give([linked([tag], sent: [tag: MultipartFixture.mebibyte])])
        var unsent = rebuilt()
        unsent.give([linked([tag])])
        var sent = rebuilt()
        sent.give([linked([tag], sent: [tag: partSize])])
        var idle = rebuilt()
        idle.give([linked([])])

        adopted.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        adopted.takeStallWatchdog(StallWatchdog(interval: seconds(10)), now: seconds(6))
        unsent.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        sent.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        idle.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))

        XCTAssertEqual(adopted.watchdog?.interval, seconds(60))
        XCTAssertEqual(adopted.watchdog?.deadline, seconds(55))
        XCTAssertEqual(adopted.parts[2]?.state, .running(tag, file: MultipartFixture.file(2, 1), sent: MultipartFixture.mebibyte))
        XCTAssertEqual(adopted.progress.transferredBytes, MultipartFixture.mebibyte)
        XCTAssertEqual([unsent, sent, idle].map(\.watchdog?.interval), [seconds(60), seconds(60), seconds(60)])
        XCTAssertEqual([unsent, sent, idle].map(\.watchdog?.deadline), [nil, nil, nil])
        unsent.give([.progress(tag, bytes: MultipartFixture.mebibyte, total: partSize)], at: 20)
        XCTAssertEqual(unsent.watchdog?.deadline, seconds(70))
    }

    /// While ListParts is in flight the stall watchdog watches the adopted parts' tasks, as while uploading: a task
    /// that sends nothing for the timeout stalls the upload, which doesn't wait for the check.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task, which had sent 1 MiB, is checking its
    ///   parts, and took a watchdog of 60 s at 5 s
    /// - When:
    ///    - it is given `.due` at 55 s, when the window opens, and at 65 s, with no progress from part 2's task, which
    ///      then ends cancelled
    /// - Then:
    ///    - its deadline is 55 s, then 65 s; at 65 s it stops part 2's task and saves its failure, and once that task
    ///      ends it aborts the upload and fails with a stall
    ///
    func testTheWatchdogWatchesTheAdoptedPartsWhileChecking() throws {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)], sent: [MultipartFixture.tag(2): MultipartFixture.mebibyte])])
        machine.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))

        XCTAssertEqual(machine.phase.name, "reconciling")
        XCTAssertEqual(machine.deadline, seconds(55))
        XCTAssertEqual(describe(machine.give([.due], at: 55)), [])
        XCTAssertEqual(machine.deadline, seconds(65))
        XCTAssertEqual(describe(machine.give([.due], at: 65)), ["persist failed", "stop task 2.1"])
        let ended = machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))], at: 66)

        XCTAssertEqual(describe(ended), ["remove part-2.1", "persist failed", "abort mpu-1", "finish transfer"])
        XCTAssertEqual((try XCTUnwrap(finishedError(ended)).underlyingError as? TransferFailure)?.reason, .stall)
    }

    /// A pause while the parts are checked disarms the watchdog with the parts it stops, so the upload, once it uploads
    /// again, isn't watched until a part's task reports progress.
    ///
    /// - Given: an upload with parts 1 and 3 stored, which adopted part 2's task, which had sent 1 MiB, and took a 60 s
    ///   watchdog at 5 s
    /// - When:
    ///    - it is paused at 10 s while checking its parts, the stopped task ends cancelled, S3 lists parts 1 and 3, it is
    ///      resumed, and part 2's next attempt runs, and sends a byte, at 20 s
    /// - Then:
    ///    - from the pause it has no deadline, also once it uploads again; part 2's new task's first byte arms the
    ///      watchdog at 20 s, to open its window at 70 s
    ///
    func testAPauseWhileCheckingDisarmsTheWatchdog() {
        var machine = rebuilt(stored: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")])
        machine.give([linked([MultipartFixture.tag(2)], sent: [MultipartFixture.tag(2): MultipartFixture.mebibyte])])
        machine.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        XCTAssertEqual(machine.watchdog?.deadline, seconds(55))

        XCTAssertEqual(describe(machine.give([.command(.pause)], at: 10)), ["persist paused", "stop task 2.1"])
        XCTAssertNil(machine.watchdog?.deadline)
        XCTAssertEqual(describe(machine.give([.completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))], at: 11)), ["remove part-2.1"])
        XCTAssertEqual(describe(machine.give([listed([(1, "\"etag-1\""), (3, "\"etag-3\"")])], at: 12)), [])
        XCTAssertEqual(describe(machine.give([.command(.resume)], at: 13)), ["persist waiting"])

        XCTAssertEqual(machine.phase.name, "uploading")
        XCTAssertNil(machine.deadline)
        machine.runSending(2, attempt: 2, at: 20)
        XCTAssertEqual(machine.deadline, seconds(70))
    }

    // MARK: - Helpers

    private static let noSuchUpload = S3ErrorMapper.map(TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload"), action: "x")
    private static let accessDenied = S3ErrorMapper.map(TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied"), action: "x")

    /// The fixture's upload rebuilt from a record saved with `state` and `uploadId`, and the `stored` parts.
    private func rebuilt(state: S3TransferState = .inProgress, uploadId: String? = "mpu-1", stored: [PartRecord] = []) -> Machine {
        guard let machine = rebuiltMachine(state: state, uploadId: uploadId, stored: stored) else {
            preconditionFailure("The fixture's record rebuilds")
        }
        return machine
    }

    private func rebuiltMachine(
        state: S3TransferState = .inProgress,
        uploadId: String? = "mpu-1",
        stored: [PartRecord] = [],
        partSize: Int64 = MultipartFixture.partSize
    ) -> Machine? {
        var record = TransferRecord.make(MultipartFixture.id.stringValue, revision: 3, state: state, key: MultipartFixture.key)
        record.uploadId = uploadId
        record.partSize = partSize
        let request = UploadMachine.Request(
            target: MultipartFixture.target,
            contentType: "video/quicktime",
            metadata: [:],
            accelerate: false,
            serverSideEncryption: nil
        )
        return Machine(
            reattaching: StoredTransfer(record: record, parts: stored),
            local: MultipartFixture.local,
            attributes: attributes(size: 3 * MultipartFixture.partSize, modified: 7),
            request: request,
            partSize: partSize
        )
    }

    /// The multipart ETag of the fixture's three parts, each stored with `MultipartFixture.hexETag`, quoted.
    private static let partsETag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""

    /// A rebuilt upload, with every part's ETag stored, whose ListParts found no such upload, so it waits for HeadObject.
    private func confirming() -> Machine {
        var machine = rebuilt(stored: (1 ... 3).map { part($0, eTag: MultipartFixture.hexETag($0)) })
        machine.give([linked([]), .listPartsFailed(Self.noSuchUpload)])
        return machine
    }

    private func part(_ number: Int, eTag: String) -> PartRecord {
        PartRecord(transferID: MultipartFixture.id, number: number, size: partSize, eTag: eTag)
    }

    /// The link to `tags`, the tasks of the earlier launch, whose latest attempts are `lastAttempts`, theirs if `nil`,
    /// and which have sent `sent` bytes, none if not given.
    private func linked(_ tags: [TaskTag], lastAttempts: [Int: Int]? = nil, sent: [TaskTag: Int64] = [:]) -> Machine.Event {
        .linked(LinkedTasks(
            tags: Set(tags),
            lastAttempts: lastAttempts ?? Dictionary(tags.map { ($0.part, $0.attempt) }, uniquingKeysWith: max),
            partFiles: Dictionary(uniqueKeysWithValues: tags.map { ($0, MultipartFixture.file($0.part, $0.attempt)) }),
            bytesSent: sent
        ))
    }

    /// An object HeadObject read, by default one the fixture's upload made with `confirming()`'s parts: of their multipart
    /// ETag and its size, made as it started.
    private func object(
        eTag: String = partsETag,
        versionID: String? = nil,
        size: Int64 = 3 * MultipartFixture.partSize,
        lastModified: Date = Date(timeIntervalSinceReferenceDate: 0)
    ) -> Machine.HeadedObject {
        Machine.HeadedObject(eTag: eTag, versionID: versionID, size: size, lastModified: lastModified)
    }

    /// The CompleteMultipartUpload `actions` ask for, if they do.
    private func completeRequest(_ actions: [Machine.Action]) -> Machine.CompleteRequest? {
        for case .completeUpload(let request) in actions {
            return request
        }
        return nil
    }

    /// S3's parts, as numbers and ETags, each of the part size.
    private func listed(_ parts: [(Int, String)]) -> Machine.Event {
        .partsListed(parts.map { Machine.ListedPart(number: $0.0, eTag: $0.1, size: partSize) })
    }
}
