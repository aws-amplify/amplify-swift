//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Reattach (§5.9): the transfers an earlier launch, or an earlier coordinator of the scope, saved go on. It starts
/// when the session is first needed or `listTransfers` first lists, so a lease that runs nothing drains at once.
///
/// 1. The writer waits for the predecessor's store to close, opens the store and reads its records, in order with the
///    writes. A store that keeps its records in memory, because another holder has its file, gives nothing to reattach
///    to, and skips the rest. One that can't be opened or read, as before the device is first unlocked, is read again
///    at the next `listTransfers`, `handleBackgroundEvents` call or session opening, and an open session's tasks are
///    then listed again to link them. Until a read gives the records, the store is out of reach (`isStoreOutOfReach`),
///    for good if it keeps them in memory.
/// 2. `.loaded` rebuilds each unfinished record's machine, with no handle and no client's context, and keeps each
///    finished one no handle got for `listTransfers`, up to `undeliveredLimit`; the rest wait in the store for a later
///    coordinator. An unfinished one it can't rebuild fails: it is saved failed and undelivered, and kept as a finished
///    one is (`failUnrebuilt(_:)`). A delivered one that only waits for its abort is left to startup cleanup. A record
///    of a transfer this coordinator took in before is never reattached, though it may have finished since the writer
///    read it.
/// 3. The session's first opening waits for that, lists the session's tasks and links them by tag: each loaded transfer
///    adopts its latest attempt's task, if the session has it, and starts over, or stays paused, otherwise; one startup
///    cleanup finds stale fails instead of starting over. The rest are cancelled: one with no tag, and one whose
///    transfer isn't live or whose attempt isn't current, checked against the live transfers, so one submitted
///    meanwhile is never cancelled, nor, in a relink, any live transfer's. The session reports the ends of tasks that
///    finished while the app was gone as soon as it opens, so until the link a loaded transfer's events wait, and are
///    applied after it, in order. `ensureSession()` returns to no caller before. A later event of a task the session
///    neither listed nor reported is stale by its `taskIdentifier`, even if a restart repeats its tag. Startup cleanup
///    follows, once a client's context is available.
///
/// A loaded transfer runs with the context of a client it takes once it needs credentials; see
/// `TransferCoordinator+Context.swift`.
extension TransferCoordinator {
    /// How far reattach has come.
    enum Reattach: Equatable {
        /// Not started: nothing has needed the session or listed yet, or the last read of the store failed.
        case idle
        /// The writer is reading the store.
        case loading
        /// The records are applied; the session's next opening links their tasks, or a list relinks an open one's.
        case linking
        /// Linked, or there was nothing to reattach to: the store keeps its records in memory.
        case done
    }

    /// Applies a client's bind, which a transfer found in the store may wait for, the store's records, the session's
    /// tasks, or `listTransfers`'s list.
    func applyReattach(_ input: CoordinatorInput) {
        switch input {
        case .bind(let context):
            bind(context)
        case .loaded(let records):
            reattach(records)
        case .listed(let tasks, let partCopies, let keeps, let applied):
            link(tasks, partCopies: partCopies, keepsEarlierLaunchesTasks: keeps)
            applied()
        case .list(let reply):
            reply(listedTransfers())
        default:
            // `apply` applies the rest.
            break
        }
    }

    /// Binds `context`, once. Then each loaded upload that runs an adopted task without a context takes the first open
    /// one, the effects that waited for a client's context launch, and startup cleanup starts if it waited for one.
    private func bind(_ context: ServiceContext) {
        boundContexts.removeAll { $0.context == nil }
        if !boundContexts.contains(where: { $0.context === context }) {
            boundContexts.append(BoundContext(context: context))
        }
        for id in Array(transfers.keys) {
            takeContextForAdoptedTask(of: id)
        }
        launchEffectsWaitingForContext()
        startCleanupIfDue()
    }

    // MARK: - The store's records

    /// Asks the writer for the store's records (step 1), unless reattach has started. A draining coordinator reattaches
    /// to nothing.
    func startReattach() {
        guard reattach == .idle else {
            return
        }
        guard phase == .live else {
            reattach = .done
            return
        }
        reattach = .loading
        let events = inbox
        writer.load { events.yield(.loaded($0)) }
    }

    /// Applies a read of the store (step 2), oldest first. A memory-only store leaves nothing to reattach to; after one
    /// that failed, the next read reattaches, sparing the transfers taken in until then. Either leaves the store out of
    /// reach, and a read that gives the records brings it back in reach. Past `undeliveredLimit` kept results, a
    /// finished record stays in the store alone, and one last written more than `staleAge` ago is left to startup
    /// cleanup, which removes it. An unfinished record it can't rebuild fails, and only a finished one with no result
    /// to give is skipped.
    func reattach(_ loaded: StoreWriter.Loaded) {
        guard reattach == .loading else {
            return
        }
        defer {
            let waiters = loadWaiters
            loadWaiters = []
            waiters.forEach { $0.resume() }
        }
        let records: [StoredTransfer]
        switch loaded {
        case .records(let read):
            records = read
            isStoreOutOfReach = false
        case .memoryOnly:
            reattach = .done
            takenInBeforeLoad = []
            isStoreOutOfReach = true
            log("has no transfers of earlier launches to resume: its store keeps them in memory.")
            return
        case .unreadable:
            // The next read may hold the records of the transfers taken in until then, which stay spared.
            reattach = .idle
            isStoreOutOfReach = true
            log("could not read its store, so it reads it again at the next list or session opening.")
            return
        }
        let takenIn = takenInBeforeLoad
        takenInBeforeLoad = []
        reattach = .linking
        let target = scope.target
        let now = environment.clock.date()
        var skipped = 0
        var failed = 0
        var left = 0
        var failedCopies: [TransferID: TransferRecord] = [:]
        for stored in records where !takenIn.contains(stored.record.id) && transfers[stored.record.id] == nil
            && undelivered[stored.record.id] == nil {
            let record = stored.record
            if record.isTerminal {
                // A delivered one only waits for its abort, and a stale one goes: startup cleanup sees to both.
                guard !record.delivered, now.timeIntervalSince(record.updatedAt) <= Self.staleAge else {
                    continue
                }
                guard undelivered.count < Self.undeliveredLimit else {
                    left += 1
                    continue
                }
                lastSequence += 1
                guard let finished = UndeliveredTransfer(loaded: record, sequence: lastSequence) else {
                    skipped += 1
                    continue
                }
                undelivered[record.id] = finished
            } else {
                guard let machine = Self.machine(reattaching: stored, in: target) else {
                    failed += 1
                    let unrebuilt = failUnrebuilt(record)
                    failedCopies[record.id] = unrebuilt.record
                    left += unrebuilt.isKept ? 0 : 1
                    continue
                }
                lastSequence += 1
                transfers[record.id] = TransferEntry(reattaching: record, machine: machine, sequence: lastSequence)
                awaitingLink.insert(record.id)
                settleOutsideStep(record.id)
            }
        }
        // Cleanup sees an unrebuilt record as its failed copy, whose abort it sends.
        prepareCleanup(records.map { failedCopies[$0.record.id] ?? $0.record }, skipping: takenIn)
        let skippedNote = (failed > 0 ? ", and failed \(failed) it can't resume" : "") + (skipped > 0 ? ", and skipped \(skipped) with no result" : "")
        let leftNote = left > 0 ? "; it left \(left) finished ones in its store, past the \(Self.undeliveredLimit) it keeps" : ""
        log("loaded \(awaitingLink.count) unfinished and \(undelivered.count) finished transfers from its store\(skippedNote)\(leftNote).")
    }

    /// The machine that goes on with `stored`'s transfer in `target`'s bucket; `nil` for a record it can't go on from.
    static func machine(reattaching stored: StoredTransfer, in target: BucketTarget) -> (any TransferMachine)? {
        switch stored.record.kind {
        case .downloadFile:
            DownloadMachine(reattaching: stored.record, target: target)
        case .uploadFile, .uploadData:
            UploadMachine(reattaching: stored, target: target)
        }
    }

    /// Returns once the store's records are applied, starting reattach if it hasn't: whether the session's next opening
    /// links their tasks.
    func waitForLoad() async -> Bool {
        startReattach()
        if reattach == .loading {
            await withCheckedContinuation { loadWaiters.append($0) }
        }
        return reattach == .linking
    }

    /// Returns once the store's records are applied and, if the store holds its file, the session's tasks linked
    /// (steps 1 to 5), by the session's opening or, for one open before the read, by a relink. A session that fails to
    /// open leaves them to link at its next opening.
    func finishReattach() async {
        guard await waitForLoad() else {
            return
        }
        _ = try? await ensureSession()
        await relink()
    }

    // MARK: - The session's tasks

    /// Links the session's tasks to the loaded transfers (step 5), cancels the rest, applies the events that waited for
    /// the link, in order, and then starts startup cleanup if a client's context is available. `partCopies` names the
    /// part copies staged as the session opened; `keeps` whether the session keeps an earlier launch's tasks.
    func link(_ tasks: [SessionTask], partCopies: Set<String>, keepsEarlierLaunchesTasks keeps: Bool) {
        guard reattach == .linking else {
            return
        }
        reattach = .done
        var listed: [TransferID: [(tag: TaskTag, task: any TransferTask)]] = [:]
        var cancelled = 0
        for listedTask in tasks {
            guard let tag = TaskTag(taskDescription: listedTask.taskDescription) else {
                // No tag of this format: not a transfer's to keep.
                listedTask.task.cancel()
                cancelled += 1
                continue
            }
            if awaitingLink.contains(tag.transfer) {
                listed[tag.transfer, default: []].append((tag, listedTask.task))
            } else if transfers[tag.transfer] == nil || (relinking == nil && transfers[tag.transfer]?.has(tag) != true) {
                // Of no live transfer, or of an attempt that isn't current; a relink spares every live transfer's.
                listedTask.task.cancel()
                cancelled += 1
            }
        }
        let held = heldEvents
        let linking = awaitingLink.sorted { (transfers[$0]?.sequence ?? 0) < (transfers[$1]?.sequence ?? 0) }
        heldEvents = []
        awaitingLink = []
        var stale = 0
        for id in linking {
            stale += link(id, listed: listed[id] ?? [], held: held, partCopies: partCopies, keeps: keeps) ? 1 : 0
        }
        for event in held {
            apply(event)
        }
        log("linked \(linking.count) loaded transfers to the session's \(tasks.count) tasks, \(cancelled) of which were of no transfer; "
            + "\(stale) that had not run for more than \(Self.staleDays) days failed.")
        startCleanupIfDue()
    }

    /// Gives transfer `id` the tasks the session listed for it, and those whose end the session reported before it
    /// listed them, each as made: the step cancels any its machine doesn't adopt. A part's task sends the newest copy
    /// of its part staged for its attempt or an earlier one, since an attempt that presigns its URL again keeps the
    /// copy. A restart still goes past every attempt seen, since staged files are named by tag. A stale one fails
    /// instead, before it starts over (`staleFailure(of:linking:)`).
    ///
    /// - Returns: Whether it failed as stale.
    private func link(
        _ id: TransferID,
        listed: [(tag: TaskTag, task: any TransferTask)],
        held: [SessionEvent],
        partCopies: Set<String>,
        keeps: Bool
    ) -> Bool {
        guard transfers[id]?.outcome == nil, transfers[id] != nil else {
            listed.forEach { $0.task.cancel() }
            return false
        }
        let staging = environment.stagingDirectory(scope)
        var tags: Set<TaskTag> = []
        var lastAttempts: [Int: Int] = [:]
        var partFiles: [TaskTag: URL] = [:]
        var bytesSent: [TaskTag: Int64] = [:]
        func add(_ tag: TaskTag, _ task: any TransferTask) {
            transfers[id]?.createdTasks[tag] = task
            tags.insert(tag)
            bytesSent[tag] = task.bytesSent
            if tag.part > 0 {
                partFiles[tag] = staging.partFile(sentBy: tag, among: partCopies) ?? staging.partFile(for: tag)
            }
        }
        for (tag, task) in listed {
            add(tag, task)
        }
        for event in held {
            guard let tag = event.tag, tag.transfer == id else {
                continue
            }
            lastAttempts[tag.part] = max(lastAttempts[tag.part] ?? 0, tag.attempt)
            if case .completed = event, !tags.contains(tag) {
                // It ended before the listing, which no longer names it; its completion comes after the link.
                add(tag, EndedTask(taskIdentifier: event.taskIdentifier))
            }
        }
        for tag in tags {
            lastAttempts[tag.part] = max(lastAttempts[tag.part] ?? 0, tag.attempt)
        }
        let identifiers = tags.compactMap { transfers[id]?.createdTasks[$0]?.taskIdentifier }.sorted().map(String.init)
        log("links transfer \(id.stringValue) to the earlier launch's tasks [\(identifiers.joined(separator: ", "))].")
        let linked = LinkedTasks(tags: tags, lastAttempts: lastAttempts, partFiles: partFiles, bytesSent: bytesSent)
        let stale = staleFailure(of: id, linking: linked, keepsEarlierLaunchesTasks: keeps)
        step(stale.map(TransferEvent.fail) ?? .linked(linked), for: id, now: environment.clock.now())
        takeContextForAdoptedTask(of: id)
        return stale != nil
    }

    /// Gives loaded upload `id`, if it runs a task it adopted and has no context, the first available, with its
    /// client's stall timeout: no request of the adopted attempt needs credentials, so it would run unwatched (D14).
    private func takeContextForAdoptedTask(of id: TransferID) {
        guard let entry = transfers[id], entry.context == nil, entry.outcome == nil, !entry.liveTasks.isEmpty,
              entry.record?.kind != .downloadFile else {
            return
        }
        _ = context(for: id)
    }
}
/// Stands in for a task whose end the session reported before it listed its tasks, which then no longer named it, until
/// that end is applied.
private struct EndedTask: TransferTask {
    /// The ended task's, from its completion.
    let taskIdentifier: Int?

    func resume() {}

    func cancel() {}

    func cancelProducingResumeData() async -> Data? {
        nil
    }

    var responseETag: String? {
        nil
    }

    var bytesSent: Int64 {
        0
    }
}
