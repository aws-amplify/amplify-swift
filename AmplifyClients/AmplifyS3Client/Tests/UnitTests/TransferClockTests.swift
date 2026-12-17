//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferClockTests: XCTestCase {

    /// The manual clock's sleeper wakes when the time reaches its deadline, and not before.
    ///
    /// - Given: a task asleep on the manual clock until 10 s
    /// - When:
    ///    - the clock is advanced to just before 10 s, and then to 10 s
    /// - Then:
    ///    - it still sleeps before 10 s, and returns at 10 s, leaving no sleeper
    ///
    func testTheManualClocksSleeperWakesAtItsDeadline() async throws {
        let clock = ManualTransferClock()
        let woke = Counter()
        let sleeper = Task {
            try await clock.sleep(until: seconds(10))
            woke.increment()
        }
        let asleep = await waitUntil { clock.deadlines == [seconds(10)] }
        XCTAssertTrue(asleep)
        clock.advance(to: seconds(10) - 1)
        XCTAssertEqual(clock.deadlines, [seconds(10)])
        XCTAssertEqual(woke.value, 0)

        clock.advance(by: 1)
        try await sleeper.value
        XCTAssertEqual(woke.value, 1)
        XCTAssertEqual(clock.deadlines, [])
        XCTAssertEqual(clock.now(), seconds(10))
    }

    /// The manual clock's cancelled sleeper throws `CancellationError` and is removed.
    ///
    /// - Given: a task asleep on the manual clock until 60 s
    /// - When:
    ///    - the task is cancelled, and later the clock passes 60 s
    /// - Then:
    ///    - the sleep throws `CancellationError` at once, the clock keeps no sleeper, and passing 60 s wakes nothing
    ///
    func testTheManualClocksCancelledSleeperThrowsAndIsRemoved() async {
        let clock = ManualTransferClock()
        let sleeper = Task {
            try await clock.sleep(until: seconds(60))
        }
        let asleep = await waitUntil { clock.deadlines == [seconds(60)] }
        XCTAssertTrue(asleep)

        sleeper.cancel()
        do {
            try await sleeper.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(clock.deadlines, [])
        clock.advance(to: seconds(61))
        XCTAssertEqual(clock.deadlines, [])
    }

    /// On the manual clock, a cancelled task's sleep throws at once, and a deadline that has passed returns at once.
    ///
    /// - Given: the manual clock at 5 s
    /// - When:
    ///    - a cancelled task sleeps until 10 s, and another task sleeps until 5 s
    /// - Then:
    ///    - the first throws `CancellationError` without sleeping, and the second returns
    ///
    func testTheManualClockHonoursCancellationAndPastDeadlines() async throws {
        let clock = ManualTransferClock(now: seconds(5))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await clock.sleep(until: seconds(10))
        }
        do {
            try await cancelled.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try await clock.sleep(until: seconds(5))
        XCTAssertEqual(clock.deadlines, [])
    }

    /// The manual clock's date moves with its time.
    ///
    /// - Given: a manual clock at 5 s whose date is 100 s after the reference date, and one at 5 s with the default
    ///   date
    /// - When:
    ///    - the first is advanced by 2.5 s
    /// - Then:
    ///    - its date is 102.5 s after the reference date; the other's is 5 s after it
    ///
    func testTheManualClocksDateMovesWithItsTime() {
        let clock = ManualTransferClock(now: seconds(5), date: Date(timeIntervalSinceReferenceDate: 100))
        XCTAssertEqual(clock.date(), Date(timeIntervalSinceReferenceDate: 100))
        clock.advance(by: seconds(2.5))
        XCTAssertEqual(clock.date(), Date(timeIntervalSinceReferenceDate: 102.5))
        XCTAssertEqual(ManualTransferClock(now: seconds(5)).date(), Date(timeIntervalSinceReferenceDate: 5))
    }

    /// The manual clock's continuous reading counts the device's sleep, which moves neither its time nor its sleepers.
    ///
    /// - Given: the manual clock at 5 s, with a task asleep until 10 s
    /// - When:
    ///    - the device sleeps for an hour, then the clock is advanced to 10 s
    /// - Then:
    ///    - the sleep moves only the continuous reading, by the hour, and the task still sleeps; the advance moves both
    ///      readings by 5 s, and the task wakes at 10 s
    ///
    func testTheManualClocksContinuousReadingCountsTheDevicesSleep() async throws {
        let clock = ManualTransferClock(now: seconds(5))
        XCTAssertEqual(clock.continuousNow(), seconds(5))
        let woke = Counter()
        let sleeper = Task {
            try await clock.sleep(until: seconds(10))
            woke.increment()
        }
        let asleep = await waitUntil { clock.deadlines == [seconds(10)] }
        XCTAssertTrue(asleep)

        clock.deviceSleeps(for: seconds(3_600))
        XCTAssertEqual(clock.now(), seconds(5))
        XCTAssertEqual(clock.continuousNow(), seconds(3_605))
        XCTAssertEqual(clock.deadlines, [seconds(10)])
        XCTAssertEqual(woke.value, 0)

        clock.advance(to: seconds(10))
        try await sleeper.value
        XCTAssertEqual(woke.value, 1)
        XCTAssertEqual(clock.now(), seconds(10))
        XCTAssertEqual(clock.continuousNow(), seconds(3_610))
    }

    /// The live clock's continuous reading never goes back, and is never behind its uptime, which stops while the
    /// device sleeps.
    ///
    /// - Given: the live clock
    /// - When:
    ///    - its uptime is read, then its continuous reading twice
    /// - Then:
    ///    - the second continuous reading isn't before the first, and the first isn't behind the uptime read before it,
    ///      by more than a microsecond of rounding
    ///
    func testTheLiveClocksContinuousReadingNeverGoesBack() {
        let clock = LiveTransferClock()
        let uptime = clock.now()
        let first = clock.continuousNow()
        let second = clock.continuousNow()

        XCTAssertGreaterThanOrEqual(second, first)
        XCTAssertGreaterThanOrEqual(first + 1_000, uptime)
    }

    /// The live clock reads uptime and the wall clock, returns at once for a deadline that has passed, and doesn't
    /// sleep in a task that is cancelled.
    ///
    /// - Given: the live clock
    /// - When:
    ///    - it is read twice, slept until a deadline that has passed, and slept for a minute in a task cancelled as it
    ///      starts, mostly before its sleep begins
    /// - Then:
    ///    - time doesn't go back, the date is the wall clock's, the past deadline returns at once, and the cancelled
    ///      sleep throws `CancellationError`; `testCancellingAnArmedTimerSleepEndsItOnce` cancels an armed one
    ///
    func testTheLiveClock() async throws {
        let clock = LiveTransferClock()
        let first = clock.now()
        XCTAssertGreaterThanOrEqual(clock.now(), first)
        XCTAssertLessThan(abs(clock.date().timeIntervalSinceNow), 1)
        try await clock.sleep(until: first)

        let sleeper = Task {
            try await clock.sleep(until: clock.now() + seconds(60))
        }
        sleeper.cancel()
        do {
            try await sleeper.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// Cancelling an armed timer sleep resumes its sleeper at once, with `CancellationError`, and lets go of the timer.
    ///
    /// - Given: one of the live clock's timer sleeps, armed for a minute from now
    /// - When:
    ///    - it is cancelled, and then cancelled again
    /// - Then:
    ///    - its sleeper throws `CancellationError` well before the minute, the timer is gone, and the second cancel
    ///      resumes nothing
    ///
    func testCancellingAnArmedTimerSleepEndsItOnce() async throws {
        let sleep = TimerSleep()
        let ended = Locked(false)
        let sleeper = Task {
            defer { ended.update { $0 = true } }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sleep.start(at: .now() + .seconds(60), leeway: LiveTransferClock.leeway, continuation)
            }
        }
        let armed = await waitUntil { sleep.isArmed }
        XCTAssertTrue(armed)

        sleep.cancel()
        let endedAtOnce = await waitUntil(timeout: 5) { ended.value }
        XCTAssertTrue(endedAtOnce, "The cancelled sleep should end well before its minute")
        guard endedAtOnce else {
            return
        }
        do {
            try await sleeper.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(sleep.isArmed)
        sleep.cancel()
    }

    /// The live clock's sleep ends at its deadline or later, on a timer whose leeway is well inside the stall
    /// watchdog's lateness tolerance.
    ///
    /// - Given: the live clock
    /// - When:
    ///    - it sleeps until a millisecond from now
    /// - Then:
    ///    - the sleep returns, no earlier than its deadline; the timer's leeway is 250 ms
    ///
    func testTheLiveClocksSleepEndsAtItsDeadlineOrLater() async throws {
        let clock = LiveTransferClock()
        let deadline = clock.now() + 1_000_000
        try await clock.sleep(until: deadline)
        XCTAssertGreaterThanOrEqual(clock.now(), deadline)
        XCTAssertEqual(LiveTransferClock.leeway, .milliseconds(250))
        XCTAssertLessThan(seconds(0.25) * 2, StallWatchdog.lateTolerance)
    }

    /// A deadline too far off for dispatch is its distant future, so its timer never fires, whatever the timebase.
    ///
    /// - Given: deadlines of 5 s, just under 2^62 ns, 2^62 ns, 2^63 ns plus 10 s, and the largest time
    /// - When:
    ///    - each is made a dispatch time for the live clock's timer
    /// - Then:
    ///    - the first two keep their uptime, and the others are dispatch's distant future; on a 1:1 timebase, as on
    ///      x86_64, a time with bit 63 set would otherwise be one that has passed, and the wake would fire in a loop
    ///
    func testAFarDeadlineIsDispatchsDistantFuture() {
        for deadline: UInt64 in [seconds(5), (1 << 62) - 1] {
            XCTAssertEqual(LiveTransferClock.dispatchTime(for: deadline), DispatchTime(uptimeNanoseconds: deadline), "\(deadline)")
        }
        for deadline: UInt64 in [1 << 62, (1 << 63) + seconds(10), .max] {
            XCTAssertEqual(LiveTransferClock.dispatchTime(for: deadline), .distantFuture, "\(deadline)")
        }
    }

    /// Seconds convert to nanoseconds, saturating, and deadlines add without overflowing.
    ///
    /// - Given: intervals in seconds, and deadlines near the clock's end
    /// - When:
    ///    - they are converted and added
    /// - Then:
    ///    - a negative or NaN interval is 0, one too large is the largest time, and a sum past the end is the end
    ///
    func testNanosecondsSaturate() {
        XCTAssertEqual((1.5 as TimeInterval).nanoseconds, 1_500_000_000)
        XCTAssertEqual((0 as TimeInterval).nanoseconds, 0)
        XCTAssertEqual((-1 as TimeInterval).nanoseconds, 0)
        XCTAssertEqual(TimeInterval.nan.nanoseconds, 0)
        XCTAssertEqual(TimeInterval.infinity.nanoseconds, .max)
        XCTAssertEqual((1e30 as TimeInterval).nanoseconds, .max)
        XCTAssertEqual(UInt64(1).adding(saturating: 2), 3)
        XCTAssertEqual(UInt64.max.adding(saturating: 1), .max)
    }
}
