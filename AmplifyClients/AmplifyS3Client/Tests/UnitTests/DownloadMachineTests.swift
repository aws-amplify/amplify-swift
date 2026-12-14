//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The download machine on its own, given events in orders a coordinator test can't fix.
final class DownloadMachineTests: XCTestCase {
    private let context = TransferMachineContext(
        now: 0,
        date: Date(timeIntervalSinceReferenceDate: 0),
        retryPolicy: RetryPolicy(random: { 0.5 })
    )
    private let url = URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/public/photo.jpg")!

    /// A resume that comes before the paused task's resume data starts the next attempt from that data.
    ///
    /// - Given: a machine whose first task runs
    /// - When:
    ///    - it is paused, then resumed, then told its task was cancelled with resume data
    /// - Then:
    ///    - the pause asks for the task's resume data and shows paused; the resume asks for nothing and shows waiting;
    ///      the resume data starts attempt 2, a task made from that data, with no presign
    ///
    func testAResumeBeforeTheResumeDataStartsFromIt() {
        var machine = runningMachine()
        let data = resumeData("attempt 1")

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["pause task 1"])
        XCTAssertEqual(machine.progress.state, .paused)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(machine.progress.state, .waiting)
        let actions = machine.transition(.taskPaused(tag(1), resumeData: data, eTag: "\"etag-1\""), context: context)

        XCTAssertEqual(describe(actions), ["start task 2 from resume data"])
        guard case .startTask(_, .resumeDownload(let resumed))? = actions.first else {
            return XCTFail("Expected a task from resume data: \(describe(actions))")
        }
        XCTAssertEqual(resumed, data)
    }

    /// Resume data a task was being made from stays for the next attempt when the download is paused before the task
    /// runs.
    ///
    /// - Given: a machine whose second attempt is a task being made from resume data
    /// - When:
    ///    - it is paused, the task is made, which the paused machine doesn't resume, and then it is resumed
    /// - Then:
    ///    - the third attempt is a task from the same resume data
    ///
    func testResumeDataStaysWhenItsTaskIsPausedBeforeItRuns() {
        var machine = runningMachine()
        let data = resumeData("attempt 1")
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: data, eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])

        _ = machine.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), [])
        let actions = machine.transition(.command(.resume), context: context)

        XCTAssertEqual(describe(actions), ["start task 3 from resume data"])
        guard case .startTask(_, .resumeDownload(let resumed))? = actions.first else {
            return XCTFail("Expected a task from resume data: \(describe(actions))")
        }
        XCTAssertEqual(resumed, data)
    }

    /// Events of an earlier attempt change nothing (T5), each given in the phase that handles its kind, where only the
    /// attempt tells them apart.
    ///
    /// - Given: a machine walked through attempts 2 and 3, by pausing and resuming while attempt 1 presigned and made
    ///   its task, and again while attempt 2 ran
    /// - When:
    ///    - attempt 1's URL and presign failure arrive while attempt 2 presigns, its task and task failure while
    ///      attempt 2's task is made, its progress and completion while attempt 2 runs, its pause result while attempt 2
    ///      pauses, and attempt 2's read results while attempt 3's file is read
    /// - Then:
    ///    - none asks for anything or changes the snapshot, and each current attempt then goes on as if they hadn't come
    ///
    func testEventsOfAnEarlierAttemptAreIgnored() throws {
        var machine = makeMachine()
        _ = machine.transition(.start, context: context)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["presign 1"])
        _ = machine.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["presign 2"])
        assertIgnored([.presigned(tag(1), url), .presignFailed(tag(1), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.presigned(tag(2), url), context: context)), ["start task 2"])
        assertIgnored([.taskCreated(tag(1)), .taskFailed(tag(1), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        assertIgnored([
            .progress(tag(1), bytes: 90, total: 100),
            .completed(tag(1), .success(TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/stale.download"))))
        ], by: &machine)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["pause task 2"])
        assertIgnored([.taskPaused(tag(1), resumeData: resumeData("stale"), eTag: "\"etag-0\"")], by: &machine)

        _ = machine.transition(.taskPaused(tag(2), resumeData: nil, eTag: nil), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["presign 3"])
        _ = machine.transition(.presigned(tag(3), url), context: context)
        _ = machine.transition(.taskCreated(tag(3)), context: context)
        let done = TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(3), .success(done)), context: context)), ["read file 3"])
        assertIgnored([.fileRead(tag(2), Data([1])), .readFailed(tag(2), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.fileRead(tag(3), Data([1, 2])), context: context)), ["finish completed"])
    }

    /// A pause while the staged file is read asks for nothing: reading is the download's last step (T7).
    ///
    /// - Given: a machine whose task completed with 200, so it reads the staged file
    /// - When:
    ///    - it is paused, and then the file's bytes arrive
    /// - Then:
    ///    - the pause asks for nothing and the machine stays in progress; the bytes finish it, completed
    ///
    func testAPauseWhileReadingAsksForNothing() {
        var machine = runningMachine()
        let done = TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(1), .success(done)), context: context)), ["read file 1"])

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(machine.progress.state, .inProgress)
        XCTAssertEqual(describe(machine.transition(.fileRead(tag(1), Data([1])), context: context)), ["finish completed"])
    }

    /// A pause of a task made from resume data, whose response is of another version than the pinned one, keeps the pin
    /// and drops the resume data, which may hold bytes of both.
    ///
    /// - Given: a machine paused on `ETag: "etag-1"` with resume data, and resumed from it
    /// - When:
    ///    - its second task is paused, giving resume data and its response's `ETag: "etag-2"`, and it is resumed
    /// - Then:
    ///    - the third attempt is a presign, not a task from the second resume data, and its download has
    ///      `If-Match: "etag-1"`
    ///
    func testAPauseOfAnotherVersionDropsItsResumeData() {
        var machine = runningMachine()
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])
        _ = machine.transition(.taskCreated(tag(2)), context: context)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["pause task 2"])
        _ = machine.transition(.taskPaused(tag(2), resumeData: resumeData("attempt 2"), eTag: "\"etag-2\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["presign 3"])
        let actions = machine.transition(.presigned(tag(3), url), context: context)

        guard case .startTask(_, .download(let request))? = actions.first else {
            return XCTFail("Expected a new download: \(describe(actions))")
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
    }

    /// A paused task's own 2xx completion, which comes when the task finished before the pause could cancel it, is
    /// taken if it is of the pinned version (T7); an error, another version, or a completion of a task an attempt has
    /// replaced since, is not.
    ///
    /// - Given: machines whose running task is paused
    /// - When:
    ///    - one gets a 503, then a 200, for the paused task before its pause result; one gets a 200 after a pause
    ///      result without resume data; one, resumed from resume data on `ETag: "etag-1"`, gets a 200 of `"etag-2"`
    ///      after such a pause result; and one gets a 200 after it was resumed again
    /// - Then:
    ///    - the 503 asks for nothing, and each 200 of the pinned version is read; the 200 of `"etag-2"` asks for nothing
    ///      and leaves it paused, its resume presigning; the 200 after the resume asks for nothing
    ///
    func testAPausedTasksOwnResultIsTakenOnlyIfOfThePinnedVersion() {
        let done = TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-1\""], file: URL(fileURLWithPath: "/tmp/done.download"))

        var beforeItsPause = runningMachine()
        _ = beforeItsPause.transition(.command(.pause), context: context)
        let failed = TaskResponse(statusCode: 503, file: URL(fileURLWithPath: "/tmp/failed.download"))
        XCTAssertEqual(describe(beforeItsPause.transition(.completed(tag(1), .success(failed)), context: context)), [])
        XCTAssertEqual(beforeItsPause.progress.state, .paused)
        XCTAssertEqual(describe(beforeItsPause.transition(.completed(tag(1), .success(done)), context: context)), ["read file 1"])
        XCTAssertEqual(describe(beforeItsPause.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)), [])

        var afterItsPause = runningMachine()
        _ = afterItsPause.transition(.command(.pause), context: context)
        _ = afterItsPause.transition(.taskPaused(tag(1), resumeData: nil, eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(afterItsPause.transition(.completed(tag(1), .success(done)), context: context)), ["read file 1"])

        var otherVersion = runningMachine()
        _ = otherVersion.transition(.command(.pause), context: context)
        _ = otherVersion.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        _ = otherVersion.transition(.command(.resume), context: context)
        _ = otherVersion.transition(.taskCreated(tag(2)), context: context)
        _ = otherVersion.transition(.command(.pause), context: context)
        _ = otherVersion.transition(.taskPaused(tag(2), resumeData: nil, eTag: "\"etag-2\""), context: context)
        let changed = TaskResponse(statusCode: 206, headers: ["ETag": "\"etag-2\""], file: URL(fileURLWithPath: "/tmp/changed.download"))
        XCTAssertEqual(describe(otherVersion.transition(.completed(tag(2), .success(changed)), context: context)), [])
        XCTAssertEqual(otherVersion.progress.state, .paused)
        XCTAssertEqual(describe(otherVersion.transition(.command(.resume), context: context)), ["presign 3"])

        var resumedSince = runningMachine()
        _ = resumedSince.transition(.command(.pause), context: context)
        _ = resumedSince.transition(.taskPaused(tag(1), resumeData: nil, eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(resumedSince.transition(.command(.resume), context: context)), ["presign 2"])
        XCTAssertEqual(describe(resumedSince.transition(.completed(tag(1), .success(done)), context: context)), [])
    }

    /// The state is waiting until bytes move, and while a retry waits; in progress while a task runs and its file is
    /// read.
    ///
    /// - Given: a new machine, on a context whose retry jitter is one half
    /// - When:
    ///    - it starts, resolves, presigns and makes its task; the task gets a 503; the retry is due, and its task
    ///      completes with 200
    /// - Then:
    ///    - it is waiting until its task runs, in progress while it runs, waiting until the retry's task runs, and in
    ///      progress while it reads the file
    ///
    func testTheStateIsWaitingUntilBytesMove() throws {
        var machine = makeMachine()
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.start, context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.presigned(tag(1), url), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.taskCreated(tag(1)), context: context)
        XCTAssertEqual(machine.progress.state, .inProgress)

        let unavailable = TaskResponse(statusCode: 503, file: URL(fileURLWithPath: "/tmp/unavailable.download"))
        _ = machine.transition(.completed(tag(1), .success(unavailable)), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        let due = TransferMachineContext(now: try XCTUnwrap(machine.deadline), date: context.date, retryPolicy: context.retryPolicy)
        XCTAssertEqual(describe(machine.transition(.due, context: due)), ["presign 2"])
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.presigned(tag(2), url), context: due)
        _ = machine.transition(.taskCreated(tag(2)), context: due)
        XCTAssertEqual(machine.progress.state, .inProgress)
        let done = TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(2), .success(done)), context: due)), ["read file 2"])
        XCTAssertEqual(machine.progress.state, .inProgress)
    }

    /// The retry deadline, which a `handleBackgroundEvents` call waits for, is the backoff's end while the download
    /// waits out a backoff, and there is none otherwise.
    ///
    /// - Given: a machine whose first task runs, on a context whose retry jitter is one half
    /// - When:
    ///    - the task gets a 503 at 0 s; the retry is due at 0.25 s
    /// - Then:
    ///    - there is no retry deadline while the task runs; after the 503 it is 0.25 s, as the deadline is; once `.due`
    ///      asks to presign attempt 2, there is none
    ///
    func testTheRetryDeadlineIsTheBackoffsEnd() {
        var machine = runningMachine()
        XCTAssertNil(machine.retryDeadline)

        let unavailable = TaskResponse(statusCode: 503, file: URL(fileURLWithPath: "/tmp/unavailable.download"))
        _ = machine.transition(.completed(tag(1), .success(unavailable)), context: context)
        XCTAssertEqual(machine.retryDeadline, seconds(0.25))
        XCTAssertEqual(machine.deadline, seconds(0.25))
        let due = TransferMachineContext(now: seconds(0.25), date: context.date, retryPolicy: context.retryPolicy)
        XCTAssertEqual(describe(machine.transition(.due, context: due)), ["presign 2"])

        XCTAssertNil(machine.retryDeadline)
    }

    /// A finished machine absorbs every event (T1, T2): it asks for nothing more, and its snapshot stays final.
    ///
    /// - Given: a machine whose running download was cancelled
    /// - When:
    ///    - it is given every kind of event, for its attempt
    /// - Then:
    ///    - the cancel was its one finish; nothing after it asks for anything, and the snapshot stays cancelled
    ///
    func testAFinishedMachineAbsorbsEveryEvent() {
        var machine = runningMachine()
        XCTAssertEqual(describe(machine.transition(.command(.cancel), context: context)), ["finish cancelled"])
        let final = machine.progress

        let events: [TransferEvent] = [
            .start,
            .command(.pause),
            .command(.resume),
            .command(.cancel),
            .fileInspected(UploadSource.Attributes(size: 10, modificationDate: Date(timeIntervalSinceReferenceDate: 0))),
            .inspectFailed(FixtureError()),
            .dataStaged(URL(fileURLWithPath: "/tmp/data")),
            .stageFailed(FixtureError()),
            .resolved(key: "public/other.jpg"),
            .resolveFailed(FixtureError()),
            .presigned(tag(1), url),
            .presignFailed(tag(1), FixtureError()),
            .taskCreated(tag(1)),
            .taskFailed(tag(1), FixtureError()),
            .progress(tag(1), bytes: 90, total: 100),
            .completed(tag(1), .success(TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/late.download")))),
            .taskPaused(tag(1), resumeData: nil, eTag: nil),
            .fileRead(tag(1), Data([1])),
            .readFailed(tag(1), FixtureError()),
            .fileMoved(tag(1), size: 1),
            .moveFailed(tag(1), FixtureError()),
            .created(key: "public/photo.jpg", uploadId: "mpu-1"),
            .createFailed(FixtureError()),
            .slotGranted,
            .partSliced(tag(1), URL(fileURLWithPath: "/tmp/part")),
            .sliceFailed(tag(1), FixtureError()),
            .uploadCompleted(eTag: "\"etag-1\"", versionId: nil),
            .completeFailed(FixtureError()),
            .due
        ]
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: context)), [], "\(event)")
        }

        XCTAssertEqual(final.state, .cancelled)
        XCTAssertEqual(machine.progress, final)
        XCTAssertNil(machine.deadline)
    }

    /// A range's size is its byte count, a single byte included, and one too large to count is `Int64.max`.
    ///
    /// - Given: the ranges 5...5, 0...999, 0...`Int64.max` and -1...10
    /// - When:
    ///    - their sizes are taken, and a machine of the one-byte range presigns
    /// - Then:
    ///    - the sizes are 1, 1,000, `Int64.max` and none; the one-byte range's request asks for `bytes=5-5`
    ///
    func testRangeSizes() {
        XCTAssertEqual(DownloadMachine.size(of: 5 ... 5), 1)
        XCTAssertEqual(DownloadMachine.size(of: 0 ... 999), 1_000)
        XCTAssertEqual(DownloadMachine.size(of: 0 ... .max), .max)
        XCTAssertNil(DownloadMachine.size(of: -1 ... 10))

        var machine = makeMachine(range: 5 ... 5)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 1, state: .waiting))
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        let actions = machine.transition(.presigned(tag(1), url), context: context)

        guard case .startTask(_, .download(let request))? = actions.first else {
            return XCTFail("Expected a download task: \(describe(actions))")
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=5-5")
    }

    // MARK: - A download to a local file

    /// Only a download to a local file asks for its record: once its key is known, when it pauses and resumes, and as it
    /// ends, before its finish (T3). A download into memory never does.
    ///
    /// - Given: a machine downloading to a local file, and one downloading into memory
    /// - When:
    ///    - each starts, resolves its key, runs its task, is paused, gets resume data, is resumed, runs the task made
    ///      from that data, which completes with 206, and then has its staged file moved, or read
    /// - Then:
    ///    - the first asks to persist a waiting record with its presign, a paused one when the resume data comes, a
    ///      waiting one with the task from that data, and a completed one before its finish, and it moves its file; the
    ///      second asks for the same, but reads its file and never asks to persist
    ///
    func testOnlyADownloadToAFileAsksForItsRecord() {
        var file = makeMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        var memory = makeMachine()
        let done = TaskResponse(
            statusCode: 206,
            headers: ["Content-Range": "bytes 50-99/100", "ETag": "\"etag-1\""],
            file: URL(fileURLWithPath: "/tmp/done.download")
        )
        let events: [TransferEvent] = [
            .start,
            .resolved(key: "public/photo.jpg"),
            .presigned(tag(1), url),
            .taskCreated(tag(1)),
            .command(.pause),
            .taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""),
            .command(.resume),
            .taskCreated(tag(2)),
            .completed(tag(2), .success(done))
        ]

        let fileActions = events.map { describe(file.transition($0, context: context)) }
        let memoryActions = events.map { describe(memory.transition($0, context: context)) }

        XCTAssertEqual(fileActions, [
            ["resolve key"],
            ["persist waiting", "presign 1"],
            ["start task 1"],
            ["resume task 1"],
            ["pause task 1"],
            ["persist paused"],
            ["persist waiting", "start task 2 from resume data"],
            ["resume task 2"],
            ["move file 2"]
        ])
        XCTAssertEqual(memoryActions, [
            ["resolve key"],
            ["presign 1"],
            ["start task 1"],
            ["resume task 1"],
            ["pause task 1"],
            [],
            ["start task 2 from resume data"],
            ["resume task 2"],
            ["read file 2"]
        ])
        XCTAssertEqual(describe(file.transition(.fileMoved(tag(2), size: 100), context: context)), ["persist completed", "finish completed"])
        XCTAssertEqual(describe(memory.transition(.fileRead(tag(2), Data(count: 100)), context: context)), ["finish completed"])
    }

    /// A download to a local file's records hold what a relaunch needs: the key, the file, the range and acceleration;
    /// the pinned `ETag` once a pause pinned it; the resume data only while paused; and the error it ended with.
    ///
    /// - Given: an accelerated machine downloading bytes 0 to 99 to a local file
    /// - When:
    ///    - it resolves and runs, is paused with resume data on `ETag: "etag-1"`, is resumed, and is cancelled while the
    ///      task made from that data runs
    /// - Then:
    ///    - its records are waiting, paused, waiting and cancelled, each a `downloadFile` of the key to the file, with
    ///      the range and acceleration; the `ETag` is in each from the pause on, the resume data only in the paused one,
    ///      and the cancelled one has the cancellation as its error
    ///
    func testItsRecordsHoldWhatARelaunchNeeds() {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        var machine = makeMachine(range: 0 ... 99, accelerate: true, destination: .file(local))
        let events: [TransferEvent] = [
            .start,
            .resolved(key: "public/photo.jpg"),
            .presigned(tag(1), url),
            .taskCreated(tag(1)),
            .command(.pause),
            .taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""),
            .command(.resume),
            .taskCreated(tag(2)),
            .command(.cancel)
        ]

        let written = events.flatMap { records(machine.transition($0, context: context)) }

        XCTAssertEqual(written.map(\.state), [.waiting, .paused, .waiting, .cancelled])
        for record in written {
            XCTAssertEqual(record.id, TransferID("download-1"))
            XCTAssertEqual(record.kind, .downloadFile)
            XCTAssertEqual(record.key, "public/photo.jpg")
            XCTAssertEqual(record.destination, local)
            XCTAssertEqual(record.bytesRange, 0 ... 99)
            XCTAssertTrue(record.useAccelerateEndpoint)
            XCTAssertFalse(record.delivered)
        }
        XCTAssertEqual(written.map(\.eTag), [nil, "\"etag-1\"", "\"etag-1\"", "\"etag-1\""])
        XCTAssertEqual(written.map(\.resumeData), [nil, resumeData("attempt 1"), nil, nil])
        XCTAssertEqual(written.map(\.lastError), [nil, nil, nil, StoredError(DownloadMachine.cancelled)])
    }

    /// A pause or a cancel while the staged file is moved asks for nothing: the move changes the app's file, which a
    /// cancel couldn't undo, so the download ends as the move does, after its terminal record.
    ///
    /// - Given: two machines downloading to a local file whose task completed with 200, so they move the staged file
    /// - When:
    ///    - each is paused and cancelled; then the first's file is moved, and the second's move fails
    /// - Then:
    ///    - the pause and the cancel ask for nothing, and leave each in progress; the first then asks to persist its
    ///      completed record and finishes completed, with 100 of 100 bytes; the second asks to persist its failed
    ///      record, with the `.localFile` error, and finishes with that error
    ///
    func testAPauseOrCancelWhileMovingAsksForNothing() {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        var moved = movingMachine(to: local)
        var unmoved = movingMachine(to: local)

        for command in [TransferCommand.pause, .cancel] {
            XCTAssertEqual(describe(moved.transition(.command(command), context: context)), [], "\(command)")
            XCTAssertEqual(describe(unmoved.transition(.command(command), context: context)), [], "\(command)")
        }
        XCTAssertEqual(moved.progress.state, .inProgress)
        XCTAssertEqual(unmoved.progress.state, .inProgress)
        let finished = moved.transition(.fileMoved(tag(1), size: 100), context: context)
        let failed = unmoved.transition(.moveFailed(tag(1), DownloadDestination.Failure.missingDirectory), context: context)

        XCTAssertEqual(describe(finished), ["persist completed", "finish completed"])
        XCTAssertEqual(moved.progress, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
        XCTAssertEqual(describe(failed), ["persist failed", "finish localFile"])
        let error = DownloadDestination.failure(DownloadDestination.Failure.missingDirectory)
        XCTAssertEqual(records(failed).first?.lastError, StoredError(error))
    }

    /// A download to a local file paused before its task runs, while it presigns, waits to retry or makes its task from
    /// resume data, saves its paused record at once; one made from resume data keeps that data in it.
    ///
    /// - Given: three machines downloading to a local file: one presigning its first attempt; one whose first task got
    ///   a 503, so it waits to retry; and one paused with resume data on `ETag: "etag-1"` and resumed, so its second
    ///   task is being made from that data
    /// - When:
    ///    - each is paused
    /// - Then:
    ///    - each shows paused, with no deadline, and asks only to persist its paused record; the first two records have
    ///      no resume data, and the third has the resume data and the pinned `ETag`
    ///
    func testAFileDownloadPausedBeforeItsTaskRunsSavesItsRecord() throws {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        var presigning = makeMachine(destination: .file(local))
        _ = presigning.transition(.start, context: context)
        XCTAssertEqual(describe(presigning.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist waiting", "presign 1"])
        var backingOff = runningMachine(destination: .file(local))
        let unavailable = TaskResponse(statusCode: 503, file: URL(fileURLWithPath: "/tmp/unavailable.download"))
        XCTAssertEqual(describe(backingOff.transition(.completed(tag(1), .success(unavailable)), context: context)), [])
        XCTAssertNotNil(backingOff.deadline)
        var starting = runningMachine(destination: .file(local))
        _ = starting.transition(.command(.pause), context: context)
        _ = starting.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(starting.transition(.command(.resume), context: context)), ["persist waiting", "start task 2 from resume data"])

        let pauses = [
            presigning.transition(.command(.pause), context: context),
            backingOff.transition(.command(.pause), context: context),
            starting.transition(.command(.pause), context: context)
        ]

        for (actions, machine) in zip(pauses, [presigning, backingOff, starting]) {
            XCTAssertEqual(describe(actions), ["persist paused"])
            XCTAssertEqual(machine.progress.state, .paused)
            XCTAssertNil(machine.deadline)
        }
        let saved = try pauses.map { try XCTUnwrap(records($0).first) }
        XCTAssertEqual(saved.map(\.state), [.paused, .paused, .paused])
        XCTAssertEqual(saved.map(\.resumeData), [nil, nil, resumeData("attempt 1")])
        XCTAssertEqual(saved.map(\.eTag), [nil, nil, "\"etag-1\""])
    }

    /// A download to a local file resumed before its paused task's resume data comes saves its record once that data
    /// starts the next attempt: waiting, with the pinned `ETag`, and without the data, which the new task takes over.
    ///
    /// - Given: a machine downloading to a local file whose first task runs
    /// - When:
    ///    - it is paused, then resumed, then told its task was cancelled with resume data on `ETag: "etag-1"`
    /// - Then:
    ///    - the pause asks for the resume data and the resume for nothing; the resume data asks to persist a waiting
    ///      record with the pinned `ETag` and no resume data, and starts attempt 2 from that data
    ///
    func testAFileDownloadResumedBeforeItsResumeDataSavesItOnceItComes() throws {
        var machine = runningMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["pause task 1"])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        let actions = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)

        XCTAssertEqual(describe(actions), ["persist waiting", "start task 2 from resume data"])
        let record = try XCTUnwrap(records(actions).first)
        XCTAssertEqual(record.state, .waiting)
        XCTAssertEqual(record.eTag, "\"etag-1\"")
        XCTAssertNil(record.resumeData)
    }

    /// A ranged download to a local file saves the whole object's size in its completed record, not the range's.
    ///
    /// - Given: a machine downloading bytes 100 to 199 to a local file, whose task completed with 206 and
    ///   `Content-Range: bytes 100-199/5000`
    /// - When:
    ///    - its 100 bytes are moved to the local file
    /// - Then:
    ///    - it asks to persist its completed record, with size 5,000 and the range, before its finish, and the final
    ///      snapshot is 100 of 100 bytes
    ///
    func testARangedFileDownloadsRecordHasTheObjectsSize() throws {
        var machine = runningMachine(range: 100 ... 199, destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        let done = TaskResponse(
            statusCode: 206,
            headers: ["Content-Range": "bytes 100-199/5000"],
            file: URL(fileURLWithPath: "/tmp/done.download")
        )
        XCTAssertEqual(describe(machine.transition(.completed(tag(1), .success(done)), context: context)), ["move file 1"])

        let actions = machine.transition(.fileMoved(tag(1), size: 100), context: context)

        XCTAssertEqual(describe(actions), ["persist completed", "finish completed"])
        let record = try XCTUnwrap(records(actions).first)
        XCTAssertEqual(record.size, 5_000)
        XCTAssertEqual(record.bytesRange, 100 ... 199)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A local URL no file can be moved to fails the download as it starts, before its key is known, so nothing is saved
    /// and the path never resolves.
    ///
    /// - Given: a machine downloading to an `https` URL
    /// - When:
    ///    - it starts
    /// - Then:
    ///    - it finishes with `.validation` at once, asking for no key and no record
    ///
    func testAnInvalidLocalURLFailsAsItStarts() throws {
        var machine = try makeMachine(destination: .file(XCTUnwrap(URL(string: "https://example.com/photo.jpg"))))

        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["finish validation"])
        XCTAssertEqual(machine.progress.state, .failed)
    }

    // MARK: - Helpers

    private func makeMachine(
        range: ClosedRange<Int64>? = nil,
        accelerate: Bool = false,
        destination: DownloadMachine.Destination = .memory
    ) -> DownloadMachine {
        DownloadMachine(
            id: TransferID("download-1"),
            path: .fromString("public/photo.jpg"),
            target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            accelerate: accelerate,
            range: range,
            destination: destination
        )
    }

    /// A machine downloading to `local` whose first task completed with 200, so it moves the staged file.
    private func movingMachine(to local: URL) -> DownloadMachine {
        var machine = runningMachine(destination: .file(local))
        let done = TaskResponse(statusCode: 200, headers: ["Content-Length": "100"], file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(1), .success(done)), context: context)), ["move file 1"])
        return machine
    }

    /// The records `actions` asks to persist.
    private func records(_ actions: [TransferAction]) -> [TransferRecord] {
        actions.compactMap { action in
            guard case .persist(let record) = action else {
                return nil
            }
            return record
        }
    }

    /// A machine whose first attempt's task runs; one downloading to a local file has written its first record.
    private func runningMachine(
        range: ClosedRange<Int64>? = nil,
        destination: DownloadMachine.Destination = .memory
    ) -> DownloadMachine {
        var machine = makeMachine(range: range, destination: destination)
        let firstRecord = destination == .memory ? [] : ["persist waiting"]
        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), firstRecord + ["presign 1"])
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: context)), ["resume task 1"])
        return machine
    }

    private func tag(_ attempt: Int) -> TaskTag {
        TaskTag(transfer: TransferID("download-1"), part: 0, attempt: attempt)
    }

    /// Fails unless each of `events` asks `machine` for nothing and leaves its snapshot as it was.
    private func assertIgnored(
        _ events: [TransferEvent],
        by machine: inout DownloadMachine,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let before = machine.progress
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: context)), [], "\(event)", file: file, line: line)
            XCTAssertEqual(machine.progress, before, "\(event)", file: file, line: line)
        }
    }

    /// Each action as "inspect file", "resolve key", "presign 1", "start task 1", "start task 2 from resume data",
    /// "resume task 1", "pause task 1", "cancel task 1", "read file 1", "move file 1", "persist <state>",
    /// "finish completed" or "finish <S3Error case>".
    private func describe(_ actions: [TransferAction]) -> [String] {
        actions.map { action in
            switch action {
            case .inspectFile:
                "inspect file"
            case .resolveKey:
                "resolve key"
            case .presign(let tag, _):
                "presign \(tag.attempt)"
            case .startTask(let tag, .resumeDownload):
                "start task \(tag.attempt) from resume data"
            case .startTask(let tag, _):
                "start task \(tag.attempt)"
            case .resumeTask(let tag):
                "resume task \(tag.attempt)"
            case .pauseTask(let tag):
                "pause task \(tag.attempt)"
            case .cancelTask(let tag):
                "cancel task \(tag.attempt)"
            case .readFile(let tag, _):
                "read file \(tag.attempt)"
            case .moveFile(let tag, _, _):
                "move file \(tag.attempt)"
            case .persist(let record):
                "persist \(record.state.storedName)"
            case .finish(.success):
                "finish completed"
            case .finish(.failure(let error)):
                "finish \(error.caseName)"
            case .stageData, .createUpload, .slicePart, .presignPart, .stopTask, .removeFile, .completeUpload, .abortUpload,
                 .persistPart, .listParts, .headObject:
                // Only `uploadData` and a multipart upload ask for these.
                "unexpected \(action)"
            }
        }
    }
}
