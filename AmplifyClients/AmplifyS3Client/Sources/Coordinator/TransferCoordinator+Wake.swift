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
/// Each step arms it, by cancelling it and starting another, only if the transfer it stepped now has a deadline earlier
/// than the armed one: a check of one transfer, so an input's cost doesn't grow with the transfers. A tick steps the
/// transfers that are due, then scans every deadline once for the next; a wake that comes early, for a deadline that
/// moved later or went, finds nothing due and scans. Its tick carries the generation it was armed as, so the tick of
/// one that was replaced is ignored, and a cancelled one's sleep throws, so it yields none.
extension TransferCoordinator {
    struct Wake {
        let generation: UInt64
        let deadline: UInt64
        let task: Task<Void, Never>
    }

    /// Arms the wake task for `deadline`, unless it is armed for that one or an earlier one. Progress usually moves a
    /// deadline later and arms nothing; it moves one earlier when it closes an open stall window, as with a timeout
    /// between 10 and 20 s.
    func armWake(for deadline: UInt64) {
        guard phase == .live, wake.map({ $0.deadline > deadline }) ?? true else {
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
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            events.yield(.tick(generation: generation, now: clock.now()))
        }
        wake = Wake(generation: generation, deadline: deadline, task: task)
    }

    /// Scans every transfer's deadline, and every waiting `handleBackgroundEvents` call's, and arms the wake task for
    /// the earliest, if any; a tick's one scan.
    private func armWakeForEarliestDeadline() {
        wakeScanCount += 1
        let deadlines = transfers.values.compactMap(\.activeDeadline) + backgroundEventsWaiters.map(\.deadline)
        if let earliest = deadlines.min() {
            armWake(for: earliest)
        }
    }

    /// Gives `.due` to every transfer whose deadline has passed, earliest first, at the time the wake task woke, ends
    /// the background-events waits that reached their bound, and then arms it for the next deadline. A stale tick does
    /// nothing.
    func applyTick(generation: UInt64, now: UInt64) {
        tickCount += 1
        guard wake?.generation == generation else {
            staleTickCount += 1
            return
        }
        let due = transfers.values
            .compactMap { entry in entry.activeDeadline.map { (entry.id, $0) } }
            .filter { $0.1 <= now }
            .sorted { ($0.1, $0.0.stringValue) < ($1.1, $1.0.stringValue) }
        // The fired wake stays set while they step: its deadline has passed, and theirs are later, so they arm nothing.
        for (id, _) in due {
            step(.due, for: id, now: now)
            if let deadline = transfers[id]?.machine.deadline, deadline <= now {
                log("transfer \(id.stringValue) kept a deadline that has passed; it waits for its next event.")
            }
        }
        endBackgroundEventsWaits(reaching: now)
        wake = nil
        armWakeForEarliestDeadline()
    }

    func cancelWake() {
        wake?.task.cancel()
        wake = nil
    }
}
