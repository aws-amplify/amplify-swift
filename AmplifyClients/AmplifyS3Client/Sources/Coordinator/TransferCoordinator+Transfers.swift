//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension TransferCoordinator {
    /// Gives `event` to the transfer's machine, carries out what it asks in order, and gives the handle its progress. A
    /// finished transfer ignores every event (T2), and the file a download staged, a part's copy or `uploadData`'s
    /// staging made for it goes.
    func step(_ event: TransferEvent, for id: TransferID, now: UInt64) {
        guard transfers[id] != nil, transfers[id]?.outcome == nil else {
            discardFiles(of: event)
            return
        }
        if case .due = event {
            transfers[id]?.lastDue = now
        } else {
            transfers[id]?.lastDue = nil
        }
        let date = environment.clock.date()
        var context = TransferMachineContext(now: now, date: date, retryPolicy: environment.retryPolicy)
        switch event {
        case .presigned(let tag, _):
            transfers[id]?.recordPresign(of: tag, at: date)
        case .completed(let tag, _):
            if let expiry = transfers[id]?.urlExpiries.removeValue(forKey: tag) {
                context.attemptOutlivedItsURL = date >= expiry
            }
        default:
            break
        }
        guard let actions = transfers[id]?.machine.transition(event, context: context) else {
            return
        }
        // Queued before the actions run, so it is queued before a `.finish` delivers the outcome.
        removeStagedFile(of: event, unlessTakenBy: actions)
        for action in actions {
            carryOut(action, for: id, date: date)
        }
        settleTasks(of: id)
        if let deadline = transfers[id]?.activeDeadline {
            armWake(for: deadline)
        }
        reportProgress(of: id)
    }

    /// After a step's actions: forgets the stopped tasks the machine took as ended, keeps the transfer among the part
    /// slots' users if its machine wants or holds one, and cancels a task just made that the machine didn't resume.
    private func settleTasks(of id: TransferID) {
        // A stop the machine took as ended after 30 s is forgotten, so it no longer keeps the coordinator (T6).
        if let entry = transfers[id], !entry.stoppingTasks.isEmpty {
            transfers[id]?.stoppingTasks = entry.stoppingTasks.filter { entry.machine.awaitsStop(of: $0.key) }
        }
        // From its machine's state, not its kind: a multipart upload is an UploadMachine too.
        if let machine = transfers[id]?.machine, machine.wantsPartSlot || machine.partSlots > 0 {
            partSlotUsers.insert(id)
        }
        // A task just made that the machine didn't resume is unwanted.
        if let unwanted = transfers[id]?.createdTasks.values, !unwanted.isEmpty {
            transfers[id]?.createdTasks = [:]
            unwanted.forEach { $0.cancel() }
        }
    }

    /// What `event` holds for a finished transfer, which takes nothing: the file a download staged, a part's copy or
    /// `uploadData`'s staging made goes, and a pause's resume data is discarded.
    private func discardFiles(of event: TransferEvent) {
        removeStagedFile(of: event, unlessTakenBy: [])
        discardResumeData(of: event)
        switch event {
        case .partSliced(_, let file), .dataStaged(let file):
            blockingIO.remove(file)
        default:
            break
        }
    }

    /// Deletes the file a completion staged unless one of `actions` took it, so a download's error body, or a file its
    /// finished transfer no longer wants, never stays behind.
    private func removeStagedFile(of event: TransferEvent, unlessTakenBy actions: [TransferAction]) {
        guard case .completed(_, .success(let response)) = event, let file = response.file,
              !actions.contains(where: { $0.takes(file) }) else {
            return
        }
        blockingIO.remove(file)
    }

    /// Discards the resume data of a pause that a cancel or release overtook: a task made from it that nothing resumes,
    /// which `apply` cancels and lets go, so URLSession deletes the bytes it kept.
    private func discardResumeData(of event: TransferEvent) {
        guard case .taskPaused(let tag, let data?, _) = event else {
            return
        }
        launch(.startTask(TaskTag(transfer: tag.transfer, part: tag.part, attempt: 0), .resumeDownload(data)))
    }

    /// Routes a session event to the transfer whose live task it is from, the completion of a task a multipart upload
    /// stopped, whatever it is (T6), and a 2xx completion of a task paused for its resume data, which had finished
    /// first (T7); any other task's is stale. The task is the one kept for the event's tag only if their
    /// `taskIdentifier`s match, so a late event of an earlier launch's task never takes the place of a restart that
    /// repeats its tag. An event of a transfer loaded from the store waits until its tasks are linked, since the
    /// session reports the ends of tasks that finished while the app was gone as soon as it opens. The end of the
    /// session's background events goes to the calls waiting for it.
    func apply(_ event: SessionEvent) {
        if let tag = event.tag, awaitingLink.contains(tag.transfer) {
            heldEvents.append(event)
            return
        }
        let now = environment.clock.now()
        switch event {
        case .progress(let tag, let bytes, let total, let task):
            guard let live = transfers[tag.transfer]?.liveTasks[tag], TransferEntry.isTask(live, identifiedBy: task) else {
                return
            }
            step(.progress(tag, bytes: bytes, total: total), for: tag.transfer, now: now)
        case .completed(let tag, let result, let task):
            switch transfers[tag.transfer]?.takeTask(endedBy: tag, identifier: task) {
            case .live?, .stopping?:
                step(.completed(tag, result), for: tag.transfer, now: now)
            case .paused? where result.isSuccess:
                step(.completed(tag, result), for: tag.transfer, now: now)
            case .paused?, nil:
                dropStale(tag, result, task: task)
            }
        case .invalidated:
            sessionDidBecomeInvalid()
        case .finishedBackgroundEvents:
            finishBackgroundEvents()
        }
    }

    /// Drops a stale completion, and the file it staged, unless the transfer keeps another task of its tag, such as a
    /// restart that repeats an earlier launch's attempt: that task stages its own download under the same name.
    private func dropStale(_ tag: TaskTag, _ result: Result<TaskResponse, any Error>, task: Int?) {
        guard let kept = transfers[tag.transfer]?.keptTask(for: tag) else {
            deleteStagedFile(of: result)
            return
        }
        let ended = task.map(String.init) ?? "unknown"
        let own = kept.taskIdentifier.map(String.init) ?? "unknown"
        log("drops the end of task \(ended) of transfer \(tag.transfer.stringValue): its task for that attempt is task \(own).")
    }

    /// Deletes the file a stale download staged, which no transfer takes, on the blocking-I/O queue. Each attempt
    /// stages a file of its own, so this never deletes a live attempt's.
    private func deleteStagedFile(of result: Result<TaskResponse, any Error>) {
        guard case .success(let response) = result, let file = response.file else {
            return
        }
        blockingIO.remove(file)
    }

    /// Forgets the effect and gives its result to the transfer it was for; an abort's settles the abort, and startup
    /// cleanup's goes to the cleanup. A task made for a transfer that is gone is cancelled, and a staged file whose
    /// removal waited for its tasks goes after the last.
    func apply(_ result: EffectResult) {
        effects[result.id] = nil
        let mayBeOnInvalidatedSession = effectsOnInvalidatedSession.remove(result.id) != nil
        let released = releaseStartingFile(of: result.outcome)
        defer {
            if let released {
                blockingIO.remove(released)
            }
        }
        switch result.outcome {
        case .taskCreated(let tag, let task):
            guard transfers[tag.transfer] != nil, transfers[tag.transfer]?.outcome == nil else {
                task.cancel()
                return
            }
            transfers[tag.transfer]?.createdTasks[tag] = task
        case .multipart(.aborted(let uploadId)):
            return abortEnded(uploadId, .cleared)
        case .multipart(.abortFailed(let uploadId, let error)):
            return abortEnded(uploadId, AbortAnswer(failure: error))
        case .cleanup(let outcome):
            return applyCleanup(outcome)
        default:
            break
        }
        guard let routed = result.outcome.routed else {
            return
        }
        step(routed.event, for: routed.transfer, now: environment.clock.now())
        if mayBeOnInvalidatedSession, case .taskCreated(let tag, _) = result.outcome {
            // Asked of the session before its invalidation was applied, so possibly made on it, where it never ends.
            endTaskLeftRunning(tag)
        }
    }

    /// The writer finished `token`'s write. If it was the transfer's last and the transfer has finished, its handle gets
    /// the result now (T3).
    func acknowledge(_ token: StoreToken) {
        pendingWrites -= 1
        guard transfers[token.transfer]?.unacknowledgedWrite == token.write else {
            return
        }
        transfers[token.transfer]?.unacknowledgedWrite = nil
        if transfers[token.transfer]?.outcome != nil {
            deliver(token.transfer)
        }
    }

    /// Cancels transfer `id` once nothing could get its result: it isn't persisted, so `listTransfers` never returns
    /// it, and its handle is gone.
    func cancelIfUnobserved(_ id: TransferID) {
        guard let entry = transfers[id], !entry.isPersisted, entry.handle == nil, entry.outcome == nil else {
            return
        }
        log("cancels transfer \(id.stringValue): it isn't persisted, and its handle is gone.")
        step(.command(.cancel), for: id, now: environment.clock.now())
    }

    // MARK: - Actions

    private func carryOut(_ action: TransferAction, for id: TransferID, date: Date) {
        switch action {
        case .resumeTask(let tag):
            resumeTask(tag)
        case .cancelTask(let tag):
            cancelTask(tag)
        case .pauseTask(let tag):
            pauseTask(tag)
        case .persist(let record):
            persist(record, for: id, date: date)
        case .finish(let outcome):
            finish(id, with: outcome)
        case .stopTask, .removeFile, .persistPart, .abortUpload:
            carryOutMultipart(action, for: id, date: date)
        case .inspectFile, .stageData, .resolveKey, .presign, .startTask, .readFile, .moveFile, .createUpload, .slicePart,
             .presignPart, .completeUpload, .listParts, .headObject:
            launchEffect(of: action, for: id)
        }
    }

    /// Launches the effect that `action`, of transfer `id`, asks for.
    private func launchEffect(of action: TransferAction, for id: TransferID) {
        switch action {
        case .inspectFile(let file):
            launch(.inspectFile(id, file))
        case .stageData(let data):
            launch(.stageData(id, data, staging))
        case .resolveKey(let path):
            launch(for: id) { .resolveKey(id, path, $0) }
        case .presign(let tag, let request):
            launch(for: id) { .presign(tag, request, $0) }
        case .startTask(let tag, let request):
            if case .upload(_, let file) = request {
                startingUploadFiles[tag] = file
            }
            launch(.startTask(tag, request))
        case .readFile(let tag, let file):
            launch(.readFile(tag, file))
        case .moveFile(let tag, let file, let destination):
            launch(.moveFile(tag, file, destination: destination))
        case .createUpload, .slicePart, .presignPart, .completeUpload, .listParts, .headObject:
            launchMultipartEffect(of: action, for: id)
        case .resumeTask, .cancelTask, .pauseTask, .persist, .finish, .stopTask, .removeFile, .persistPart, .abortUpload:
            // `carryOut` carries these out itself.
            break
        }
    }

    /// Resumes a task just made; a draining coordinator cancels it instead.
    private func resumeTask(_ tag: TaskTag) {
        guard let task = transfers[tag.transfer]?.createdTasks.removeValue(forKey: tag) else {
            return
        }
        guard phase == .live else {
            task.cancel()
            return
        }
        transfers[tag.transfer]?.liveTasks[tag] = task
        task.resume()
    }

    private func cancelTask(_ tag: TaskTag) {
        let created = transfers[tag.transfer]?.createdTasks.removeValue(forKey: tag)
        let live = transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag)
        (created ?? live)?.cancel()
    }

    /// Forgets `tag`'s task, so the completion its cancel brings is dropped (T5), then cancels it for its resume data
    /// in an effect. Without a task the machine hears there's no resume data. A running task is kept as paused until
    /// its completion comes, which reaches the machine if it is a 2xx.
    private func pauseTask(_ tag: TaskTag) {
        let live = transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag)
        let created = transfers[tag.transfer]?.createdTasks.removeValue(forKey: tag)
        if let live {
            transfers[tag.transfer]?.pausedTasks[tag] = live
        }
        launch(.pauseTask(tag, live ?? created))
    }

    /// Enqueues a write of `record` at the transfer's next revision, created when the transfer was submitted and updated
    /// at `date`, unless the transfer isn't persisted or the coordinator is draining. The transfer keeps it, for a write
    /// after its result.
    func persist(_ record: TransferRecord, for id: TransferID, date: Date) {
        guard record.id == id, let entry = transfers[id], entry.isPersisted, phase == .live else {
            return
        }
        var record = record
        record.revision = entry.revision + 1
        record.createdAt = entry.createdAt
        record.updatedAt = date
        if enqueue(.upsert(record), of: id) {
            transfers[id]?.revision = record.revision
            transfers[id]?.record = record
        }
    }

    /// Enqueues `write` of transfer `id`, counted until the writer acknowledges it.
    ///
    /// - Returns: `false` if the writer has closed.
    func enqueue(_ write: StoreWriter.Write, of id: TransferID) -> Bool {
        lastWrite += 1
        guard writer.enqueue(write, token: StoreToken(transfer: id, write: lastWrite)) else {
            return false
        }
        pendingWrites += 1
        transfers[id]?.unacknowledgedWrite = lastWrite
        return true
    }

    /// Records the transfer's outcome and cancels its tasks. The handle gets it at once, unless one of the transfer's
    /// writes isn't acknowledged yet (T3). Its effects waiting for a client's context are dropped, but an abort; a
    /// transfer loaded from the store links no task now, so the listing cancels those of its earlier launch.
    private func finish(_ id: TransferID, with outcome: TransferOutcome) {
        guard var entry = transfers[id], entry.outcome == nil else {
            return
        }
        dropEffectsWaitingForContext(of: id)
        awaitingLink.remove(id)
        for task in Array(entry.createdTasks.values) + Array(entry.liveTasks.values) {
            task.cancel()
        }
        entry.createdTasks = [:]
        entry.liveTasks = [:]
        // Cancelled when they were stopped.
        entry.stoppingTasks = [:]
        entry.outcome = outcome
        transfers[id] = entry
        if entry.unacknowledgedWrite == nil {
            deliver(id)
        }
    }

    /// Gives the handle, if it is alive, the outcome with the final snapshot, once, deletes the file the transfer owns,
    /// then settles the record: see `closeRecord(of:)`. A handle got the result only if the transfer's `S3Operation` was
    /// alive then: a progress stream can hold the handle without it, and can't read the result. The file goes only now,
    /// once the terminal record is saved (T3), so a relaunch never finds an unfinished record whose file is gone, and
    /// only once no task is being made from it. It goes only if the last record the transfer wrote is terminal, or it
    /// wrote none: if a drain dropped the terminal write, as for a command applied while the coordinator drains, the
    /// file stays with the unfinished record that names it, for the next coordinator.
    private func deliver(_ id: TransferID) {
        guard let entry = transfers[id], let outcome = entry.outcome, entry.deliveredToHandle == nil else {
            return
        }
        // Read before the handle resumes the tasks awaiting `value`: each holds the operation only until it returns.
        let hasOperation = entry.operation != nil
        let took = entry.handle?.deliver(outcome, final: entry.machine.progress) ?? false
        transfers[id]?.deliveredToHandle = took && hasOperation
        // A drain drops the terminal write, and the store's unfinished record still names the file (T3).
        if let file = entry.machine.ownedFile, entry.record?.isTerminal ?? (entry.revision == 0) {
            removeFile(file)
        }
        closeRecord(of: id)
    }

    private func reportProgress(of id: TransferID) {
        guard let entry = transfers[id], entry.outcome == nil, entry.machine.progress != entry.reported else {
            return
        }
        transfers[id]?.reported = entry.machine.progress
        entry.handle?.update(entry.machine.progress)
    }
}

private extension Result where Success == TaskResponse {
    /// Whether it is a response with a 2xx status.
    var isSuccess: Bool {
        guard case .success(let response) = self else {
            return false
        }
        return (200 ..< 300).contains(response.statusCode)
    }
}
