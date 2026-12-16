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

    /// Routes a session event to the transfer whose live task it is from; any other task's is stale.
    func apply(_ event: SessionEvent) {
        let now = environment.clock.now()
        switch event {
        case .progress(let tag, let bytes, let total):
            guard transfers[tag.transfer]?.liveTasks[tag] != nil else {
                return
            }
            step(.progress(tag, bytes: bytes, total: total), for: tag.transfer, now: now)
        case .completed(let tag, let result):
            guard transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag) != nil else {
                deleteStagedFile(of: result)
                return
            }
            step(.completed(tag, result), for: tag.transfer, now: now)
        case .invalidated:
            sessionDidBecomeInvalid()
        }
    }

    /// Deletes the file a stale download staged, which no transfer takes, off the actor. Each attempt stages a file of
    /// its own, so this never deletes a live attempt's.
    private func deleteStagedFile(of result: Result<TaskResponse, any Error>) {
        guard case .success(let response) = result, let file = response.file else {
            return
        }
        Task.detached(priority: Self.taskPriority) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Forgets the effect and gives its result to the transfer it was for. A task made for a transfer that is gone is
    /// cancelled.
    func apply(_ result: EffectResult) {
        effects[result.id] = nil
        let mayBeOnInvalidatedSession = effectsOnInvalidatedSession.remove(result.id) != nil
        let now = environment.clock.now()
        switch result.outcome {
        case .presigned(let tag, let url):
            step(.presigned(tag, url), for: tag.transfer, now: now)
        case .presignFailed(let tag, let error):
            step(.presignFailed(tag, error), for: tag.transfer, now: now)
        case .taskCreated(let tag, let task):
            guard transfers[tag.transfer] != nil, transfers[tag.transfer]?.outcome == nil else {
                task.cancel()
                return
            }
            transfers[tag.transfer]?.createdTasks[tag] = task
            step(.taskCreated(tag), for: tag.transfer, now: now)
            if mayBeOnInvalidatedSession {
                // Asked of the session before its invalidation was applied, so possibly made on it, where it never ends.
                endTaskLeftRunning(tag)
            }
        case .taskFailed(let tag, let error):
            step(.taskFailed(tag, error), for: tag.transfer, now: now)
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

    // MARK: - Actions

    private func carryOut(_ action: TransferAction, for id: TransferID, date: Date) {
        switch action {
        case .presign(let tag, let request):
            guard let context = transfers[id]?.context else {
                return
            }
            launch(.presign(tag, request, context))
        case .startTask(let tag, let request):
            launch(.startTask(tag, request))
        case .resumeTask(let tag):
            resumeTask(tag)
        case .cancelTask(let tag):
            cancelTask(tag)
        case .persist(let record):
            persist(record, for: id, date: date)
        case .finish(let outcome):
            finish(id, with: outcome)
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

    /// Gives the handle, if it is alive, the outcome with the final snapshot, and forgets the transfer.
    private func deliver(_ id: TransferID) {
        guard let entry = transfers.removeValue(forKey: id), let outcome = entry.outcome else {
            return
        }
        entry.handle?.deliver(outcome, final: entry.machine.progress)
    }

    private func reportProgress(of id: TransferID) {
        guard let entry = transfers[id], entry.outcome == nil, entry.machine.progress != entry.reported else {
            return
        }
        transfers[id]?.reported = entry.machine.progress
        entry.handle?.update(entry.machine.progress)
    }

    // MARK: - Effects

    /// Runs `effect` in a task of its own, tracked until its result is applied. A draining coordinator runs none: the
    /// transfer hears it was refused, as it would have from the effect.
    private func launch(_ effect: TransferEffect) {
        lastEffectID += 1
        let id = EffectID(rawValue: lastEffectID)
        guard phase == .live else {
            inbox.yield(.effect(EffectResult(id: id, outcome: effect.refused(with: Self.stoppedTransfers))))
            return
        }
        effects[id] = Task {
            await Self.perform(effect, id: id, on: self)
        }
    }

    /// Runs `effect` off the actor and yields its one result. Being static, it reaches the coordinator only through its
    /// nonisolated members and its async methods.
    private nonisolated static func perform(_ effect: TransferEffect, id: EffectID, on coordinator: TransferCoordinator) async {
        let outcome: EffectOutcome
        switch effect {
        case .presign(let tag, let request, let context):
            do {
                let url = try await ClientCore.perform("presign the transfer request") {
                    try await context.presigner.url(
                        request.method,
                        key: request.key,
                        in: request.target,
                        seconds: presignedURLLifetime,
                        accelerate: request.accelerate
                    )
                }
                outcome = .presigned(tag, url)
            } catch {
                outcome = .presignFailed(tag, error)
            }
        case .startTask(let tag, let request):
            do {
                let session = try await coordinator.ensureSession()
                outcome = try await .taskCreated(tag, session.makeTask(for: request, tag: tag))
            } catch {
                outcome = .taskFailed(tag, error)
            }
        }
        coordinator.inbox.yield(.effect(EffectResult(id: id, outcome: outcome)))
    }
}
