//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The time transfers are scheduled by, in nanoseconds of system uptime, which stops while the device sleeps, as it
/// does for `DispatchTime`. Tests move a manual clock by hand. Its continuous reading counts the sleep too.
protocol TransferClock: Sendable {
    /// The current time; it never goes back.
    func now() -> UInt64

    /// Nanoseconds from an arbitrary start that keep counting while the device sleeps, never going back. Compare it
    /// only with its own readings, never with `now()` or a deadline.
    func continuousNow() -> UInt64

    /// The wall-clock time, for the dates records carry.
    func date() -> Date

    /// Returns at `deadline` or later, and at once if it has passed. While the process runs unthrottled, the live clock
    /// returns within about `LiveTransferClock.leeway`; a throttled process's timers, as in App Nap, can fire later.
    ///
    /// - Throws: `CancellationError` if the calling task is cancelled, before or during the sleep, as `Task.sleep` does.
    func sleep(until deadline: UInt64) async throws
}

/// The system uptime clock. Each sleep is a one-shot dispatch timer with a fixed leeway, as #4422's stall timer is, so
/// a tick much later than its deadline means the process wasn't running, or was throttled.
struct LiveTransferClock: TransferClock {
    /// How late each sleep lets the system end it, to coalesce timers. It is a hint, not a bound: the timer isn't
    /// strict, which would cost power, so a throttled process's timers can fire later. `Task.sleep` would let it take a
    /// tenth of the delay, a second for a 10 s window, which is all of `StallWatchdog.lateTolerance`.
    static let leeway = DispatchTimeInterval.milliseconds(250)

    func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    func continuousNow() -> UInt64 {
        // `mach_continuous_time` in nanoseconds, which `ContinuousClock` reads on Darwin, but that needs iOS 16.
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    func date() -> Date {
        Date()
    }

    func sleep(until deadline: UInt64) async throws {
        try Task.checkCancellation()
        guard deadline > now() else {
            return
        }
        let sleep = TimerSleep()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleep.start(at: Self.dispatchTime(for: deadline), leeway: Self.leeway, continuation)
            }
        } onCancel: {
            sleep.cancel()
        }
    }

    /// `deadline` as a dispatch time. One from 2^62 ns of uptime, 146 years, is dispatch's distant future, which never
    /// comes: on a 1:1 timebase, as on x86_64, dispatch would read a value with a high bit set as a time on another
    /// clock that has passed, and fire at once.
    static func dispatchTime(for deadline: UInt64) -> DispatchTime {
        deadline >= 1 << 62 ? .distantFuture : DispatchTime(uptimeNanoseconds: deadline)
    }
}

/// One sleep of the live clock: a timer that resumes its sleeper once, when it fires or the sleep is cancelled.
///
/// - Note: `@unchecked Sendable`: `continuation`, `timer` and `isCancelled` are only touched while holding `lock`.
final class TimerSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var timer: DispatchSourceTimer?
    private var isCancelled = false

    /// Starts the timer, or resumes `continuation` with `CancellationError` at once if the sleep was cancelled.
    func start(at deadline: DispatchTime, leeway: DispatchTimeInterval, _ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        let timer = DispatchSource.makeTimerSource()
        timer.setEventHandler { [self] in
            end(throwing: nil)
        }
        timer.schedule(deadline: deadline, leeway: leeway)
        self.continuation = continuation
        self.timer = timer
        // Its handler runs on a dispatch queue, never in this call.
        timer.resume()
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
        end(throwing: CancellationError())
    }

    /// Whether its timer is scheduled; tests check that a cancel ends an armed sleep.
    var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    /// Resumes the sleeper unless it was resumed, and cancels the timer, which lets go of its handler.
    private func end(throwing error: Error?) {
        lock.lock()
        let continuation = continuation
        let timer = timer
        self.continuation = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }
}

extension TimeInterval {
    /// These seconds in whole nanoseconds: 0 when negative or NaN, and `UInt64.max` when too large.
    var nanoseconds: UInt64 {
        let value = self * 1_000_000_000
        guard value > 0 else {
            return 0
        }
        return value < Double(UInt64.max) ? UInt64(value) : .max
    }
}

extension UInt64 {
    /// `self + other`, or `UInt64.max` when that overflows: a deadline that far off never comes.
    func adding(saturating other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
