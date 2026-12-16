//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class StallWatchdogTests: XCTestCase {

    /// An armed watchdog waits for the interval less its window, then opens the window, and stalls at its end.
    ///
    /// - Given: a watchdog with a 60 s interval, armed at 0 s
    /// - When:
    ///    - it is checked just before 50 s, at 50 s, just before 60 s and at 60 s
    /// - Then:
    ///    - nothing happens before 50 s; at 50 s the 10 s window opens; at 60 s, on time, the upload stalled and the
    ///      watchdog is disarmed
    ///
    func testAnArmedWatchdogOpensItsWindowThenStalls() {
        var watchdog = StallWatchdog(interval: seconds(60))
        XCTAssertEqual(watchdog.window, seconds(10))
        watchdog.arm(now: 0)
        XCTAssertEqual(watchdog.deadline, seconds(50))
        XCTAssertFalse(watchdog.isObserving)

        XCTAssertFalse(watchdog.check(now: seconds(50) - 1))
        XCTAssertEqual(watchdog.deadline, seconds(50))
        XCTAssertFalse(watchdog.check(now: seconds(50)))
        XCTAssertTrue(watchdog.isObserving)
        XCTAssertEqual(watchdog.deadline, seconds(60))
        XCTAssertFalse(watchdog.check(now: seconds(60) - 1))
        XCTAssertTrue(watchdog.check(now: seconds(60)))
        XCTAssertNil(watchdog.deadline)
        XCTAssertFalse(watchdog.isObserving)
    }

    /// A window's tick up to a second late is a stall; a later one opens another window.
    ///
    /// - Given: two watchdogs whose windows end at 60 s
    /// - When:
    ///    - one is checked exactly a second late, and the other a nanosecond more than that
    /// - Then:
    ///    - the first stalled; the second opened another window from its tick, and stalls at that window's end
    ///
    func testAWindowTickMoreThanASecondLateOpensAnotherWindow() {
        var onTime = StallWatchdog(interval: seconds(60))
        onTime.arm(now: 0)
        _ = onTime.check(now: seconds(50))
        XCTAssertTrue(onTime.check(now: seconds(61)))

        var late = StallWatchdog(interval: seconds(60))
        late.arm(now: 0)
        _ = late.check(now: seconds(50))
        XCTAssertFalse(late.check(now: seconds(61) + 1))
        XCTAssertTrue(late.isObserving)
        XCTAssertEqual(late.deadline, seconds(71) + 1)
        XCTAssertTrue(late.check(now: seconds(71) + 1))
    }

    /// A late tick of the waiting part only opens the window, from the tick.
    ///
    /// - Given: a watchdog with a 60 s interval, armed at 0 s
    /// - When:
    ///    - its first check comes at 500 s
    /// - Then:
    ///    - it opens the window until 510 s rather than stalling
    ///
    func testALateWaitingTickOnlyOpensTheWindow() {
        var watchdog = StallWatchdog(interval: seconds(60))
        watchdog.arm(now: 0)
        XCTAssertFalse(watchdog.check(now: seconds(500)))
        XCTAssertTrue(watchdog.isObserving)
        XCTAssertEqual(watchdog.deadline, seconds(510))
    }

    /// With an interval of 10 s or less, the whole interval is the window.
    ///
    /// - Given: watchdogs with 5 s and 10 s intervals
    /// - When:
    ///    - each is armed at 1 s
    /// - Then:
    ///    - each observes at once, until its interval has passed, and stalls then
    ///
    func testAShortIntervalIsAllWindow() {
        for interval in [5.0, 10.0] {
            var watchdog = StallWatchdog(interval: seconds(interval))
            watchdog.arm(now: seconds(1))
            XCTAssertTrue(watchdog.isObserving, "\(interval)")
            XCTAssertEqual(watchdog.deadline, seconds(1 + interval), "\(interval)")
            XCTAssertTrue(watchdog.check(now: seconds(1 + interval)), "\(interval)")
        }
    }

    /// Disarming forgets an open window, and arming starts a full interval.
    ///
    /// - Given: a watchdog with a 60 s interval whose window opened at 50 s
    /// - When:
    ///    - it is disarmed at 55 s, as for a pause, checked, and armed again, as for a resume
    /// - Then:
    ///    - disarmed it never stalls; armed again it waits until 105 s before opening another window
    ///
    func testDisarmingForgetsTheWindowAndArmingStartsAFullInterval() {
        var watchdog = StallWatchdog(interval: seconds(60))
        watchdog.arm(now: 0)
        _ = watchdog.check(now: seconds(50))
        XCTAssertTrue(watchdog.isObserving)

        watchdog.disarm()
        XCTAssertNil(watchdog.deadline)
        XCTAssertFalse(watchdog.isObserving)
        XCTAssertFalse(watchdog.check(now: seconds(1_000)))
        watchdog.arm(now: seconds(55))
        XCTAssertFalse(watchdog.isObserving)
        XCTAssertEqual(watchdog.deadline, seconds(105))
    }

    /// Progress arms a full interval again, from the progress.
    ///
    /// - Given: a watchdog with a 60 s interval, armed at 0 s, whose window is open
    /// - When:
    ///    - progress arms it at 52 s
    /// - Then:
    ///    - the window is closed, and the next deadline is 102 s
    ///
    func testProgressArmsAFullIntervalAgain() {
        var watchdog = StallWatchdog(interval: seconds(60))
        watchdog.arm(now: 0)
        _ = watchdog.check(now: seconds(50))
        watchdog.arm(now: seconds(52))
        XCTAssertFalse(watchdog.isObserving)
        XCTAssertEqual(watchdog.deadline, seconds(102))
    }

    /// A timeout that turns the watchdog off builds none, and an upload takes the client's timeout unless it sets its
    /// own.
    ///
    /// - Given: test timeouts of 0, -1, NaN, a tenth of a nanosecond and 60 s, and pairs of client and upload
    ///   `S3StallTimeout`s
    /// - When:
    ///    - a watchdog is built from each
    /// - Then:
    ///    - of the test timeouts only 60 s builds one, with a 60 s interval
    ///    - an upload's `nil` takes the client's timeout, its `.seconds(_:)` replaces it, and its `.disabled` turns the
    ///      watchdog off; a client's `.disabled` leaves an upload without one unless the upload sets one
    ///    - a validated timeout under a nanosecond still arms one, of a nanosecond
    ///
    func testATimeoutThatTurnsTheWatchdogOffBuildsNone() {
        for timeout in [0, -1, .nan, 1e-10] as [TimeInterval] {
            XCTAssertNil(StallWatchdog(timeout: timeout), "\(timeout)")
        }
        XCTAssertEqual(StallWatchdog(timeout: 60)?.interval, seconds(60))

        XCTAssertEqual(StallWatchdog(clientTimeout: .seconds(60), uploadTimeout: nil)?.interval, seconds(60))
        XCTAssertEqual(StallWatchdog(clientTimeout: .seconds(60), uploadTimeout: .seconds(30))?.interval, seconds(30))
        XCTAssertNil(StallWatchdog(clientTimeout: .seconds(60), uploadTimeout: .disabled))
        XCTAssertNil(StallWatchdog(clientTimeout: .disabled, uploadTimeout: nil))
        XCTAssertEqual(StallWatchdog(clientTimeout: .disabled, uploadTimeout: .seconds(30))?.interval, seconds(30))
        XCTAssertEqual(StallWatchdog(clientTimeout: .seconds(1e-10), uploadTimeout: nil)?.interval, 1)
    }

    /// The stall error names its timeout in plain seconds.
    ///
    /// - Given: timeouts of 1, 60, 0.25, 1.5 and 1,000,000 seconds, and valid ones under half a millisecond
    /// - When:
    ///    - the stall error is made for each
    /// - Then:
    ///    - its description says "1 second", and otherwise the number of seconds, rounded to the millisecond and never
    ///      with an exponent; one under half a millisecond is given to the nanosecond, and one under a nanosecond as
    ///      the nanosecond the watchdog waits, so none reads "0 seconds"
    ///
    func testTheStallErrorNamesItsTimeoutInPlainSeconds() {
        let texts: [(TimeInterval, String)] = [
            (1, "1 second"),
            (60, "60 seconds"),
            (0.25, "0.25 seconds"),
            (1.5, "1.5 seconds"),
            (1_000_000, "1000000 seconds"),
            (0.0004, "0.0004 seconds"),
            (1e-10, "0.000000001 seconds")
        ]
        for (timeout, text) in texts {
            XCTAssertEqual(
                S3Error.stalled(after: timeout).errorDescription,
                "The upload made no progress for \(text), so it was stopped.",
                "\(timeout)"
            )
        }
    }

    /// A deadline past the clock's range saturates rather than overflowing.
    ///
    /// - Given: a watchdog with the largest interval
    /// - When:
    ///    - it is armed late in the clock's range
    /// - Then:
    ///    - its deadline is the largest time, which never comes
    ///
    func testAHugeIntervalSaturates() {
        var watchdog = StallWatchdog(interval: .max)
        watchdog.arm(now: .max - 5)
        XCTAssertEqual(watchdog.deadline, .max)
        XCTAssertFalse(watchdog.check(now: .max - 1))
    }
}
