//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension TransferCoordinator {
    /// Gives `event` to the transfer's machine, carries out what it asks in order, and gives the handle its progress. A
    /// finished transfer ignores every event (T2).
    func step(_ event: TransferEvent, for id: TransferID, now: UInt64) {
        guard transfers[id] != nil, transfers[id]?.outcome == nil else {
            removeStagedFile(of: event, unlessTakenBy: [])
            discardResumeData(of: event)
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
        // A task just made that the machine didn't resume is unwanted.
        if let unwanted = transfers[id]?.createdTasks.values, !unwanted.isEmpty {
            transfers[id]?.createdTasks = [:]
            unwanted.forEach { $0.cancel() }
        }
        if let deadline = transfers[id]?.activeDeadline {
            armWake(for: deadline)
        }
        reportProgress(of: id)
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

    /// Routes a session event to the transfer whose live task it is from, and a 2xx completion of a task paused for its
    /// resume data, which had finished first (T7); any other task's is stale.
    func apply(_ event: SessionEvent) {
        let now = environment.clock.now()
        switch event {
        case .progress(let tag, let bytes, let total):
            guard transfers[tag.transfer]?.liveTasks[tag] != nil else {
                return
            }
            step(.progress(tag, bytes: bytes, total: total), for: tag.transfer, now: now)
        case .completed(let tag, let result):
            if transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag) != nil {
                step(.completed(tag, result), for: tag.transfer, now: now)
            } else if transfers[tag.transfer]?.pausedTasks.remove(tag) != nil, case .success(let response) = result,
                      (200 ..< 300).contains(response.statusCode) {
                step(.completed(tag, result), for: tag.transfer, now: now)
            } else {
                deleteStagedFile(of: result)
            }
        case .invalidated:
            sessionDidBecomeInvalid()
        }
    }

    /// Deletes the file a stale download staged, which no transfer takes, on the blocking-I/O queue. Each attempt
    /// stages a file of its own, so this never deletes a live attempt's.
    private func deleteStagedFile(of result: Result<TaskResponse, any Error>) {
        guard case .success(let response) = result, let file = response.file else {
            return
        }
        blockingIO.remove(file)
    }

    /// Forgets the effect and gives its result to the transfer it was for. A task made for a transfer that is gone is
    /// cancelled.
    func apply(_ result: EffectResult) {
        effects[result.id] = nil
        let mayBeOnInvalidatedSession = effectsOnInvalidatedSession.remove(result.id) != nil
        if case .taskCreated(let tag, let task) = result.outcome {
            guard transfers[tag.transfer] != nil, transfers[tag.transfer]?.outcome == nil else {
                task.cancel()
                return
            }
            transfers[tag.transfer]?.createdTasks[tag] = task
        }
        let routed = result.outcome.routed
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
        case .inspectFile, .resolveKey, .presign, .startTask, .readFile, .moveFile:
            launchEffect(of: action, for: id)
        }
    }

    /// Launches the effect that `action`, of transfer `id`, asks for.
    private func launchEffect(of action: TransferAction, for id: TransferID) {
        switch action {
        case .inspectFile(let file):
            launch(.inspectFile(id, file))
        case .resolveKey(let path):
            launch(for: id) { .resolveKey(id, path, $0) }
        case .presign(let tag, let request):
            launch(for: id) { .presign(tag, request, $0) }
        case .startTask(let tag, let request):
            launch(.startTask(tag, request))
        case .readFile(let tag, let file):
            launch(.readFile(tag, file))
        case .moveFile(let tag, let file, let destination):
            launch(.moveFile(tag, file, destination: destination))
        case .resumeTask, .cancelTask, .pauseTask, .persist, .finish:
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
        if live != nil {
            transfers[tag.transfer]?.pausedTasks.insert(tag)
        }
        launch(.pauseTask(tag, live ?? created))
    }

    /// Enqueues a write of `record` at the transfer's next revision, created when the transfer was submitted and updated
    /// at `date`, unless the transfer isn't persisted or the coordinator is draining.
    private func persist(_ record: TransferRecord, for id: TransferID, date: Date) {
        guard record.id == id, let entry = transfers[id], entry.isPersisted, phase == .live else {
            return
        }
        var record = record
        record.revision = entry.revision + 1
        record.createdAt = entry.createdAt
        record.updatedAt = date
        if enqueue(.upsert(record), of: id) {
            transfers[id]?.revision = record.revision
        }
    }

    /// Enqueues `write` of transfer `id`, counted until the writer acknowledges it.
    ///
    /// - Returns: `false` if the writer has closed.
    private func enqueue(_ write: StoreWriter.Write, of id: TransferID) -> Bool {
        lastWrite += 1
        guard writer.enqueue(write, token: StoreToken(transfer: id, write: lastWrite)) else {
            return false
        }
        pendingWrites += 1
        transfers[id]?.unacknowledgedWrite = lastWrite
        return true
    }

    /// Records the transfer's outcome and cancels its tasks. The handle gets it at once, unless one of the transfer's
    /// writes isn't acknowledged yet (T3).
    private func finish(_ id: TransferID, with outcome: TransferOutcome) {
        guard var entry = transfers[id], entry.outcome == nil else {
            return
        }
        for task in Array(entry.createdTasks.values) + Array(entry.liveTasks.values) {
            task.cancel()
        }
        entry.createdTasks = [:]
        entry.liveTasks = [:]
        entry.outcome = outcome
        transfers[id] = entry
        if entry.unacknowledgedWrite == nil {
            deliver(id)
        }
    }

    /// Gives the handle, if it is alive, the outcome with the final snapshot, and forgets the transfer. If its
    /// `S3Operation` was alive then, the app has the result, and the record is deleted; otherwise the terminal record
    /// stays, undelivered, for `listTransfers`, also when a progress stream holds the handle, since a stream can't read
    /// the result.
    private func deliver(_ id: TransferID) {
        guard let entry = transfers.removeValue(forKey: id), let outcome = entry.outcome else {
            return
        }
        // Read before the handle resumes the tasks awaiting `value`: each holds the operation only until it returns.
        let hasOperation = entry.operation != nil
        let took = entry.handle?.deliver(outcome, final: entry.machine.progress) ?? false
        let delivered = took && hasOperation
        if let file = entry.machine.ownedFile {
            blockingIO.remove(file)
        }
        // A revision means a record was written. The writer skips this if the transfer's store failed.
        if delivered, entry.revision > 0 {
            _ = enqueue(.delete, of: id)
        }
    }

    private func reportProgress(of id: TransferID) {
        guard let entry = transfers[id], entry.outcome == nil, entry.machine.progress != entry.reported else {
            return
        }
        transfers[id]?.reported = entry.machine.progress
        entry.handle?.update(entry.machine.progress)
    }

    // MARK: - Effects

    /// Launches the effect `make` builds with the context of the client that submitted transfer `id`.
    private func launch(for id: TransferID, _ make: (ServiceContext) -> TransferEffect) {
        guard let context = transfers[id]?.context else {
            return
        }
        launch(make(context))
    }

    /// Runs `effect` in a task of its own, tracked until its result is applied. A draining coordinator runs none: the
    /// transfer hears it was refused, as it would have from the effect.
    private func launch(_ effect: TransferEffect) {
        lastEffectID += 1
        let id = EffectID(rawValue: lastEffectID)
        guard phase == .live else {
            abandon(effect)
            inbox.yield(.effect(EffectResult(id: id, outcome: effect.refused(with: Self.stoppedTransfers))))
            return
        }
        effects[id] = Task {
            await Self.perform(effect, id: id, on: self)
        }
    }

    /// Lets go of what a refused effect would have taken: the task it was to pause, or the file it was to read or move.
    private func abandon(_ effect: TransferEffect) {
        switch effect {
        case .pauseTask(_, let task):
            task?.cancel()
        case .readFile(_, let file), .moveFile(_, let file, _):
            blockingIO.remove(file)
        case .inspectFile, .resolveKey, .presign, .startTask:
            break
        }
    }

    /// Runs `effect` off the actor and yields its one result. Being static, it reaches the coordinator only through its
    /// nonisolated members and its async methods.
    private nonisolated static func perform(_ effect: TransferEffect, id: EffectID, on coordinator: TransferCoordinator) async {
        let outcome: EffectOutcome = switch effect {
        case .inspectFile(let transfer, let file):
            await inspect(file, of: transfer, on: coordinator.blockingIO)
        case .resolveKey(let transfer, let path, let context):
            await resolve(path, of: transfer, with: context)
        case .presign(let tag, let request, let context):
            await presign(request, for: tag, with: context)
        case .startTask(let tag, let request):
            await startTask(request, for: tag, on: coordinator)
        case .pauseTask(let tag, let task):
            await pause(task, for: tag)
        case .readFile(let tag, let file):
            await read(file, for: tag, on: coordinator.blockingIO)
        case .moveFile(let tag, let file, let destination):
            await move(file, to: destination, for: tag, on: coordinator.blockingIO)
        }
        coordinator.inbox.yield(.effect(EffectResult(id: id, outcome: outcome)))
    }

    private nonisolated static func inspect(_ file: URL, of transfer: TransferID, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileInspected(transfer, blockingIO.inspect(file))
        } catch {
            return .inspectFailed(transfer, error)
        }
    }

    /// Resolves `path` as the request APIs do: the identity ID provider, user code, runs here and never in `apply`.
    private nonisolated static func resolve(_ path: S3Path, of transfer: TransferID, with context: ServiceContext) async -> EffectOutcome {
        do {
            var paths = context.pathResolver()
            return try await .resolved(transfer, key: paths.key(for: path))
        } catch {
            return .resolveFailed(transfer, error)
        }
    }

    private nonisolated static func presign(_ request: PresignRequest, for tag: TaskTag, with context: ServiceContext) async -> EffectOutcome {
        do {
            let url = try await ClientCore.perform("presign the transfer request") {
                try await context.presigner.url(
                    request.method,
                    key: request.key,
                    in: request.target,
                    seconds: presignedURLLifetime,
                    accelerate: request.accelerate,
                    responseContentEncoding: request.responseContentEncoding,
                    metadata: request.metadata
                )
            }
            return .presigned(tag, url)
        } catch {
            return .presignFailed(tag, error)
        }
    }

    private nonisolated static func startTask(_ request: TransportRequest, for tag: TaskTag, on coordinator: TransferCoordinator) async -> EffectOutcome {
        do {
            let session = try await coordinator.ensureSession()
            return try await .taskCreated(tag, session.makeTask(for: request, tag: tag))
        } catch {
            return .taskFailed(tag, error)
        }
    }

    /// Cancels `task` for its resume data, then reads the `ETag` its response had, if one came.
    private nonisolated static func pause(_ task: (any TransferTask)?, for tag: TaskTag) async -> EffectOutcome {
        let resumeData = await task?.cancelProducingResumeData()
        return .taskPaused(tag, resumeData: resumeData, eTag: task?.responseETag)
    }

    private nonisolated static func read(_ file: URL, for tag: TaskTag, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileRead(tag, blockingIO.readAndRemove(file))
        } catch {
            return .readFailed(tag, error)
        }
    }

    private nonisolated static func move(_ file: URL, to destination: URL, for tag: TaskTag, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileMoved(tag, size: blockingIO.moveOrRemove(file, to: destination, for: tag.transfer))
        } catch {
            return .moveFailed(tag, error)
        }
    }
}
