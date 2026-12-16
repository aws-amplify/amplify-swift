//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TimerSleepTests: XCTestCase {

    /// A timer sleep cancelled before it starts, as when its task is cancelled just as the live clock's sleep begins,
    /// throws at once and never arms its timer.
    ///
    /// - Given: one of the live clock's timer sleeps, cancelled
    /// - When:
    ///    - it is started for a minute from now
    /// - Then:
    ///    - its sleeper throws `CancellationError` at once, and no timer is armed
    ///
    func testASleepCancelledBeforeItStartsThrowsAtOnce() async throws {
        let sleep = TimerSleep()
        sleep.cancel()

        do {
            try await bounded(timeout: 5) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    sleep.start(at: .now() + .seconds(60), leeway: LiveTransferClock.leeway, continuation)
                }
            }
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(sleep.isArmed)
    }

    /// Cancelling a task asleep on the live clock ends its sleep at once, with `CancellationError`.
    ///
    /// - Given: a task asleep on the live clock until a minute from now
    /// - When:
    ///    - the task is cancelled after its sleep has begun
    /// - Then:
    ///    - the sleep throws `CancellationError` well before the minute
    ///
    func testCancellingASleepOnTheLiveClockEndsItAtOnce() async throws {
        let clock = LiveTransferClock()
        let started = Locked(false)
        let ended = Locked(false)
        let sleeper = Task {
            defer { ended.update { $0 = true } }
            started.update { $0 = true }
            try await clock.sleep(until: clock.now() + seconds(60))
        }
        let isAsleep = await waitUntil { started.value }
        XCTAssertTrue(isAsleep)
        // Past the sleep's own cancellation check, so the cancel reaches its timer.
        try await Task.sleep(nanoseconds: 20_000_000)

        sleeper.cancel()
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
    }
}
