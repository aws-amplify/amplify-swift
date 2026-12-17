//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A background session's events (§5.10): `AmplifyS3Client.handleBackgroundEvents(identifier:)` leases the coordinator
/// while it reattaches, opens its session, which the system delivers the events to, waits for the session's
/// `urlSessionDidFinishEvents(forBackgroundURLSession:)`, which follows them, and then for the work they started.
///
/// - **Either order.** The session may report the end of its events before the call, as when the app was running, or
///   after it. One report lets every call that reached the coordinator before it go on: those waiting for it, and those
///   still reattaching or opening the session, which count the reports. With none waiting for it or opening the
///   session, the registry keeps it for the scope, so it outlives a coordinator that drains before the call comes, and
///   a call that came after the report can't take one that a call opening the session counted; one call takes it if it
///   came at most `backgroundEventsTimeout` before the call reached a coordinator of the scope, counting the time the
///   device slept, and drops an older one, a past wake's. Task events leave it as it is. A taken report is gone, not
///   kept for the rest of its window: a call of a later wake that came within it, as when the next part finishes
///   seconds after the first completion handler ran, would take it and return before its own wake's events, the early
///   return the window is there to prevent.
/// - **Several calls.** Calls with different identifiers reach different coordinators, each waiting for its own
///   session's report. Calls with one identifier that are waiting when its report comes all go on, but only one call
///   takes a kept report, so a second call of the same wake waits for the next report, up to its bound: an app calls
///   once per identifier per wake.
/// - **In order.** The report comes through the inbox after the events it follows, and a call waits only once the
///   session's tasks are linked, so a call it lets go on has had every earlier event applied, those held for the link
///   included.
/// - **Their work.** Then the call waits until the coordinator settles: the effects the events started have ended and
///   their writes are acknowledged, so a finished download is in its file, with its record, or waits, with no effect in
///   flight, for the device to be unlocked, and a multipart upload's next parts have their tasks, before the app's
///   completion handler runs. A retry whose backoff ends before the call's bound is work too, until its task is made or
///   its request sent, as for a multipart upload's Complete or ListParts; but a part that then finds every part slot
///   held waits for one, and the call doesn't wait for that: the parts holding them have their tasks. A task a transfer
///   stopped is work until its end comes, so a multipart upload that failed while other parts ran has its abort sent
///   first. Startup cleanup's file work and aborts are effects too, so a call waits for them once a client's context
///   starts the cleanup. An effect that waits for a client's context isn't in flight, so a call with no client doesn't
///   wait for credentials.
/// - **A store out of reach.** When the store's last read gave reattach no records, since the store couldn't be opened
///   or read, as before the device's first unlock, or keeps its records in memory, since another holder has its file,
///   the call opens no session and returns `.deferred`, unless the session is open or opening already: the session's
///   tasks would have no transfer here, so their ends would be dropped, and the drain after the call would cancel the
///   rest. A store that couldn't be read is read again by the next call, `listTransfers` or session opening, so once it
///   can be read, a call opens the session and links its tasks; if a transfer opened the session first, that read
///   links them then, and a transfer whose task ended before it starts its attempt again. A store that keeps its
///   records in memory does so for the coordinator's life: the session's tasks wait for a coordinator of the scope that
///   holds the store's file, a later one of this process, once this one has drained, as it does when a call that alone
///   leased it returns, or one of a later launch; a transfer started in the scope meanwhile opens the session with no
///   link, so their ends are dropped then and the drain cancels the rest. An empty store isn't out of reach.
/// - **Bounded.** Every wait ends `backgroundEventsTimeout` after the call started, before its store lookup, on the
///   coordinator's clock, which the wake task watches, or once the calling task is cancelled, so the app's completion
///   handler runs even if the session never reports the end. Reattach and the session's opening run in a task of their
///   own, which the call waits for as its first stage, so the bound and a cancel end that wait too; they go on after a
///   call that stopped first. Only the writer's flush of the writes queued by then follows the bound, and a call skips
///   it while the store's records are still to be read, since it would queue behind that read.
/// - A waiting call keeps the coordinator from draining, as its lease does, and so do the reattach and opening a call
///   started, until they end.
extension TransferCoordinator {
    /// How long a call waits, from its start, before its store lookup: 20 s on every platform. iOS gives an app it
    /// relaunches for a session's events about 30 s, which leaves time for the final flush and the app's own handler.
    /// watchOS documents no budget for a `WKURLSessionRefreshBackgroundTask`, which a device check is to measure (spike
    /// item 7); a watch app whose task has less time cancels the call from the task's `expirationHandler`.
    static let backgroundEventsTimeout: TimeInterval = 20

    /// What a waiting call waits for.
    enum BackgroundEventsStage {
        /// Reattach and the session's opening, which its own task runs.
        case opening
        /// The session's report of the end of its events.
        case events
        /// The work those events started, until it is done.
        case settling
    }

    /// Why a call's wait ended.
    enum BackgroundEventsWaitEnd {
        /// The work it waited for is done.
        case released
        /// Reattach and the session's opening ended so.
        case opened(BackgroundEventsOpening)
        /// Its bound passed.
        case bound
        /// Its task was cancelled.
        case cancelled
    }

    /// How the reattach and opening a call started ended.
    enum BackgroundEventsOpening {
        case open
        /// The store's records are out of reach and no session is open or opening, so it opened none.
        case storeOutOfReach
        case failed
    }

    /// A call waiting at `stage` until `deadline`.
    struct BackgroundEventsWaiter {
        let id: UInt64
        var stage: BackgroundEventsStage
        let deadline: UInt64
        let continuation: CheckedContinuation<BackgroundEventsWaitEnd, Never>
    }

    /// Reattaches and opens the session, in a task of its own, waits for that, then for the end of the session's events
    /// and then for the work they started, until `backgroundEventsTimeout` after `start`, then flushes the writer. The
    /// caller's lease keeps the coordinator live meanwhile.
    ///
    /// - Parameter start: When the call started, before its store lookup, on the coordinator's clock.
    /// - Returns: `.deferred` if the session can't open, as in an app extension, so no event can come, and if the store
    ///   is still out of reach once the call has read it again, or keeps its records in memory, with no session open or
    ///   opening; otherwise `.handled`, also when a wait ended at the bound or on a cancel, never `.unrecognized`.
    func handleBackgroundEvents(startedAt start: UInt64) async -> S3BackgroundEventsResult {
        let deadline = start.adding(saturating: Self.backgroundEventsTimeout.nanoseconds)
        let arrival = environment.clock.continuousNow()
        let reportsBefore = backgroundEventsReports
        lastBackgroundEventsCall += 1
        let id = lastBackgroundEventsCall
        backgroundEventsOpenings.insert(id)
        Task.detached(priority: Self.taskPriority) {
            await self.openForBackgroundEvents(id)
        }
        switch await wait(id, at: .opening, until: deadline) {
        case .opened(.open):
            break
        case .opened(.storeOutOfReach):
            log("handles no background events: its store's records are out of reach, so it leaves its session closed.")
            await writer.flush()
            return .deferred
        case .opened(.failed):
            log("could not open its session, so it handles no background events.")
            await writer.flush()
            return .deferred
        case .released, .bound, .cancelled:
            // A flush would queue behind the store's read.
            if reattach != .idle, reattach != .loading {
                await writer.flush()
            }
            return .handled
        }
        // The kept report is taken in any case, so it doesn't stay for a later call.
        let reported = takeFinishedBackgroundEvents(reachedAt: arrival) || backgroundEventsReports > reportsBefore
        _ = await wait(id, at: reported ? .settling : .events, until: deadline)
        await writer.flush()
        return .handled
    }

    /// Call `id`'s reattach and session opening: lets the call go on with how they ended, if it still waits for them,
    /// and decides a pending drain again, which they held off.
    private func openForBackgroundEvents(_ id: UInt64) async {
        await finishReattach()
        let outcome: BackgroundEventsOpening = if isStoreOutOfReach, !hasSession {
            .storeOutOfReach
        } else {
            // Reattach opens the session only to link its tasks: not once that is through, nor after a failed opening.
            (try? await ensureSession()) != nil ? .open : .failed
        }
        backgroundEventsOpenings.remove(id)
        if let index = backgroundEventsWaiters.firstIndex(where: { $0.id == id && $0.stage == .opening }) {
            backgroundEventsWaiters.remove(at: index).continuation.resume(returning: .opened(outcome))
        }
        drainIfIdle()
    }

    /// Whether the session is open or opening, as for this launch's transfers.
    private var hasSession: Bool {
        if case .closed = session {
            return false
        }
        return true
    }

    /// Whether this call, which reached the coordinator at `start` on the clock's continuous reading, takes the end of
    /// the session's events the registry kept: one reported at most `backgroundEventsTimeout` before, counting the time
    /// the device slept; an older one goes.
    private func takeFinishedBackgroundEvents(reachedAt start: UInt64) -> Bool {
        guard let reported = registry.takeFinishedBackgroundEvents(of: scope) else {
            return false
        }
        guard reported.adding(saturating: Self.backgroundEventsTimeout.nanoseconds) >= start else {
            log("dropped a report of the end of its session's background events from before this wake.")
            return false
        }
        log("its session's background events ended before the call waited for them.")
        return true
    }

    /// Waits at `stage` until call `id` is let go, at `deadline`, or once its task is cancelled; at `.settling`, only
    /// while the work isn't done.
    private func wait(_ id: UInt64, at stage: BackgroundEventsStage, until deadline: UInt64) async -> BackgroundEventsWaitEnd {
        if stage == .settling, isWorkDone(before: deadline) {
            log("handled its session's background events and the work they started.")
            return .released
        }
        guard !Task.isCancelled else {
            log(Self.cancelledWait(at: stage))
            return .cancelled
        }
        guard deadline > environment.clock.now() else {
            log(Self.stoppedWaiting(at: stage))
            return .bound
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                backgroundEventsWaiters.append(BackgroundEventsWaiter(id: id, stage: stage, deadline: deadline, continuation: continuation))
                armWake(for: deadline)
            }
        } onCancel: {
            Task(priority: Self.taskPriority) {
                await self.endCancelledWait(id)
            }
        }
    }

    /// Whether the work is done for a call that waits until `deadline`: the coordinator has settled, startup cleanup's
    /// effects included, no retry's backoff ends before then, since the retry's task comes only after it, and no
    /// stopped task's end is still to come, which a failed multipart upload's abort waits for.
    private func isWorkDone(before deadline: UInt64) -> Bool {
        isSettled && !transfers.values.contains { entry in
            !entry.stoppingTasks.isEmpty || entry.activeRetryDeadline.map { $0 < deadline } ?? false
        }
    }

    /// The session reported the end of its background events: every call waiting for it waits for the work they
    /// started, which `settle()` ends once it is done, and every call still reattaching or opening the session counts
    /// it. With none waiting for it or opening the session, the registry keeps it; a call opening the session counts
    /// it, so a call that came after it doesn't take it as well.
    func finishBackgroundEvents() {
        backgroundEventsReports += 1
        guard backgroundEventsWaiters.contains(where: { $0.stage == .events }) else {
            if !backgroundEventsWaiters.contains(where: { $0.stage == .opening }) {
                registry.keepFinishedBackgroundEvents(of: scope, at: environment.clock.continuousNow())
                log("its session's background events ended with no call waiting; the report is kept for the next call.")
            }
            return
        }
        for index in backgroundEventsWaiters.indices where backgroundEventsWaiters[index].stage == .events {
            backgroundEventsWaiters[index].stage = .settling
        }
        log("its session's background events ended.")
    }

    /// Lets the calls waiting for the work return once it is done for them.
    func endSettlingWaits() {
        guard isSettled, backgroundEventsWaiters.contains(where: { $0.stage == .settling }) else {
            return
        }
        let done = backgroundEventsWaiters.filter { $0.stage == .settling && isWorkDone(before: $0.deadline) }
        guard !done.isEmpty else {
            return
        }
        backgroundEventsWaiters.removeAll { waiter in done.contains { $0.id == waiter.id } }
        log("handled its session's background events and the work they started.")
        done.forEach { $0.continuation.resume(returning: .released) }
    }

    /// Lets the calls whose wait reached its bound by `now` return.
    func endBackgroundEventsWaits(reaching now: UInt64) {
        let due = backgroundEventsWaiters.filter { $0.deadline <= now }
        guard !due.isEmpty else {
            return
        }
        backgroundEventsWaiters.removeAll { $0.deadline <= now }
        for waiter in due {
            log(Self.stoppedWaiting(at: waiter.stage))
            waiter.continuation.resume(returning: .bound)
        }
    }

    /// Lets call `id` return, if it still waits: its task was cancelled. A pending drain is decided again without it.
    private func endCancelledWait(_ id: UInt64) {
        guard let index = backgroundEventsWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = backgroundEventsWaiters.remove(at: index)
        log(Self.cancelledWait(at: waiter.stage))
        waiter.continuation.resume(returning: .cancelled)
        drainIfIdle()
    }

    private static func stoppedWaiting(at stage: BackgroundEventsStage) -> String {
        guard stage != .opening else {
            return "stopped waiting after \(Int(backgroundEventsTimeout)) s, while it still read its store or opened its session."
        }
        return "stopped waiting for its session's background events, or the work they started, after \(Int(backgroundEventsTimeout)) s."
    }

    private static func cancelledWait(at stage: BackgroundEventsStage) -> String {
        switch stage {
        case .opening:
            "stopped waiting while it still read its store or opened its session: the call was cancelled."
        case .events:
            "stopped waiting for its session's background events: the call was cancelled."
        case .settling:
            "stopped waiting for the work its session's background events started: the call was cancelled."
        }
    }

    // MARK: - For tests

    /// How many calls wait for the end of the session's background events.
    var backgroundEventsWaiterCount: Int {
        backgroundEventsWaiters.count(where: { $0.stage == .events })
    }

    /// How many calls wait for the work the session's background events started.
    var settlingWaiterCount: Int {
        backgroundEventsWaiters.count(where: { $0.stage == .settling })
    }

    /// How many calls wait for the reattach and session opening they started.
    var openingWaiterCount: Int {
        backgroundEventsWaiters.count(where: { $0.stage == .opening })
    }
}
