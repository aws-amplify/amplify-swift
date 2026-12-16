//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// One kind of transfer's state machine: a download, a single-part upload or a multipart upload.
///
/// `transition` is pure and total. It changes only the machine, answers every event in every state, never awaits and
/// never runs app code. The coordinator carries out what it returns, in order, gives its handle `progress` after every
/// event, and wakes it with `.due` once `deadline` has passed. Its rules:
/// - it ends with exactly one `.finish`, and then its state is terminal and absorbs every event (T1, T2);
/// - a terminal result that must be saved follows its `.persist` (T3);
/// - every attempt has a new tag, which its presign and its task carry: a retry, a presign again or a resume starts the
///   next attempt (T5);
/// - progress is cumulative and never decreases (T9);
/// - after `.due`, `deadline` is `nil` or later than `context.now`, and a paused machine's is `nil`. The coordinator
///   arms the wake for no deadline left at or before the `.due` it last gave, until the machine's next event.
protocol TransferMachine: Sendable {
    /// What the transfer's handle shows.
    var progress: S3TransferProgress { get }

    /// When it next wants `.due`, in the clock's nanoseconds; `nil` for never.
    var deadline: UInt64? { get }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction]
}

/// What a machine works with besides its own state.
struct TransferMachineContext: Sendable {
    /// The clock's time, in nanoseconds; for `.due`, the time the wake task woke.
    let now: UInt64
    /// The wall-clock time, to compare with a record's dates.
    let date: Date
    let retryPolicy: RetryPolicy
    /// For a task's completion, whether the URL the coordinator presigned for its attempt had expired by then, by the
    /// wall clock. `false` for every other event, and for a task with no presign the coordinator recorded, such as one
    /// made from resume data or adopted after a relaunch.
    var attemptOutlivedItsURL = false
}

extension TransferMachineContext {
    /// `retryPolicy`'s decision after an attempt failed with `error`, given whether it outlived its URL.
    func retryDecision(after error: Error, budget: inout RetryBudget) -> RetryDecision {
        retryPolicy.decision(after: error, budget: &budget, attemptOutlivedItsURL: attemptOutlivedItsURL)
    }
}

/// What a machine is told.
enum TransferEvent: Sendable {
    /// The transfer was submitted.
    case start
    /// Its handle paused, resumed or cancelled it.
    case command(TransferCommand)
    /// The URL presigned for `tag`'s attempt.
    case presigned(TaskTag, URL)
    /// No URL could be presigned for `tag`; the error is an `S3Error`.
    case presignFailed(TaskTag, any Error)
    /// The task for `tag` was made, suspended. Unless the machine resumes it now, the coordinator cancels it.
    case taskCreated(TaskTag)
    /// No task could be made for `tag`.
    case taskFailed(TaskTag, any Error)
    /// A resumed task has moved `bytes` so far.
    case progress(TaskTag, bytes: Int64, total: Int64?)
    /// A resumed task ended.
    case completed(TaskTag, Result<TaskResponse, any Error>)
    /// `deadline` has passed.
    case due
}

/// What a machine asks of the coordinator.
enum TransferAction: Sendable {
    /// Presigns `request` with the credentials of the client that submitted the transfer; `.presigned` or
    /// `.presignFailed` follows.
    case presign(TaskTag, PresignRequest)
    /// Makes a suspended task for `request`; `.taskCreated` or `.taskFailed` follows.
    case startTask(TaskTag, TransportRequest)
    /// Resumes a task that was just made.
    case resumeTask(TaskTag)
    /// Cancels a task; its later events are dropped.
    case cancelTask(TaskTag)
    /// Writes the transfer's record, unless it is not persisted; the coordinator sets its revision and its dates.
    case persist(TransferRecord)
    /// Ends the transfer. Its handle gets `outcome` once the transfer's writes so far are saved, or failed.
    case finish(TransferOutcome)
}

/// An object URL an attempt presigns, valid for `TransferCoordinator.presignedURLLifetime`.
struct PresignRequest: Sendable, Equatable {
    let method: S3AccessMethod
    let key: String
    let target: BucketTarget
    let accelerate: Bool
}
