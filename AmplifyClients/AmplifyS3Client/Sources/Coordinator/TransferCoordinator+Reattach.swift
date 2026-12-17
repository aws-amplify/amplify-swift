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
///    at the next `listTransfers` or session opening, and an open session's tasks are then listed again to link them.
/// 2. `.loaded` rebuilds each unfinished record's machine, with no handle and no client's context, and keeps each
///    finished one no handle got for `listTransfers`, up to `undeliveredLimit`; the rest wait in the store for a later
///    coordinator. An unfinished one it can't rebuild fails: it is saved failed and undelivered, and kept as a finished
///    one is (`failUnrebuilt(_:)`). A delivered one that only waits for its abort is left to startup cleanup. A record
///    of a transfer this coordinator took in before is never reattached, though it may have finished since the writer
///    read it.
/// 3. The session's first opening waits for that, lists the session's tasks and links them by tag: each loaded transfer
///    adopts its latest attempt's task, if the session has it, and starts over, or stays paused, otherwise. The rest
///    are cancelled: one with no tag, and one whose transfer isn't live or whose attempt isn't current, checked against
///    the live transfers, so one submitted meanwhile is never cancelled, nor, in a relink, any live transfer's. The
///    session reports the ends of tasks that finished while the app was gone as soon as it opens, so until the link a
///    loaded transfer's events wait, and are applied after it, in order. `ensureSession()` returns to no caller before.
///    A later event of a task the session neither listed nor reported is stale by its `taskIdentifier`, even if a
///    restart repeats its tag.
///
/// A loaded transfer takes a client's context the first time an effect of it needs credentials: the first open client
/// bound to the coordinator, then the first registered for the scope; never a closed or released client's. It keeps
/// that context, as a transfer a client started keeps its client's (D16). Until there is one, those effects wait and an
/// upload has no stall watchdog; then it takes that client's stall timeout, since the upload's own isn't saved. An
/// upload that runs a task it adopted takes one at once, at the link or the next bind, so the watchdog watches that task.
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

    /// An effect of a transfer that waits for a client's context.
    struct ContextWait: Sendable {
        let transfer: TransferID
        /// Whether it still runs once the transfer has finished, as an abort does.
        let outlivesTransfer: Bool
        /// What the machine hears in its place if a cancel comes first, for an effect whose result the cancel waits
        /// for; `nil` for any other, which the cancel's finish drops.
        let ifCancelled: EffectOutcome?
        let make: @Sendable (ServiceContext) -> TransferEffect
    }

    /// Applies a client's bind, which a transfer found in the store may wait for, the store's records, the session's
    /// tasks, or `listTransfers`'s list.
    func applyReattach(_ input: CoordinatorInput) {
        switch input {
        case .bind(let context):
            bind(context)
        case .loaded(let records):
            reattach(records)
        case .listed(let tasks, let partCopies, let applied):
            link(tasks, partCopies: partCopies)
            applied()
        case .list(let reply):
            reply(listedTransfers())
        default:
            // `apply` applies the rest.
            break
        }
    }

    /// Binds `context`, once. Then each loaded upload that runs an adopted task without a context takes the first open
    /// one, and the effects that waited for a client's context launch.
    private func bind(_ context: ServiceContext) {
        boundContexts.removeAll { $0.context == nil }
        if !boundContexts.contains(where: { $0.context === context }) {
            boundContexts.append(BoundContext(context: context))
        }
        for id in Array(transfers.keys) {
            takeContextForAdoptedTask(of: id)
        }
        launchEffectsWaitingForContext()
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
    /// that failed, the next read reattaches, sparing the transfers taken in until then. Past `undeliveredLimit` kept
    /// results, a finished record stays in the store alone. An unfinished record it can't rebuild fails, and only a
    /// finished one with no result to give is skipped.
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
        case .memoryOnly:
            reattach = .done
            takenInBeforeLoad = []
            log("has no transfers of earlier launches to resume: its store keeps them in memory.")
            return
        case .unreadable:
            // The next read may hold the records of the transfers taken in until then, which stay spared.
            reattach = .idle
            log("could not read its store, so it reads it again at the next list or session opening.")
            return
        }
        let takenIn = takenInBeforeLoad
        takenInBeforeLoad = []
        reattach = .linking
        let target = scope.target
        var skipped = 0
        var failed = 0
        var left = 0
        for stored in records where !takenIn.contains(stored.record.id) && transfers[stored.record.id] == nil
            && undelivered[stored.record.id] == nil {
            let record = stored.record
            if record.isTerminal {
                // A delivered one only waits for its abort, which startup cleanup sends.
                guard !record.delivered else {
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
                    left += failUnrebuilt(record) ? 0 : 1
                    continue
                }
                lastSequence += 1
                transfers[record.id] = TransferEntry(reattaching: record, machine: machine, sequence: lastSequence)
                awaitingLink.insert(record.id)
                settleOutsideStep(record.id)
            }
        }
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

    /// Links the session's tasks to the loaded transfers (step 5), cancels the rest, and then applies the events that
    /// waited for the link, in order. `partCopies` names the part copies staged as the session opened.
    func link(_ tasks: [SessionTask], partCopies: Set<String>) {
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
        for id in linking {
            link(id, listed: listed[id] ?? [], held: held, partCopies: partCopies)
        }
        for event in held {
            apply(event)
        }
        log("linked \(linking.count) loaded transfers to the session's \(tasks.count) tasks, \(cancelled) of which were of no transfer.")
    }

    /// Gives transfer `id` the tasks the session listed for it, and those whose end the session reported before it
    /// listed them, each as made: the step cancels any its machine doesn't adopt. A part's task sends the newest copy of
    /// its part staged for its attempt or an earlier one, since an attempt that presigns its URL again keeps the copy.
    /// A restart still goes past every attempt seen, since staged files are named by tag.
    private func link(
        _ id: TransferID,
        listed: [(tag: TaskTag, task: any TransferTask)],
        held: [SessionEvent],
        partCopies: Set<String>
    ) {
        guard transfers[id]?.outcome == nil, transfers[id] != nil else {
            listed.forEach { $0.task.cancel() }
            return
        }
        let staging = environment.stagingDirectory(scope)
        var tags: Set<TaskTag> = []
        var lastAttempts: [Int: Int] = [:]
        var partFiles: [TaskTag: URL] = [:]
        func add(_ tag: TaskTag, _ task: any TransferTask) {
            transfers[id]?.createdTasks[tag] = task
            tags.insert(tag)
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
        step(.linked(LinkedTasks(tags: tags, lastAttempts: lastAttempts, partFiles: partFiles)), for: id, now: environment.clock.now())
        takeContextForAdoptedTask(of: id)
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

    // MARK: - A client's context

    /// The context transfer `id` runs with: its client's, or for one loaded from the store, the first open one bound to
    /// the coordinator, else registered for its scope, which it then keeps, with its client's stall timeout; `nil` until
    /// there is one.
    func context(for id: TransferID) -> ServiceContext? {
        guard let entry = transfers[id] else {
            return nil
        }
        if let context = entry.context {
            return context
        }
        guard let available = availableContext else {
            return nil
        }
        transfers[id]?.context = available
        if let watchdog = StallWatchdog(clientTimeout: available.settings.progressStallTimeout, uploadTimeout: nil) {
            transfers[id]?.machine.takeStallWatchdog(watchdog, now: environment.clock.now())
            settleOutsideStep(id)
        }
        return available
    }

    /// After a change to transfer `id`'s machine outside `step`, as it is rebuilt or takes a stall watchdog: arms the
    /// wake for its deadline, and keeps it among the part slots' users if it wants or holds one, as `step` does.
    private func settleOutsideStep(_ id: TransferID) {
        if let deadline = transfers[id]?.activeDeadline {
            armWake(for: deadline)
        }
        if let machine = transfers[id]?.machine, machine.wantsPartSlot || machine.partSlots > 0 {
            partSlotUsers.insert(id)
        }
    }

    /// The first open context bound to the coordinator, then the first registered for its scope. A client bound by a
    /// lease, or registered while the coordinator runs, is bound; one released or closed is skipped.
    private var availableContext: ServiceContext? {
        if let bound = boundContexts.lazy.compactMap(\.context).first(where: { !$0.isClosed }) {
            return bound
        }
        return registry.contexts(for: scope).first { !$0.isClosed }
    }

    /// Keeps `wait` until a context comes.
    func waitForContext(_ wait: ContextWait) {
        if !awaitingContext.contains(where: { $0.transfer == wait.transfer }) {
            log("transfer \(wait.transfer.stringValue) waits for an open client of its bucket, for credentials.")
        }
        awaitingContext.append(wait)
    }

    /// Launches, in order, the effects that waited for a context, once there is one, unless the coordinator drains.
    func launchEffectsWaitingForContext() {
        guard phase == .live, !awaitingContext.isEmpty, availableContext != nil else {
            return
        }
        let waiting = awaitingContext
        awaitingContext = []
        for wait in waiting {
            launch(for: wait.transfer, outlivesTransfer: wait.outlivesTransfer, ifCancelled: wait.ifCancelled, wait.make)
        }
    }

    /// Drops transfer `id`'s effects that wait for a context, but those that outlive it, as it finishes.
    func dropEffectsWaitingForContext(of id: TransferID) {
        awaitingContext.removeAll { $0.transfer == id && !$0.outlivesTransfer }
    }

    /// After transfer `id`'s cancel: drops each effect of it that waits for a context and whose result the cancel waits
    /// for, never sent, and gives the machine what it would hear in its place. So a multipart upload whose
    /// CreateMultipartUpload waits for a context ends at once, with no upload to abort.
    func cancelEffectsWaitingForContext(of id: TransferID) {
        let cancelled = awaitingContext.filter { $0.transfer == id && $0.ifCancelled != nil }
        guard !cancelled.isEmpty else {
            return
        }
        awaitingContext.removeAll { $0.transfer == id && $0.ifCancelled != nil }
        for routed in cancelled.compactMap({ $0.ifCancelled?.routed }) {
            step(routed.event, for: routed.transfer, now: environment.clock.now())
        }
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
}
