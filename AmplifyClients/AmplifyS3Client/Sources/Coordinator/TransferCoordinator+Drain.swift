//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The drain, and the session it closes.
///
/// The scope's last release yields `.drain` under the registry's lock, so drains reach the inbox in generation order,
/// FIFO with every other input. The coordinator drains only once nothing keeps it, and it decides that and marks itself
/// invalidating in the registry in one synchronous step, so no submit, command or effect result can come between them.
/// After the mark it opens nothing and makes no task; it closes its store and its session, lets go of its staging
/// directory, waits for its predecessor, and only then resolves its own signal, so that a successor never runs beside a
/// live session or an open store (probes C1 and C8).
extension TransferCoordinator {
    /// Whether anything keeps the coordinator from draining: an effect in flight, its store's records still loading or
    /// being linked by a relink, its session opening, a waiting `handleBackgroundEvents` call, or the reattach and
    /// opening one started, until they end, or a transfer with a result to deliver, still running, with a live handle,
    /// or with a paused task whose completion hasn't come. A finished transfer no handle got doesn't: its record stays
    /// for a later one.
    var isRetained: Bool {
        if !effects.isEmpty || reattach == .loading || (reattach == .linking && relinking != nil)
            || !backgroundEventsWaiters.isEmpty || !backgroundEventsOpenings.isEmpty {
            return true
        }
        if case .opening = session {
            return true
        }
        return transfers.values.contains { $0.keepsCoordinator }
    }

    /// Drains if a drain is pending and nothing keeps the coordinator. `apply` calls it after every input, so a drain
    /// refused here is decided again as soon as its last retainer goes.
    func drainIfIdle() {
        guard phase == .live, let generation = pendingDrain, !isRetained else {
            return
        }
        pendingDrain = nil
        // `nil` only if a lease came since: it revived the coordinator, and its release sends a newer drain. `apply`
        // keeps the newest generation, so a stale drain that comes late never replaces that one.
        guard let signal = registry.markInvalidating(scope, generation: generation, coordinator: self) else {
            return
        }
        phase = .draining
        cancelWake()
        Task {
            await finishDraining(signal)
        }
    }

    /// The drain after the mark, on the actor in a task of its own. Nothing still needs the session: every transfer has
    /// ended, or is paused with no handle and no task whose completion is to come. It closes the store before it
    /// resolves the signal, so a successor's store never opens beside this one.
    private func finishDraining(_ signal: InvalidationSignal) async {
        await writer.close()
        if case .open(let open) = session {
            open.invalidateAndCancel()
            if !isSessionInvalid {
                await withCheckedContinuation { invalidationWaiter = $0 }
            }
        }
        session = .closed
        // Nothing stages a file now; a successor's sweep may run once this lets go.
        stagingLock.release()
        await predecessor?.wait()
        signal.resolve()
        registry.didFinishInvalidating(scope, coordinator: self)
        phase = .invalidated
        inbox.finish()
        log("drained.")
    }

    /// The session reported `.invalidated`, after `invalidateAndCancel()` or, while live, because the system invalidated
    /// it; the next task then opens a new one. A session still opening is dropped once its opening is recorded.
    func sessionDidBecomeInvalid() {
        isSessionInvalid = true
        if phase == .live, case .open = session {
            session = .closed
            effectsOnInvalidatedSession = Set(effects.keys)
            failTasksLeftRunning()
        }
        invalidationWaiter?.resume()
        invalidationWaiter = nil
    }

    /// Ends the attempts whose tasks the system's invalidation of the session left running: URLSession reports every
    /// task's end before the invalidation, so such a task was made as the session invalidated, and never ends.
    private func failTasksLeftRunning() {
        let left = transfers.values.flatMap(\.liveTasks.keys).sorted {
            ($0.transfer.stringValue, $0.part, $0.attempt) < ($1.transfer.stringValue, $1.part, $1.attempt)
        }
        left.forEach(endTaskLeftRunning)
    }

    /// Cancels `tag`'s live task and ends its attempt with `NSURLErrorBackgroundSessionWasDisconnected`, which the
    /// retry policy retries on the next session.
    func endTaskLeftRunning(_ tag: TaskTag) {
        guard let task = transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag) else {
            return
        }
        task.cancel()
        log("ended a task the session's invalidation left running.")
        step(.completed(tag, .failure(URLError(.backgroundSessionWasDisconnected))), for: tag.transfer, now: environment.clock.now())
    }

    /// The scope's session, opened on first use once the predecessor's is invalid and the store's records are loaded.
    /// The first opening after records were loaded lists the session's tasks and links them, and returns the session to
    /// no caller until that is applied (§5.9, step 5). Concurrent callers share one opening; after a failed one, or one
    /// whose session reported `.invalidated` as it opened, the next call tries again, and links if this one didn't.
    ///
    /// - Throws: `stoppedTransfers` once the coordinator is draining, `appExtensionTransfers` in an app extension,
    ///   which opens no session, what opening threw, or `LiveSession.closing` if the session it opened is gone by the
    ///   time this caller resumes: it reported `.invalidated` as it opened or since, or a newer opening replaced it.
    func ensureSession() async throws -> any TransferSession {
        guard phase == .live else {
            throw Self.stoppedTransfers
        }
        guard !environment.bundle.isAppExtension else {
            throw Self.appExtensionTransfers
        }
        if case .open(let open) = session {
            return open
        }
        let opening: Task<any TransferSession, Error>
        if case .opening(let pending) = session {
            opening = pending
        } else {
            opening = makeOpening()
            session = .opening(opening)
            isSessionInvalid = false
        }
        let result = await opening.result
        // Awaited, so checked again: the first caller back records the outcome.
        if case .opening(let pending) = session, pending == opening {
            record(result)
        }
        guard case .open(let open) = session else {
            throw result.failure ?? (phase == .live ? LiveSession.closing : Self.stoppedTransfers)
        }
        return open
    }

    /// The opening, at `taskPriority`, whatever the priority of the first caller, which may be the app's own task.
    private func makeOpening() -> Task<any TransferSession, Error> {
        let transport = environment.transport
        let target = scope
        let staging = staging
        let previous = predecessor
        let events = inbox
        let blockingIO = blockingIO
        return Task(priority: Self.taskPriority) {
            await previous?.wait()
            // The loaded transfers come first: the session reports their tasks' ends as soon as it opens.
            let links = await self.waitForLoad()
            let session = try await transport.openSession(for: target, staging: staging) { events.yield(.session($0)) }
            if links {
                await Self.listTasks(of: session, staging: staging, on: blockingIO, into: events)
            }
            return session
        }
    }

    /// Links the loaded transfers to the session's tasks when the session is open but didn't link them, since it opened
    /// before the store could be read. The link spares every live transfer's task, which an effect of it may have made
    /// after the listing began. One relink runs at a time, and the coordinator doesn't drain meanwhile.
    func relink() async {
        guard phase == .live, reattach == .linking, case .open(let open) = session else {
            return
        }
        if let relinking {
            await relinking.value
            return
        }
        let staging = environment.stagingDirectory(scope)
        let events = inbox
        let blockingIO = blockingIO
        let listing = Task(priority: Self.taskPriority) {
            await Self.listTasks(of: open, staging: staging, on: blockingIO, into: events)
        }
        relinking = listing
        log("relinks the session it opened before it could read its store.")
        await listing.value
        relinking = nil
    }

    /// Lists `session`'s tasks and the part copies staged now, yields them for the link (§5.9, step 5), with whether
    /// the session keeps an earlier launch's tasks, and returns once the link is applied.
    private nonisolated static func listTasks(
        of session: any TransferSession,
        staging: StagingDirectory,
        on blockingIO: BlockingIO,
        into events: AsyncStream<CoordinatorInput>.Continuation
    ) async {
        let tasks = await session.allTasks()
        let copies = (try? await blockingIO.run { staging.partCopies() }) ?? []
        let keeps = session.keepsEarlierLaunchesTasks
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let listed = CoordinatorInput.listed(tasks, partCopies: copies, keepsEarlierLaunchesTasks: keeps) { continuation.resume() }
            if case .terminated = events.yield(listed) {
                continuation.resume()
            }
        }
    }

    /// Records an opening's result. A session that opens once the coordinator is draining is closed at once.
    private func record(_ result: Result<any TransferSession, Error>) {
        guard case .success(let opened) = result, phase == .live else {
            if case .success(let opened) = result {
                opened.invalidateAndCancel()
            }
            session = .closed
            return
        }
        // `isSessionInvalid` was reset as this opening began, so only this session can have set it.
        session = isSessionInvalid ? .closed : .open(opened)
    }
}

private extension Result {
    var failure: Failure? {
        guard case .failure(let error) = self else {
            return nil
        }
        return error
    }
}
