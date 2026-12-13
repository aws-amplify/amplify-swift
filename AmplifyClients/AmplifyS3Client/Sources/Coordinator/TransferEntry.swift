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
        /// S3 aborted the upload, or has no such upload.
        case cleared
        /// It failed; the record keeps the upload's ID for a later launch's cleanup.
        case failed
    }

    let id: TransferID
    var machine: any TransferMachine
    /// The client that submitted it, whose credentials it runs with.
    let context: ServiceContext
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
    /// Its resumed tasks, by tag. Events of any other task are stale, and dropped (T5).
    var liveTasks: [TaskTag: any TransferTask] = [:]
    /// Its tasks paused for their resume data whose completion hasn't come: a 2xx one still reaches the machine (T7).
    var pausedTasks: Set<TaskTag> = []
    /// Its multipart upload's stopped tasks whose completion hasn't come: each still reaches the machine (T6).
    var stoppingTasks: Set<TaskTag> = []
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
}
