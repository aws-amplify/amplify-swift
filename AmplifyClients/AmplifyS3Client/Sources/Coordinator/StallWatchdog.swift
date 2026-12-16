//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// One upload's progress stall watchdog, which allows, as #4422 does, for an app that was suspended.
///
/// A suspended app's tasks keep running, but their events wait until it runs again, so a deadline that passed meanwhile
/// proves nothing. An armed watchdog therefore waits for `interval - window`, then watches the observation window, the
/// interval's last `window`, which is at most 10 s:
/// - the end of the waiting part only opens the window;
/// - the end of the window is a stall if its tick comes at most a second late. While the app runs unthrottled, the live
///   clock's sleeps end within about `LiveTransferClock.leeway`, well inside that, so a later tick means the app was
///   suspended or throttled, as in App Nap, and it opens another window. So a stall can come late, never early.
///
/// Arming starts a full interval and disarming forgets an open window, so a pause and a resume never leave a short one.
struct StallWatchdog: Sendable, Equatable {
    /// The longest observation window.
    static let maximumWindow: UInt64 = 10_000_000_000
    /// How late a window's tick may come and still be a stall.
    static let lateTolerance: UInt64 = 1_000_000_000

    /// How long an upload may make no progress, in nanoseconds; more than 0.
    let interval: UInt64
    /// When it decides next; `nil` while disarmed.
    private(set) var deadline: UInt64?
    /// Whether the observation window is open.
    private(set) var isObserving = false

    /// A watchdog for `interval` nanoseconds, which must be more than 0; `init?(timeout:)` checks a timeout.
    init(interval: UInt64) {
        self.interval = interval
    }

    /// A watchdog for `timeout` seconds, or `nil` for one that turns it off: 0 or less, NaN, or under a nanosecond.
    init?(timeout: TimeInterval) {
        let interval = timeout.nanoseconds
        guard interval > 0 else {
            return nil
        }
        self.init(interval: interval)
    }

    /// An upload's watchdog: for the upload's timeout, else the client's; `nil` for `.disabled`. Both are validated, so
    /// `.seconds(_:)` always arms one, of at least a nanosecond.
    init?(clientTimeout: S3StallTimeout, uploadTimeout: S3StallTimeout?) {
        guard case .seconds(let seconds) = uploadTimeout ?? clientTimeout else {
            return nil
        }
        self.init(interval: max(seconds.nanoseconds, 1))
    }

    var window: UInt64 {
        min(interval, Self.maximumWindow)
    }

    /// Starts a full interval at `now`: when a task starts or resumes, and on progress.
    mutating func arm(now: UInt64) {
        let waiting = interval - window
        isObserving = waiting == 0
        deadline = now.adding(saturating: isObserving ? window : waiting)
    }

    /// Stops watching, forgetting an open window: when the upload pauses, completes or ends.
    mutating func disarm() {
        deadline = nil
        isObserving = false
    }

    /// Decides at `now`, when a tick comes, whether the upload stalled. A stall disarms the watchdog.
    mutating func check(now: UInt64) -> Bool {
        guard let deadline, now >= deadline else {
            return false
        }
        guard isObserving, now - deadline <= Self.lateTolerance else {
            isObserving = true
            self.deadline = now.adding(saturating: window)
            return false
        }
        disarm()
        return true
    }
}
