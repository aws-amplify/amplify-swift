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
///   still reattaching or opening the session, which count the reports. With none waiting, the registry keeps it for
///   the scope, so it outlives a coordinator that drains before the call comes; one call takes it if it came at most
///   `backgroundEventsTimeout` before the call reached a coordinator of the scope, and drops an older one, a past
///   wake's. Task events leave it as it is.
/// - **In order.** The report comes through the inbox after the events it follows, and a call waits only once the
///   session's tasks are linked, so a call it lets go on has had every earlier event applied, those held for the link
///   included.
/// - **Their work.** Then the call waits until the coordinator settles: the effects the events started have ended and
///   their writes are acknowledged, so a finished download is in its file, with its record, and a multipart upload's
///   next parts have their tasks, before the app's completion handler runs. A retry whose backoff ends before the
///   call's bound is work too, until its task is made; but a part that then finds every part slot held waits for one,
///   and the call doesn't wait for that: the parts holding them have their tasks. Startup cleanup's file work and
///   aborts are effects too, so a call waits for them once a client's context starts the cleanup. An effect that waits
///   for a client's context isn't in flight, so a call with no client doesn't wait for credentials.
/// - **A store out of reach.** When the writer gave reattach `nil`, not records, since the store couldn't be opened or
///   read, as before the device's first unlock, or keeps its records in memory, since another holder has its file, the
///   call opens no session and returns `.deferred`, unless the session is open or opening already: the session's tasks
///   would have no transfer here, so their ends would be dropped, and the drain after the call would cancel the rest.
///   They wait until a coordinator of the scope that can read the store opens the session and links them: a later one
///   of this process, once this one has drained, as it does when a call that alone leased it returns, or one of a later
///   launch. A transfer started in the scope while this one lives opens the session with no link, so their ends are
///   dropped then and the drain cancels the rest. Reattach reads the store once, so this lasts the coordinator's life.
///   An empty store isn't out of reach.
/// - **Bounded.** Both waits end `backgroundEventsTimeout` after the call reached the coordinator, on the coordinator's
///   clock, which the wake task watches, or once the calling task is cancelled, so the app's completion handler runs
///   even if the session never reports the end. Reattach and the session's opening count toward the bound, but it cuts
///   neither short, nor the writer's flush of the writes queued by then, which follows.
/// - A waiting call keeps the coordinator from draining, as its lease does.
extension TransferCoordinator {
    /// How long a call waits, from when it reaches the coordinator: 20 s, well within the about 30 s the system gives a
    /// relaunched app, so that the store lookup before it and the app's own handler after it fit too.
    static let backgroundEventsTimeout: TimeInterval = 20

    /// What a waiting call waits for.
    enum BackgroundEventsStage {
        /// The session's report of the end of its events.
        case events
        /// The work those events started, until it is done.
        case settling
    }

    /// A call waiting at `stage` until `deadline`.
    struct BackgroundEventsWaiter {
        let id: UInt64
        var stage: BackgroundEventsStage
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    /// Reattaches, opens the session, waits for the end of its events and then for the work they started, at most
    /// `backgroundEventsTimeout` in all, then flushes the writer. The caller's lease keeps the coordinator live
    /// meanwhile.
    ///
    /// - Returns: `.deferred` if the session can't open, as in an app extension, so no event can come, and if the store
    ///   is out of reach with no session open or opening, which then stays closed, for every call while this
    ///   coordinator lives; otherwise `.handled`, never `.unrecognized`.
    func handleBackgroundEvents() async -> S3BackgroundEventsResult {
        let start = environment.clock.now()
        let deadline = start.adding(saturating: Self.backgroundEventsTimeout.nanoseconds)
        let reportsBefore = backgroundEventsReports
        lastBackgroundEventsCall += 1
        let id = lastBackgroundEventsCall
        await finishReattach()
        if isStoreOutOfReach, !hasSession {
            log("handles no background events: its store's records are out of reach, so it leaves its session closed.")
            await writer.flush()
            return .deferred
        }
        // Reattach opens the session only to link its tasks: not once that is through, nor after a failed opening.
        guard (try? await ensureSession()) != nil else {
            log("could not open its session, so it handles no background events.")
            await writer.flush()
            return .deferred
        }
        // The kept report is taken in any case, so it doesn't stay for a later call.
        let reported = takeFinishedBackgroundEvents(reachedAt: start) || backgroundEventsReports > reportsBefore
        await wait(id, at: reported ? .settling : .events, until: deadline)
        await writer.flush()
        return .handled
    }

    /// Whether the session is open or opening, as for this launch's transfers.
    private var hasSession: Bool {
        if case .closed = session {
            return false
        }
        return true
    }

    /// Whether this call, which reached the coordinator at `start`, takes the end of the session's events the registry
    /// kept: one reported at most `backgroundEventsTimeout` before; an older one goes.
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
    private func wait(_ id: UInt64, at stage: BackgroundEventsStage, until deadline: UInt64) async {
        if stage == .settling, isWorkDone(before: deadline) {
            return
        }
        guard !Task.isCancelled else {
            log(Self.cancelledWait)
            return
        }
        guard deadline > environment.clock.now() else {
            log(Self.stoppedWaiting)
            return
        }
        await withTaskCancellationHandler {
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
    /// effects included, and no retry's backoff ends before then, since the retry's task comes only after it.
    private func isWorkDone(before deadline: UInt64) -> Bool {
        isSettled && !transfers.values.contains { entry in
            entry.activeRetryDeadline.map { $0 < deadline } ?? false
        }
    }

    /// The session reported the end of its background events: every call waiting for it waits for the work they
    /// started, which `settle()` ends once it is done, and every call still reattaching or opening the session counts
    /// it. With none waiting, the registry keeps it.
    func finishBackgroundEvents() {
        backgroundEventsReports += 1
        guard backgroundEventsWaiters.contains(where: { $0.stage == .events }) else {
            registry.keepFinishedBackgroundEvents(of: scope, at: environment.clock.now())
            return
        }
        for index in backgroundEventsWaiters.indices {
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
        done.forEach { $0.continuation.resume() }
    }

    /// Lets the calls whose wait reached its bound by `now` return.
    func endBackgroundEventsWaits(reaching now: UInt64) {
        let due = backgroundEventsWaiters.filter { $0.deadline <= now }
        guard !due.isEmpty else {
            return
        }
        backgroundEventsWaiters.removeAll { $0.deadline <= now }
        log(Self.stoppedWaiting)
        due.forEach { $0.continuation.resume() }
    }

    /// Lets call `id` return, if it still waits: its task was cancelled. A pending drain is decided again without it.
    private func endCancelledWait(_ id: UInt64) {
        guard let index = backgroundEventsWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = backgroundEventsWaiters.remove(at: index)
        log(Self.cancelledWait)
        waiter.continuation.resume()
        drainIfIdle()
    }

    private static let stoppedWaiting =
        "stopped waiting for its session's background events, or the work they started, after \(Int(backgroundEventsTimeout)) s."

    private static let cancelledWait = "stopped waiting for its session's background events: the call was cancelled."

    // MARK: - For tests

    /// How many calls wait for the end of the session's background events.
    var backgroundEventsWaiterCount: Int {
        backgroundEventsWaiters.count(where: { $0.stage == .events })
    }

    /// How many calls wait for the work the session's background events started.
    var settlingWaiterCount: Int {
        backgroundEventsWaiters.count(where: { $0.stage == .settling })
    }
}
