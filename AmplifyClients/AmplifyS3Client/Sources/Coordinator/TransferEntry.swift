//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A transfer the coordinator drives: its machine, the handle and operation it reports to, both held weakly, its
/// tasks and its writes.
struct TransferEntry {
    /// Where the abort of a failed or cancelled multipart upload's own upload is (T4); its record waits for it.
    enum AbortState: Equatable {
        /// In flight.
        case pending(uploadId: String)
        /// S3 aborted the upload, has no such upload, or refused it with `AccessDenied`, which a later try would be
        /// too: the record lets go of the upload either way.
        case cleared
        /// It failed otherwise; the record keeps the upload's ID for a later launch's cleanup.
        case failed
    }

    let id: TransferID
    var machine: any TransferMachine
    /// The client whose credentials it runs with: the one that submitted it, even once closed (D16). One loaded from
    /// the store has none until an effect of it needs one or, for an upload running a task it adopted, until it is
    /// linked or a client binds; it then keeps the one it takes (`context(for:)`).
    var context: ServiceContext?
    /// Its handle. Once the app lets go of it, a persisted transfer runs on unobserved, and one that isn't is cancelled.
    weak var handle: (any TransferHandleRef)?
    /// The `S3Operation` around the handle, which `listTransfers` returns while it lives. A result counts as delivered,
    /// so a handle got it, only if this is alive when the handle takes it: a progress stream can hold the handle without
    /// it.
    weak var operation: (any AnyObject & Sendable)?
    let isPersisted: Bool
    /// When it was submitted: every record write carries it as `createdAt`.
    let createdAt: Date
    /// Its place in the order the coordinator took its transfers in, from 1.
    let sequence: UInt64
    /// Tasks just made and not resumed yet, by tag.
    var createdTasks: [TaskTag: any TransferTask] = [:]
    /// Its resumed tasks, by tag. Events of any other task are stale, and dropped (T5), an earlier launch's task of the
    /// same tag included, which its `taskIdentifier` tells apart.
    var liveTasks: [TaskTag: any TransferTask] = [:]
    /// Its tasks paused for their resume data whose completion hasn't come: a 2xx one still reaches the machine (T7).
    var pausedTasks: [TaskTag: any TransferTask] = [:]
    /// Its multipart upload's stopped tasks whose completion hasn't come: each still reaches the machine (T6).
    var stoppingTasks: [TaskTag: any TransferTask] = [:]
    /// The progress its handle was last given.
    var reported: S3TransferProgress
    /// The revision of its latest record write.
    var revision: Int64 = 0
    /// The record it last wrote, which a write after its result starts from.
    var record: TransferRecord?
    /// The abort of its own multipart upload, once its machine asks for it.
    var abort: AbortState?
    /// The number of its latest write, until the writer acknowledges it.
    var unacknowledgedWrite: UInt64?
    /// Its result, from its machine's `.finish` until the handle gets it, after its writes (T3).
    var outcome: TransferOutcome?
    /// `nil` until its result is delivered, then whether a handle got it: whether it took it while the transfer's
    /// `S3Operation` was alive (see `operation`). A failed or cancelled multipart upload's transfer stays until its
    /// abort clears or fails.
    var deliveredToHandle: Bool?
    /// When its machine was last given `.due`, until it is given any other event.
    var lastDue: UInt64?
    /// When the URL presigned for each attempt expires, by the wall clock, until the attempt's task ends.
    var urlExpiries: [TaskTag: Date] = [:]

    init(_ request: TransferRequest, createdAt: Date, sequence: UInt64) {
        self.id = request.id
        self.machine = request.machine
        self.context = request.context
        self.handle = request.handle
        self.operation = request.operation
        self.isPersisted = request.isPersisted
        self.createdAt = createdAt
        self.sequence = sequence
        self.reported = request.machine.progress
    }

    /// A transfer an earlier launch, or a coordinator before this one, saved unfinished as `record`, which `machine` goes
    /// on with: its writes go on from the record's revision and creation date. No handle has it until `listTransfers`
    /// returns it.
    init(reattaching record: TransferRecord, machine: any TransferMachine, sequence: UInt64) {
        self.id = record.id
        self.machine = machine
        self.isPersisted = true
        self.createdAt = record.createdAt
        self.sequence = sequence
        self.reported = machine.progress
        self.revision = record.revision
        self.record = record
    }

    /// Whether `tag`'s task is one the coordinator keeps for it: made, resumed, paused or stopped.
    func has(_ tag: TaskTag) -> Bool {
        keptTask(for: tag) != nil
    }

    /// The task the coordinator keeps for `tag`: made, resumed, paused or stopped.
    func keptTask(for tag: TaskTag) -> (any TransferTask)? {
        createdTasks[tag] ?? liveTasks[tag] ?? pausedTasks[tag] ?? stoppingTasks[tag]
    }

    /// Where the task a completion ends was kept.
    enum KeptTask {
        case live, stopping, paused
    }

    /// Takes the running, stopping or paused task kept for `tag` that a completion from the task with `identifier`
    /// ends; `nil`, taking nothing, if no task is kept for `tag` or the kept one is another task, such as an earlier
    /// launch's with the same tag, whose completion is stale (T5).
    mutating func takeTask(endedBy tag: TaskTag, identifier: Int?) -> KeptTask? {
        if let task = liveTasks[tag], Self.isTask(task, identifiedBy: identifier) {
            liveTasks[tag] = nil
            return .live
        }
        if let task = stoppingTasks[tag], Self.isTask(task, identifiedBy: identifier) {
            stoppingTasks[tag] = nil
            return .stopping
        }
        if let task = pausedTasks[tag], Self.isTask(task, identifiedBy: identifier) {
            pausedTasks[tag] = nil
            return .paused
        }
        return nil
    }

    /// Whether `task` is the task with `identifier`: an unknown identifier, of either, matches by tag alone.
    static func isTask(_ task: any TransferTask, identifiedBy identifier: Int?) -> Bool {
        guard let identifier, let own = task.taskIdentifier else {
            return true
        }
        return own == identifier
    }

    /// Whether it keeps the coordinator from draining: it has a result to deliver or an abort to wait for, work left
    /// that is running or that its handle can still resume, a handle that a queued command holds included, or a task
    /// paused for its resume data or stopped whose completion hasn't come, which may be a 2xx it takes (T7). Otherwise
    /// a paused transfer whose handle is gone waits in the store, if anywhere.
    var keepsCoordinator: Bool {
        outcome != nil || machine.progress.state != .paused || handle != nil || !pausedTasks.isEmpty || !stoppingTasks.isEmpty
    }

    /// Records that `tag`'s attempt got its URL at `date`, and forgets the URLs of the part's older attempts.
    mutating func recordPresign(of tag: TaskTag, at date: Date) {
        urlExpiries = urlExpiries.filter { $0.key.part != tag.part || $0.key.attempt > tag.attempt }
        urlExpiries[tag] = date.addingTimeInterval(TransferCoordinator.presignedURLLifetime)
    }

    /// The deadline to wake it for: its machine's, unless it has finished or its machine left it at or before the
    /// `.due` it was last given, which would wake it again at once and for ever.
    var activeDeadline: UInt64? {
        guard outcome == nil, let deadline = machine.deadline else {
            return nil
        }
        if let lastDue, deadline <= lastDue {
            return nil
        }
        return deadline
    }

    /// When its machine's backoff ends, so its retry can start, if the wake gives it `.due` for that: `nil` while
    /// `activeDeadline` is.
    var activeRetryDeadline: UInt64? {
        activeDeadline == nil ? nil : machine.retryDeadline
    }
}
