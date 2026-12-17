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
            .fileInspected(UploadSource.Attributes(size: 10, modificationDate: Date(timeIntervalSinceReferenceDate: 0), inode: 1)),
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
            .uploadCompleted(eTag: "\"etag-1\"", versionID: nil),
            .completeFailed(FixtureError()),
            .objectHeaded(MultipartFixture.object(parts: 1, size: 1)),
            .headFailed(FixtureError()),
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

    // MARK: - A download to a local file

    /// Only a download to a local file asks for its record: once its key is known, when it pauses and resumes, and as it
    /// ends, before its finish (T3). A download into memory never does.
    ///
    /// - Given: a machine downloading to a local file, and one downloading into memory
    /// - When:
    ///    - each starts, resolves its key, runs its task, is paused, gets resume data, is resumed, runs the task made
    ///      from that data, which completes with 206, and then has its staged file moved, or read
    /// - Then:
    ///    - the first asks to persist a waiting record with its presign, a paused one with the pause and another when
    ///      the resume data comes, a waiting one with the task from that data, and a completed one before its finish,
    ///      and it moves its file; the second asks for the same, but reads its file and never asks to persist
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
            ["persist paused", "pause task 1"],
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
    ///    - its records are waiting, paused at the pause, paused with the resume data, waiting and cancelled, each a
    ///      `downloadFile` of the key to the file, with the range and acceleration; the `ETag` is in each from the
    ///      resume data's on, the resume data only in that one, and the cancelled one has the cancellation as its error
    ///
    func testItsRecordsHoldWhatARelaunchNeeds() {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        var machine = makeMachine(range: .closed(0 ... 99), accelerate: true, destination: .file(local))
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

        XCTAssertEqual(written.map(\.state), [.waiting, .paused, .paused, .waiting, .cancelled])
        for record in written {
            XCTAssertEqual(record.id, TransferID("download-1"))
            XCTAssertEqual(record.kind, .downloadFile)
            XCTAssertEqual(record.key, "public/photo.jpg")
            XCTAssertEqual(record.destination, local)
            XCTAssertEqual(record.bytesRange, .closed(0 ... 99))
            XCTAssertTrue(record.useAccelerateEndpoint)
            XCTAssertFalse(record.delivered)
        }
        XCTAssertEqual(written.map(\.eTag), [nil, nil, "\"etag-1\"", "\"etag-1\"", "\"etag-1\""])
        XCTAssertEqual(written.map(\.resumeData), [nil, nil, resumeData("attempt 1"), nil, nil])
        XCTAssertEqual(written.map(\.lastError), [nil, nil, nil, nil, StoredError(DownloadMachine.cancelled)])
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

    /// A download to a local file whose paused task had finished first moves that task's file once its 2xx completion
    /// comes, even after a resume started the next attempt, whose running task is then cancelled, as one into memory
    /// does when it reads the file.
    ///
    /// - Given: a machine downloading to a local file whose task was paused, resumed, then cancelled without resume
    ///   data on `ETag: "etag-1"`, so its next attempt's task runs
    /// - When:
    ///    - the first task's 200 of `"etag-1"` comes
    /// - Then:
    ///    - it cancels the second task and moves the first task's file
    ///
    func testAFileDownloadTakesAFinishedTasksResultOverItsNewerAttempt() {
        var machine = runningMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.command(.resume), context: context)
        let resumed = machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(resumed), ["persist waiting", "presign 2"])
        _ = machine.transition(.presigned(tag(2), url), context: context)
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        let done = TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-1\""], file: URL(fileURLWithPath: "/tmp/done.download"))

        XCTAssertEqual(describe(machine.transition(.completed(tag(1), .success(done)), context: context)), ["cancel task 2", "move file 1"])
        XCTAssertEqual(machine.progress.state, .inProgress)
    }

    /// A download to a local file paused before its task runs saves its paused record at once, while it presigns, waits
    /// to retry or makes its task from resume data; the last keeps the data its task is made from, and once that task is
    /// made, cancelled for its data as a running task is, saves its record again with the new data.
    ///
    /// - Given: three machines downloading to a local file: one presigning its first attempt; one whose first task got
    ///   a 503, so it waits to retry; and one paused with resume data on `ETag: "etag-1"` and resumed, so its second
    ///   task is being made from that data
    /// - When:
    ///    - each is paused; the third's task is then made, and cancelled with new resume data
    /// - Then:
    ///    - each shows paused, with no deadline, and asks only to persist its paused record; the first two records have
    ///      no resume data, and the third has the data its task is made from and the pinned `ETag`; the made task is
    ///      then paused, and its resume data asks to persist the paused record again, with that data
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
        var starting = startingFileMachine(to: local)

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
        XCTAssertEqual(describe(starting.transition(.taskCreated(tag(2)), context: context)), ["pause task 2"])
        let paused = starting.transition(.taskPaused(tag(2), resumeData: resumeData("attempt 2"), eTag: nil), context: context)
        XCTAssertEqual(describe(paused), ["persist paused"])
        let record = try XCTUnwrap(records(paused).first)
        XCTAssertEqual(record.resumeData, resumeData("attempt 2"))
        XCTAssertEqual(record.eTag, "\"etag-1\"")
    }

    /// A download to a local file whose resume data the session refuses while its task is paused saves its record
    /// without that data: paused, or, if resumed meanwhile, waiting as it presigns its next attempt.
    ///
    /// - Given: two machines downloading to a local file whose second attempt is a task being made from resume data on
    ///   `ETag: "etag-1"`, each paused, which saves its paused record, and the second resumed again, which saves its
    ///   waiting one
    /// - When:
    ///    - the session refuses the resume data
    /// - Then:
    ///    - each discards the data with a task of attempt 0; the first persists its paused record again, and the second
    ///      its waiting one, then presigns attempt 3; both records keep the pinned `ETag`, with no resume data
    ///
    func testAFileDownloadWhoseResumeDataIsRefusedWhilePausingSavesItsRecord() throws {
        for resumes in [false, true] {
            var machine = startingFileMachine(to: URL(fileURLWithPath: "/tmp/photo.jpg"))
            XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused"])
            if resumes {
                XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting"])
            }

            let refused = machine.transition(.taskFailed(tag(2), LiveSession.unreadableResumeData), context: context)

            let expected = resumes
                ? ["start task 0 from resume data", "persist waiting", "presign 3"]
                : ["start task 0 from resume data", "persist paused"]
            XCTAssertEqual(describe(refused), expected)
            let record = try XCTUnwrap(records(refused).first)
            XCTAssertEqual(record.state, resumes ? .waiting : .paused)
            XCTAssertNil(record.resumeData)
            XCTAssertEqual(record.eTag, "\"etag-1\"")
        }
    }

    /// A download to a local file resumed before its paused task's resume data comes saves its record again once that
    /// data starts the next attempt: waiting, with the pinned `ETag`, and without the data, which the new task takes
    /// over.
    ///
    /// - Given: a machine downloading to a local file whose first task runs
    /// - When:
    ///    - it is paused, then resumed, then told its task was cancelled with resume data on `ETag: "etag-1"`
    /// - Then:
    ///    - the pause saves a paused record and asks for the resume data, and the resume saves a waiting one; the resume
    ///      data asks to persist a waiting record with the pinned `ETag` and no resume data, and starts attempt 2 from
    ///      that data
    ///
    func testAFileDownloadResumedBeforeItsResumeDataSavesItOnceItComes() throws {
        var machine = runningMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused", "pause task 1"])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting"])
        let actions = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)

        XCTAssertEqual(describe(actions), ["persist waiting", "start task 2 from resume data"])
        let record = try XCTUnwrap(records(actions).first)
        XCTAssertEqual(record.state, .waiting)
        XCTAssertEqual(record.eTag, "\"etag-1\"")
        XCTAssertNil(record.resumeData)
    }

    /// A running download to a local file saves its paused record as it pauses, before the task's resume data comes,
    /// so a relaunch then wouldn't run it on, and saves its record each time it shows paused or not until the data
    /// comes; a download into memory saves nothing.
    ///
    /// - Given: a machine downloading to a local file whose first task runs, and one downloading into memory
    /// - When:
    ///    - each is paused, resumed, paused, and paused again, and then its task's resume data comes on
    ///      `ETag: "etag-1"`
    /// - Then:
    ///    - the file download's pause saves a paused record, with no resume data, and asks for the data; the resume saves
    ///      a waiting one, the next pause a paused one, and the pause after it nothing; the data saves the paused record
    ///      with the data and the pin; the download into memory only asks for the data
    ///
    func testARunningFileDownloadSavesItsPausedRecordAsItPauses() throws {
        var file = runningMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        var memory = runningMachine()
        let events: [TransferEvent] = [
            .command(.pause),
            .command(.resume),
            .command(.pause),
            .command(.pause),
            .taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\"")
        ]

        let fileActions = events.map { file.transition($0, context: context) }
        let memoryActions = events.map { memory.transition($0, context: context) }

        XCTAssertEqual(fileActions.map(describe), [
            ["persist paused", "pause task 1"],
            ["persist waiting"],
            ["persist paused"],
            [],
            ["persist paused"]
        ])
        let saved = fileActions.flatMap(records)
        XCTAssertEqual(saved.map(\.resumeData), [nil, nil, nil, resumeData("attempt 1")])
        XCTAssertEqual(saved.map(\.eTag), [nil, nil, nil, "\"etag-1\""])
        XCTAssertEqual(memoryActions.map(describe), [["pause task 1"], [], [], [], []])
        XCTAssertEqual(file.progress.state, .paused)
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
        var machine = runningMachine(range: .closed(100 ... 199), destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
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
        XCTAssertEqual(record.bytesRange, .closed(100 ... 199))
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

    /// A download to a local file whose failure first pins a version, as a lost connection's resume data does, saves
    /// its record with that pin, so a relaunch during the backoff resumes for that version; a later failure of the same
    /// version saves nothing, and a download into memory never does.
    ///
    /// - Given: machines downloading to a local file and into memory, never paused, on a context whose retry jitter is
    ///   one half
    /// - When:
    ///    - each task fails as a lost connection does, with resume data and its response's `ETag: "etag-1"`; then the
    ///      file download's retry, from that data, fails the same way
    /// - Then:
    ///    - the file download asks to persist a waiting record with `ETag: "etag-1"` and no resume data, and waits to
    ///      retry; its second failure asks for nothing; the download into memory asks for nothing
    ///
    func testAFileDownloadsPinFromAFailureIsSaved() throws {
        var file = runningMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        var memory = runningMachine()
        let lost = interrupted(.networkConnectionLost, resumeData: resumeData("failure 1"), eTag: "\"etag-1\"")

        let saved = file.transition(.completed(tag(1), lost), context: context)
        XCTAssertEqual(describe(memory.transition(.completed(tag(1), lost), context: context)), [])

        XCTAssertEqual(describe(saved), ["persist waiting"])
        let record = try XCTUnwrap(records(saved).first)
        XCTAssertEqual(record.eTag, "\"etag-1\"")
        XCTAssertNil(record.resumeData)
        let retry = try XCTUnwrap(file.deadline)
        XCTAssertEqual(describe(file.transition(.due, context: at(retry))), ["start task 2 from resume data"])
        XCTAssertEqual(describe(file.transition(.taskCreated(tag(2)), context: at(retry))), ["resume task 2"])
        let again = interrupted(.networkConnectionLost, resumeData: resumeData("failure 2"), eTag: "\"etag-1\"")
        XCTAssertEqual(describe(file.transition(.completed(tag(2), again), context: at(retry))), [])
        XCTAssertNotNil(file.deadline)
    }

    /// A download to a local file that starts over because the object changed saves its record without the pin, so a
    /// relaunch doesn't check the new version against the old one; a download into memory saves nothing.
    ///
    /// - Given: machines downloading to a local file and into memory, paused with resume data on `ETag: "etag-1"` and
    ///   resumed; their task from that data got a 206 of `ETag: "etag-2"`, which isn't taken, so each made a GET with
    ///   `If-Match: "etag-1"`
    /// - When:
    ///    - each GET gets S3's 412 `PreconditionFailed`; then the file download's next GET gets another 412
    /// - Then:
    ///    - the file download asks to persist a waiting record with no `ETag` and no resume data, and presigns attempt 4,
    ///      whose GET has no `If-Match`; its second 412 persists its failed record and fails it; the download into
    ///      memory only presigns attempt 4
    ///
    func testAFileDownloadThatStartsOverForAChangedObjectSavesItsRecordWithoutThePin() throws {
        var file = changedObjectMachine(destination: .file(URL(fileURLWithPath: "/tmp/photo.jpg")))
        var memory = changedObjectMachine(destination: .memory)
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        let changed = TaskResponse(statusCode: 412, body: xml, file: URL(fileURLWithPath: "/tmp/412.download"))

        let restart = file.transition(.completed(tag(3), .success(changed)), context: context)
        let memoryRestart = memory.transition(.completed(tag(3), .success(changed)), context: context)

        XCTAssertEqual(describe(restart), ["persist waiting", "presign 4"])
        let record = try XCTUnwrap(records(restart).first)
        XCTAssertEqual(record.state, .waiting)
        XCTAssertNil(record.eTag)
        XCTAssertNil(record.resumeData)
        XCTAssertEqual(describe(memoryRestart), ["presign 4"])
        let actions = file.transition(.presigned(tag(4), url), context: context)
        guard case .startTask(_, .download(let request))? = actions.first else {
            return XCTFail("Expected a new download: \(describe(actions))")
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
        _ = file.transition(.taskCreated(tag(4)), context: context)
        XCTAssertEqual(describe(file.transition(.completed(tag(4), .success(changed)), context: context)), ["persist failed", "finish service"])
    }

    // MARK: - A move that waits for its protection class

    /// A move that must wait for the file's protection class asks for nothing and leaves the download in progress, and
    /// is tried again 10 s later, as often as it has to; a pause, or a wake that comes early, changes nothing.
    ///
    /// - Given: a machine downloading to a local file whose staged file is being moved
    /// - When:
    ///    - the move fails with `.protectionUnavailable`; it is paused, and woken 1 ns before the retry is due; it is
    ///      woken at 10 s, its move fails the same way, and it is woken at 20 s; then the file is moved
    /// - Then:
    ///    - each such failure asks for nothing, leaves it in progress with a deadline 10 s on, which isn't a retry
    ///      deadline, and makes the staged file its own; the pause and the early wake ask for nothing; each wake at its
    ///      deadline asks to move the same file to the local file, and clears the deadline and the file it owns; the
    ///      move then persists the completed record and finishes completed
    ///
    func testAMoveThatMustWaitForProtectionTriesAgain() throws {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        let staged = URL(fileURLWithPath: "/tmp/done.download")
        let delay = DownloadMachine.protectionRetryDelay
        var machine = movingMachine(to: local)

        for retry in [delay, 2 * delay] {
            let failedAt = retry - delay
            let wait = machine.transition(.moveFailed(tag(1), DownloadDestination.Failure.protectionUnavailable), context: at(failedAt))
            XCTAssertEqual(describe(wait), [])
            XCTAssertEqual(machine.progress.state, .inProgress)
            XCTAssertEqual(machine.deadline, retry)
            XCTAssertNil(machine.retryDeadline)
            XCTAssertEqual(machine.ownedFile, staged)
            XCTAssertEqual(describe(machine.transition(.command(.pause), context: at(failedAt))), [])
            XCTAssertEqual(describe(machine.transition(.due, context: at(retry - 1))), [])
            XCTAssertEqual(machine.deadline, retry)

            let actions = machine.transition(.due, context: at(retry))

            XCTAssertEqual(describe(actions), ["move file 1"])
            guard case .moveFile(_, let file, let destination)? = actions.first else {
                return XCTFail("Expected a move: \(describe(actions))")
            }
            XCTAssertEqual(file, staged)
            XCTAssertEqual(destination, local)
            XCTAssertNil(machine.deadline)
            XCTAssertNil(machine.ownedFile)
            XCTAssertEqual(machine.progress.state, .inProgress)
        }
        XCTAssertEqual(describe(machine.transition(.fileMoved(tag(1), size: 100), context: at(2 * delay))), ["persist completed", "finish completed"])
        XCTAssertNil(machine.ownedFile)
    }

    /// A cancel while the move waits for its protection class ends the download, which hasn't changed the local file,
    /// and leaves its staged file to the coordinator to delete; once the move runs again, a cancel asks for nothing.
    ///
    /// - Given: two machines downloading to a local file whose move failed with `.protectionUnavailable`; the second
    ///   has been woken at its retry, so its move runs again
    /// - When:
    ///    - each is cancelled
    /// - Then:
    ///    - the first asks to persist its cancelled record and finishes cancelled, and owns its staged file; the second
    ///      asks for nothing, and stays in progress
    ///
    func testACancelWhileTheMoveWaitsEndsTheDownload() {
        let local = URL(fileURLWithPath: "/tmp/photo.jpg")
        let wait = TransferEvent.moveFailed(tag(1), DownloadDestination.Failure.protectionUnavailable)
        var waiting = movingMachine(to: local)
        _ = waiting.transition(wait, context: context)
        var retrying = movingMachine(to: local)
        _ = retrying.transition(wait, context: context)
        XCTAssertEqual(describe(retrying.transition(.due, context: at(DownloadMachine.protectionRetryDelay))), ["move file 1"])

        let cancelled = waiting.transition(.command(.cancel), context: context)
        let ignored = retrying.transition(.command(.cancel), context: context)

        XCTAssertEqual(describe(cancelled), ["persist cancelled", "finish cancelled"])
        XCTAssertEqual(waiting.progress.state, .cancelled)
        XCTAssertEqual(waiting.ownedFile, URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(ignored), [])
        XCTAssertEqual(retrying.progress.state, .inProgress)
    }

    // MARK: - Helpers

    /// The test's context at `now`.
    private func at(_ now: UInt64) -> TransferMachineContext {
        TransferMachineContext(now: now, date: context.date, retryPolicy: context.retryPolicy)
    }

    private func makeMachine(
        range: S3ByteRange? = nil,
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

    /// A machine paused with resume data on `ETag: "etag-1"` and resumed, whose task from that data got a 206 of
    /// `ETag: "etag-2"`, which it doesn't take, so its third attempt, a GET with `If-Match: "etag-1"`, runs.
    private func changedObjectMachine(destination: DownloadMachine.Destination) -> DownloadMachine {
        var machine = runningMachine(destination: destination)
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        _ = machine.transition(.command(.resume), context: context)
        _ = machine.transition(.taskCreated(tag(2)), context: context)
        let joined = TaskResponse(
            statusCode: 206,
            headers: ["ETag": "\"etag-2\"", "Content-Range": "bytes 500-999/1000"],
            file: URL(fileURLWithPath: "/tmp/joined.download")
        )
        XCTAssertEqual(describe(machine.transition(.completed(tag(2), .success(joined)), context: context)), ["presign 3"])
        let actions = machine.transition(.presigned(tag(3), url), context: context)
        if case .startTask(_, .download(let request))? = actions.first {
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        } else {
            XCTFail("Expected a new download: \(describe(actions))")
        }
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(3)), context: context)), ["resume task 3"])
        return machine
    }

    /// A machine downloading to `local` whose first task completed with 200, so it moves the staged file.
    private func movingMachine(to local: URL) -> DownloadMachine {
        var machine = runningMachine(destination: .file(local))
        let done = TaskResponse(statusCode: 200, headers: ["Content-Length": "100"], file: URL(fileURLWithPath: "/tmp/done.download"))
        XCTAssertEqual(describe(machine.transition(.completed(tag(1), .success(done)), context: context)), ["move file 1"])
        return machine
    }

    /// A machine downloading to `local`, paused with resume data on `ETag: "etag-1"` and resumed, so its second task is
    /// being made from that data.
    private func startingFileMachine(to local: URL) -> DownloadMachine {
        var machine = runningMachine(destination: .file(local))
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: resumeData("attempt 1"), eTag: "\"etag-1\""), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "start task 2 from resume data"])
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

    /// A machine of `range` whose first attempt's task runs; one downloading to a local file has written its first
    /// record.
    private func runningMachine(
        range: S3ByteRange? = nil,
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
