//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A transfer clock that moves only when a test advances it, its date and its continuous reading with it; the device's
/// sleep moves only the continuous reading. A sleeper wakes once the time reaches its deadline; a cancelled one is
/// removed at once and throws `CancellationError`, as `Task.sleep` does (probe C3).
///
/// - Note: `@unchecked Sendable`: `time`, `slept`, `lastID` and `sleepers` are only touched while holding `lock`.
final class ManualTransferClock: TransferClock, @unchecked Sendable {
    private struct Sleeper {
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private let startTime: UInt64
    private let startDate: Date
    private var time: UInt64
    /// How long the device slept, which only the continuous reading counts.
    private var slept: UInt64 = 0
    private var lastID: UInt64 = 0
    private var sleepers: [UInt64: Sleeper] = [:]

    /// - Parameter date: The date at `now`; `nil` is as many seconds after the reference date as `now` is.
    init(now: UInt64 = 0, date: Date? = nil) {
        self.startTime = now
        self.startDate = date ?? Date(timeIntervalSinceReferenceDate: TimeInterval(now) / 1_000_000_000)
        self.time = now
    }

    func now() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func continuousNow() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return time + slept
    }

    func date() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return startDate.addingTimeInterval(TimeInterval(time - startTime) / 1_000_000_000)
    }

    func sleep(until deadline: UInt64) async throws {
        let id = reserveID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if deadline <= time {
                    lock.unlock()
                    continuation.resume()
                } else {
                    sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            removeSleeper(id)?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves the time on by `nanoseconds`, then wakes every sleeper due, earliest first.
    func advance(by nanoseconds: UInt64) {
        lock.lock()
        let target = time + nanoseconds
        lock.unlock()
        advance(to: target)
    }

    /// Moves the time to `target`, unless it is there already or later, then wakes every sleeper due, earliest first.
    func advance(to target: UInt64) {
        lock.lock()
        time = max(time, target)
        let due = sleepers
            .filter { $0.value.deadline <= time }
            .sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
        for (id, _) in due {
            sleepers[id] = nil
        }
        lock.unlock()
        for (_, sleeper) in due {
            sleeper.continuation.resume()
        }
    }

    /// Moves only the continuous reading on by `nanoseconds`, as the device's sleep does; it wakes no sleeper.
    func deviceSleeps(for nanoseconds: UInt64) {
        lock.lock()
        slept += nanoseconds
        lock.unlock()
    }

    /// The deadlines of the tasks asleep, earliest first.
    var deadlines: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.values.map(\.deadline).sorted()
    }

    private func reserveID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        lastID += 1
        return lastID
    }

    private func removeSleeper(_ id: UInt64) -> Sleeper? {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.removeValue(forKey: id)
    }
}

/// `value` seconds in the transfer clock's nanoseconds.
func seconds(_ value: TimeInterval) -> UInt64 {
    value.nanoseconds
}
