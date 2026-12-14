//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The wake task: one per coordinator, asleep until the earliest deadline of any transfer, whether a stall watchdog's,
/// a retry backoff's, an abort's bound or a record's age, or of a `handleBackgroundEvents` call's wait.
///
/// It is armed again, by cancelling it and starting another, only when the earliest deadline moves earlier. Its tick
/// carries the generation it was armed as, so the tick of one that was replaced is ignored, and a cancelled one's sleep
/// throws, so it yields none.
extension TransferCoordinator {
    struct Wake {
        let generation: UInt64
        let deadline: UInt64
        let task: Task<Void, Never>
    }

    /// The earliest deadline of a transfer that hasn't finished, or of a waiting `handleBackgroundEvents` call.
    private var earliestDeadline: UInt64? {
        (transfers.values.compactMap(\.activeDeadline) + backgroundEventsWaiters.map(\.deadline)).min()
    }

    /// Arms the wake task for the earliest deadline, unless it is armed for that one or an earlier one. Progress
    /// usually moves a deadline later, and a wake that comes early finds nothing due and arms it again. It moves one
    /// earlier when it closes an open stall window, as with a timeout between 10 and 20 s, and this arms the wake.
    func armWake() {
        guard phase == .live, let earliest = earliestDeadline, wake.map({ $0.deadline > earliest }) ?? true else {
            return
        }
        wake?.task.cancel()
        lastWakeGeneration += 1
        let generation = lastWakeGeneration
        let clock = environment.clock
        let events = inbox
        // Detached, at the coordinator's priority: a waiting `handleBackgroundEvents` call arms it from the app's task.
        let task = Task.detached(priority: Self.taskPriority) {
            do {
                try await clock.sleep(until: earliest)
            } catch {
                return
            }
            events.yield(.tick(generation: generation, now: clock.now()))
        }
        wake = Wake(generation: generation, deadline: earliest, task: task)
    }

    /// Gives `.due` to every transfer whose deadline has passed, earliest first, at the time the wake task woke, then
    /// ends the background-events waits that reached their bound. A stale tick does nothing.
    func applyTick(generation: UInt64, now: UInt64) {
        tickCount += 1
        guard wake?.generation == generation else {
            staleTickCount += 1
            return
        }
        wake = nil
        let due = transfers.values
            .compactMap { entry in entry.activeDeadline.map { (entry.id, $0) } }
            .filter { $0.1 <= now }
            .sorted { ($0.1, $0.0.stringValue) < ($1.1, $1.0.stringValue) }
        for (id, _) in due {
            step(.due, for: id, now: now)
            if let deadline = transfers[id]?.machine.deadline, deadline <= now {
                log("transfer \(id.stringValue) kept a deadline that has passed; it waits for its next event.")
            }
        }
        endBackgroundEventsWaits(reaching: now)
    }

    func cancelWake() {
        wake?.task.cancel()
        wake = nil
    }
}
