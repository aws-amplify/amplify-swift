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

    /// A task being made from resume data when the download is paused is cancelled for its resume data once made, as a
    /// running one is, since a plain cancel may spend the data it was made from; the resume uses what that cancel gave,
    /// else the data the task was made from.
    ///
    /// - Given: machines pinned to `ETag: "etag-1"` whose second attempt is a task being made from resume data
    /// - When:
    ///    - each is paused, the task is made, and its cancel for resume data gives "attempt 2" for one and none for the
    ///      other, with no `ETag`; then each is resumed
    /// - Then:
    ///    - the pause asks for nothing and shows paused; the task, once made, is paused for its resume data; the pause
    ///      result asks for nothing and keeps the pin; the resumes make attempt 3 from "attempt 2", and from
    ///      "attempt 1"
    ///
    func testATaskMadeFromResumeDataIsPausedForItsResumeData() {
        for (given, expected) in [(resumeData("attempt 2"), resumeData("attempt 2")), (nil, resumeData("attempt 1"))] {
            var machine = runningMachine()
            _ = machine.transition(.command(.pause), context: context)
            _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
            XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])

            XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), [])
            XCTAssertEqual(machine.progress.state, .paused)
            XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["pause task 2"])
            XCTAssertEqual(describe(machine.transition(.taskPaused(tag(2), resumeData: given, eTag: nil), context: context)), [])
            XCTAssertEqual(machine.eTag, "\"etag-1\"")
            let actions = machine.transition(.command(.resume), context: context)

            XCTAssertEqual(describe(actions), ["start task 3 from resume data"])
            guard case .startTask(_, .resumeDownload(let resumed))? = actions.first else {
                return XCTFail("Expected a task from resume data: \(describe(actions))")
            }
            XCTAssertEqual(resumed, expected)
        }
    }

    /// A pause and a resume before a task from resume data is made run that task once made, counting failures from none
    /// again.
    ///
    /// - Given: a machine whose second attempt is a task being made from resume data, on a context whose retry jitter
    ///   is one half
    /// - When:
    ///    - it is paused and resumed, then the task is made; the task gets a 503
    /// - Then:
    ///    - the resume asks for nothing; the made task is resumed, and the machine is in progress; after the 503 it
    ///      waits 0.25 s, the first backoff
    ///
    func testAPauseAndResumeBeforeATaskFromResumeDataIsMadeRunsIt() throws {
        var machine = runningMachine()
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        XCTAssertEqual(machine.progress.state, .inProgress)
        let unavailable = TaskResponse(statusCode: 503, file: URL(fileURLWithPath: "/tmp/unavailable.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(2), .success(unavailable)), context: context)), [])

        XCTAssertEqual(machine.deadline, seconds(0.25))
    }

    /// Resume data the session refuses while its task is paused leaves the download paused, without the data, which is
    /// discarded: the resume downloads the range again; one resumed meanwhile does so at once.
    ///
    /// - Given: machines whose second attempt is a task being made from resume data, paused, and for the second one
    ///   resumed again
    /// - When:
    ///    - the session refuses the resume data
    /// - Then:
    ///    - each discards the data with a task of attempt 0; the first stays paused, and its resume presigns attempt 3;
    ///      the second presigns attempt 3 at once
    ///
    func testRefusedResumeDataWhilePausingLeavesItPaused() {
        for resumes in [false, true] {
            var machine = runningMachine()
            _ = machine.transition(.command(.pause), context: context)
            _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
            _ = machine.transition(.command(.resume), context: context)
            _ = machine.transition(.command(.pause), context: context)
            if resumes {
                _ = machine.transition(.command(.resume), context: context)
            }

            let refused = machine.transition(.taskFailed(tag(2), LiveSession.unreadableResumeData), context: context)

            if resumes {
                XCTAssertEqual(describe(refused), ["start task 0 from resume data", "presign 3"])
            } else {
                XCTAssertEqual(describe(refused), ["start task 0 from resume data"])
                XCTAssertEqual(machine.progress.state, .paused)
                XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["presign 3"])
            }
            XCTAssertNil(machine.resumeData)
        }
    }

    /// Events of an earlier attempt change nothing (T5), each given in the phase that handles its kind, where only the
    /// attempt tells them apart.
    ///
    /// - Given: a machine walked through attempts 2 and 3, by pausing and resuming while attempt 1 presigned and made
    ///   its task, and again while attempt 2 ran
    /// - When:
    ///    - attempt 1's URL and presign failure arrive while attempt 2 presigns, its task and task failure while
    ///      attempt 2's task is made, its progress and completion while attempt 2 runs, its pause result while attempt 2
    ///      pauses, and attempt 2's read results while attempt 3's file is read; and, for another machine whose
    ///      attempt 2 is a task from resume data paused before it is made, attempt 1's task and task failure then
    /// - Then:
    ///    - none asks for anything or changes the snapshot, the stale pause result pins no version and keeps no resume
    ///      data, and each current attempt then goes on as if they hadn't come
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
        // A stale pause result pins nothing and keeps nothing, which the snapshot can't show.
        XCTAssertNil(machine.eTag)
        XCTAssertNil(machine.resumeData)

        _ = machine.transition(.taskPaused(tag(2), resumeData: nil, eTag: nil), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["presign 3"])
        _ = machine.transition(.presigned(tag(3), url), context: context)
        _ = machine.transition(.taskCreated(tag(3)), context: context)
        let done = TaskResponse(statusCode: 200, file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(3), .success(done)), context: context)), ["read file 3"])
        assertIgnored([.fileRead(tag(2), Data([1])), .readFailed(tag(2), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.fileRead(tag(3), Data([1, 2])), context: context)), ["finish completed"])

        var resumed = runningMachine()
        _ = resumed.transition(.command(.pause), context: context)
        _ = resumed.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(resumed.transition(.command(.resume), context: context)), ["start task 2 from resume data"])
        XCTAssertEqual(describe(resumed.transition(.command(.pause), context: context)), [])
        assertIgnored([.taskCreated(tag(1)), .taskFailed(tag(1), FixtureError())], by: &resumed)
        XCTAssertEqual(describe(resumed.transition(.taskCreated(tag(2)), context: context)), ["pause task 2"])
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

    /// A failure's resume data of another version than the pinned one is discarded, as a pause's is, since URLSession
    /// may have joined two versions' bytes; a failure's data with no response keeps the pin and is used.
    ///
    /// - Given: machines paused on `ETag: "etag-1"` with resume data, resumed from it, on a context whose retry jitter
    ///   is one half
    /// - When:
    ///    - the task from the resume data fails as a lost connection does, with resume data and `ETag: "etag-2"` for
    ///      one machine and no `ETag` for the other, and the retry is due
    /// - Then:
    ///    - the first discards the failure's data with a task of attempt 0, and presigns attempt 3; the second keeps
    ///      it, and makes attempt 3 from it, still pinned to `"etag-1"`
    ///
    func testAFailuresResumeDataOfAnotherVersionIsDropped() throws {
        let cases: [(String?, [String], String)] = [
            ("\"etag-2\"", ["start task 0 from resume data"], "presign 3"),
            (nil, [], "start task 3 from resume data")
        ]
        for (failedETag, discards, expected) in cases {
            var machine = runningMachine()
            _ = machine.transition(.command(.pause), context: context)
            _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
            XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])
            XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])

            let failure = interrupted(.networkConnectionLost, resumeData: resumeData("failure 2"), eTag: failedETag)
            XCTAssertEqual(describe(machine.transition(.completed(tag(2), failure), context: context)), discards)
            let due = TransferMachineContext(now: try XCTUnwrap(machine.deadline), date: context.date, retryPolicy: context.retryPolicy)
            let actions = machine.transition(.due, context: due)

            XCTAssertEqual(describe(actions), [expected], "\(String(describing: failedETag))")
            XCTAssertEqual(machine.eTag, "\"etag-1\"")
            if case .startTask(_, .resumeDownload(let data))? = actions.first {
                XCTAssertEqual(data, resumeData("failure 2"))
            }
        }
    }

    /// Resume data with no version to pin, from a pause of a task that had no response yet or a failure without one,
    /// is discarded, since a resumed response couldn't be checked against the paused bytes' version: the download
    /// downloads the range again.
    ///
    /// - Given: running machines with nothing pinned, on a context whose retry jitter is one half
    /// - When:
    ///    - one is paused, its task giving resume data with no `ETag`, and resumed; the other's task fails as a lost
    ///      connection does, with resume data and no `ETag`, and its retry is due
    /// - Then:
    ///    - each discards its data with a task of attempt 0; the resume and the retry presign attempt 2, with nothing
    ///      pinned
    ///
    func testResumeDataWithoutAVersionToPinIsDiscarded() throws {
        var paused = runningMachine()
        _ = paused.transition(.command(.pause), context: context)
        let pausedActions = paused.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: nil), context: context)
        XCTAssertEqual(describe(pausedActions), ["start task 0 from resume data"])
        XCTAssertEqual(discarded(by: pausedActions), [resumeData("attempt 1")])
        XCTAssertEqual(describe(paused.transition(.command(.resume), context: context)), ["presign 2"])

        var failing = runningMachine()
        let failed = failing.transition(.completed(tag(1), interrupted(.networkConnectionLost, resumeData: resumeData("failure 1"))), context: context)
        XCTAssertEqual(describe(failed), ["start task 0 from resume data"])
        XCTAssertEqual(discarded(by: failed), [resumeData("failure 1")])
        let due = TransferMachineContext(now: try XCTUnwrap(failing.deadline), date: context.date, retryPolicy: context.retryPolicy)
        XCTAssertEqual(describe(failing.transition(.due, context: due)), ["presign 2"])
        XCTAssertNil(failing.eTag)
    }

    /// A resumed 200 of another version without a range is the download's one restart for a changed object, which it
    /// then pins; a resumed 206 of another version, which joined two versions' bytes, and a 200 for a range are not.
    ///
    /// - Given: machines pinned to `ETag: "etag-1"`, whose second task, made from resume data, runs; one of
    ///   `.closed(0...999)`; and one whose second task is being paused
    /// - When:
    ///    - the task completes with 200 and `ETag: "etag-2"`, with 206 and that `ETag`, and, for the ranged machine,
    ///      with that 200; and the paused task's completion is that 200
    /// - Then:
    ///    - the first 200 is read, pinning `"etag-2"` as the one restart; the 206 and the ranged 200 make the third
    ///      attempt a presign; the paused task's 200 is read too
    ///
    func testAResumedWhole200OfAnotherVersionIsTheOneRestart() {
        let whole = TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-2\""], file: URL(fileURLWithPath: "/tmp/new.download"))
        let joined = TaskResponse(statusCode: 206, headers: ["ETag": "\"etag-2\""], file: URL(fileURLWithPath: "/tmp/joined.download"))
        let cases: [(S3ByteRange?, TaskResponse, String)] = [(nil, whole, "read file 2"), (nil, joined, "presign 3"), (.closed(0 ... 999), whole, "presign 3")]
        for (range, response, expected) in cases {
            var machine = resumedMachine(range: range)

            XCTAssertEqual(describe(machine.transition(.completed(tag(2), .success(response)), context: context)), [expected], "\(response.statusCode) \(String(describing: range))")
            XCTAssertEqual(machine.eTag, expected == "read file 2" ? "\"etag-2\"" : "\"etag-1\"")
            XCTAssertEqual(machine.hasRestarted, expected == "read file 2")
        }

        var pausing = resumedMachine(range: nil)
        XCTAssertEqual(describe(pausing.transition(.command(.pause), context: context)), ["pause task 2"])
        XCTAssertEqual(describe(pausing.transition(.completed(tag(2), .success(whole)), context: context)), ["read file 2"])
        XCTAssertEqual(pausing.eTag, "\"etag-2\"")
    }

    /// Resume data the download lets go of is discarded: a task made from it, tagged attempt 0, which the coordinator
    /// cancels as one nothing resumes, so URLSession deletes the bytes it kept. Resume data a task is being made from
    /// isn't, since that task's cancel releases it.
    ///
    /// - Given: machines with resume data: paused; pausing a resumed task pinned to `ETag: "etag-1"`; making a task
    ///   from it; and running fresh attempts that fail with resume data, on a context whose retry jitter is one half
    /// - When:
    ///    - the paused one is cancelled; the pausing one's pause result gives resume data of `ETag: "etag-2"`; the
    ///      starting one is cancelled, and in another the session refuses its task; and the running one's fourth
    ///      timed-out attempt fails with resume data
    /// - Then:
    ///    - the cancel discards "attempt 1", then finishes; the pause discards "attempt 2" and stays paused; the
    ///      starting cancel only finishes, and the refusal discards "attempt 1", then presigns attempt 3; the fourth
    ///      failure discards "failure 4", then finishes failed
    ///
    func testResumeDataTheDownloadLetsGoOfIsDiscarded() throws {
        var paused = resumedMachine(range: nil)
        _ = paused.transition(.command(.pause), context: context)
        _ = paused.transition(.taskPaused(tag(2), resumeData: resumeData("attempt 2"), eTag: "\"etag-1\""), context: context)
        let cancelled = paused.transition(.command(.cancel), context: context)
        XCTAssertEqual(describe(cancelled), ["start task 0 from resume data", "finish cancelled"])
        XCTAssertEqual(discarded(by: cancelled), [resumeData("attempt 2")])

        var pausing = resumedMachine(range: nil)
        _ = pausing.transition(.command(.pause), context: context)
        let otherVersion = pausing.transition(.taskPaused(tag(2), resumeData: resumeData("attempt 2"), eTag: "\"etag-2\""), context: context)
        XCTAssertEqual(describe(otherVersion), ["start task 0 from resume data"])
        XCTAssertEqual(discarded(by: otherVersion), [resumeData("attempt 2")])
        XCTAssertEqual(pausing.progress.state, .paused)

        for refuses in [false, true] {
            var starting = runningMachine()
            _ = starting.transition(.command(.pause), context: context)
            _ = starting.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
            XCTAssertEqual(describe(starting.transition(.command(.resume), context: context)), ["start task 2 from resume data"])
            if refuses {
                let refused = starting.transition(.taskFailed(tag(2), LiveSession.unreadableResumeData), context: context)
                XCTAssertEqual(describe(refused), ["start task 0 from resume data", "presign 3"])
                XCTAssertEqual(discarded(by: refused), [resumeData("attempt 1")])
            } else {
                XCTAssertEqual(describe(starting.transition(.command(.cancel), context: context)), ["finish cancelled"])
            }
        }

        var failing = runningMachine()
        var now: UInt64 = 0
        var last: [TransferAction] = []
        for attempt in 1 ... 4 {
            let timedOut = interrupted(.timedOut, resumeData: resumeData("failure \(attempt)"), eTag: "\"etag-1\"")
            last = failing.transition(.completed(tag(attempt), timedOut), context: TransferMachineContext(now: now, date: context.date, retryPolicy: context.retryPolicy))
            guard attempt < 4 else {
                break
            }
            now = try XCTUnwrap(failing.deadline)
            let due = TransferMachineContext(now: now, date: context.date, retryPolicy: context.retryPolicy)
            XCTAssertEqual(describe(failing.transition(.due, context: due)), ["start task \(attempt + 1) from resume data"])
            XCTAssertEqual(describe(failing.transition(.taskCreated(tag(attempt + 1)), context: due)), ["resume task \(attempt + 1)"])
        }
        XCTAssertEqual(describe(last), ["start task 0 from resume data", "finish unknown"])
        XCTAssertEqual(discarded(by: last), [resumeData("failure 4")])
    }

    /// A paused task's own 2xx completion, which comes when the task finished before the pause could cancel it, is
    /// taken if it is of the pinned version (T7), even after a resume started the next attempt, which is then
    /// cancelled; an error, or another version, is not.
    ///
    /// - Given: machines whose running task is paused
    /// - When:
    ///    - one gets a 503, then a 200, for the paused task before its pause result; one gets a 200 after a pause
    ///      result without resume data; one, resumed from resume data on `ETag: "etag-1"`, gets a 200 of `"etag-2"`
    ///      after such a pause result; and two get a 200 after they were resumed again, while the next attempt
    ///      presigns, and once its task runs
    /// - Then:
    ///    - the 503 asks for nothing, and each 200 of the pinned version is read; the 200 of `"etag-2"` asks for
    ///      nothing and leaves it paused, its resume presigning; the 200s after the resume are read, the second after
    ///      it cancels the next attempt's task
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
        XCTAssertEqual(describe(resumedSince.transition(.completed(tag(1), .success(done)), context: context)), ["read file 1"])
        XCTAssertEqual(describe(resumedSince.transition(.presigned(tag(2), url), context: context)), [])

        var runningSince = runningMachine()
        _ = runningSince.transition(.command(.pause), context: context)
        _ = runningSince.transition(.command(.resume), context: context)
        XCTAssertEqual(describe(runningSince.transition(.taskPaused(tag(1), resumeData: nil, eTag: "\"etag-1\""), context: context)), ["presign 2"])
        _ = runningSince.transition(.presigned(tag(2), url), context: context)
        XCTAssertEqual(describe(runningSince.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        XCTAssertEqual(describe(runningSince.transition(.completed(tag(1), .success(done)), context: context)), ["cancel task 2", "read file 1"])
    }

    /// The state is waiting until a task is resumed, and while a retry waits; in progress while a task runs, before its
    /// first byte too, and while its file is read.
    ///
    /// - Given: a new machine, on a context whose retry jitter is one half
    /// - When:
    ///    - it starts, resolves, presigns and makes its task; the task gets a 503; the retry is due, and its task
    ///      completes with 200
    /// - Then:
    ///    - it is waiting until its task runs, in progress while it runs, waiting until the retry's task runs, and in
    ///      progress while it reads the file
    ///
    func testTheStateIsWaitingUntilATaskIsResumed() throws {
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
            .due
        ]
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: context)), [], "\(event)")
        }

        XCTAssertEqual(final.state, .cancelled)
        XCTAssertEqual(machine.progress, final)
        XCTAssertNil(machine.deadline)
    }

    /// A closed range's size is its byte count, a single byte included, and one too large to count is `Int64.max`; a
    /// range from an offset has none, and its header leaves the end open.
    ///
    /// - Given: the ranges `.closed(5...5)`, `.closed(0...999)`, `.closed(0...Int64.max)`, `.closed(-1...10)`,
    ///   `.from(1_024)` and `.from(-1)`
    /// - When:
    ///    - their first bytes, sizes and header values are taken, and machines of the one-byte range and of
    ///      `.from(1_024)` presign
    /// - Then:
    ///    - the first bytes are 5, 0, 0, -1, 1,024 and -1; the sizes are 1, 1,000, `Int64.max`, none, none and none;
    ///      the one-byte range's machine starts at 0 of 1 and asks for `bytes=5-5`, and the other at 0 of an unknown
    ///      total and asks for `bytes=1024-`
    ///
    func testRangeSizesAndHeaders() {
        let ranges: [S3ByteRange] = [.closed(5 ... 5), .closed(0 ... 999), .closed(0 ... .max), .closed(-1 ... 10), .from(1_024), .from(-1)]
        XCTAssertEqual(ranges.map(\.lowerBound), [5, 0, 0, -1, 1_024, -1])
        XCTAssertEqual(ranges.map(\.size), [1, 1_000, .max, nil, nil, nil])
        XCTAssertEqual(ranges.map(\.headerValue), [
            "bytes=5-5", "bytes=0-999", "bytes=0-9223372036854775807", "bytes=-1-10", "bytes=1024-", "bytes=-1-"
        ])

        for (range, total, header) in [(S3ByteRange.closed(5 ... 5), 1, "bytes=5-5"), (.from(1_024), nil, "bytes=1024-")] as [(S3ByteRange, Int64?, String)] {
            var machine = makeMachine(range: range)
            XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: total, state: .waiting))
            _ = machine.transition(.start, context: context)
            _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
            let actions = machine.transition(.presigned(tag(1), url), context: context)

            guard case .startTask(_, .download(let request))? = actions.first else {
                return XCTFail("Expected a download task: \(describe(actions))")
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), header)
        }
    }

    // MARK: - Helpers

    private func makeMachine(range: S3ByteRange? = nil) -> DownloadMachine {
        DownloadMachine(
            id: TransferID("download-1"),
            path: .fromString("public/photo.jpg"),
            target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            accelerate: false,
            range: range
        )
    }

    /// A machine of `range` whose first attempt's task runs.
    private func runningMachine(range: S3ByteRange? = nil) -> DownloadMachine {
        var machine = makeMachine(range: range)
        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["presign 1"])
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: context)), ["resume task 1"])
        return machine
    }

    /// A machine of `range` paused on `ETag: "etag-1"` with resume data, whose second task, made from that data, runs.
    private func resumedMachine(range: S3ByteRange?) -> DownloadMachine {
        var machine = runningMachine(range: range)
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["start task 2 from resume data"])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        return machine
    }

    /// The resume data of each task of attempt 0 that `actions` make: the data they discard.
    private func discarded(by actions: [TransferAction]) -> [Data] {
        actions.compactMap { action in
            guard case .startTask(let tag, .resumeDownload(let data)) = action, tag.attempt == 0 else {
                return nil
            }
            return data
        }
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

    /// Each action as "resolve key", "presign 1", "start task 1", "start task 2 from resume data", "resume task 1",
    /// "pause task 1", "cancel task 1", "read file 1", "persist", "finish completed" or "finish <S3Error case>".
    private func describe(_ actions: [TransferAction]) -> [String] {
        actions.map { action in
            switch action {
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
            case .persist:
                "persist"
            case .finish(.success):
                "finish completed"
            case .finish(.failure(let error)):
                "finish \(error.caseName)"
            }
        }
    }
}
