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
/// - after `.due`, `deadline` is `nil` or later than `context.now`, and a paused machine's is `nil`, but for a
///   multipart upload's stopped tasks' bounds (T6) and, after a relaunch, its ListParts' backoff. The coordinator arms
///   the wake for no deadline left at or before the `.due` it last gave, until the machine's next event.
/// - a multipart upload starts a part only with a part slot, which the coordinator grants with `.slotGranted` while
///   its uploads hold fewer than its cap; a machine that wants one starts a part with it.
/// - a machine rebuilt from a record, after a relaunch, starts from its record instead of `.start`, and is given
///   `.linked` once, with the tasks of its earlier launch: it resumes those it adopts, and its new attempts go past
///   every one the link names. Startup cleanup may give it `.fail` in place of `.linked`, or later.
protocol TransferMachine: Sendable {
    /// What the transfer's handle shows.
    var progress: S3TransferProgress { get }

    /// When it next wants `.due`, in the clock's nanoseconds; `nil` for never.
    var deadline: UInt64? { get }

    /// A file the transfer holds that no effect will take, which the coordinator deletes once it has delivered the
    /// result, whatever it is, unless the store still holds an unfinished record of the transfer: a download's staged
    /// file while its move waits for the device to be unlocked, or `uploadData`'s staged bytes; `nil` for none.
    var ownedFile: URL? { get }

    /// When a request that failed for a reason that may pass is sent again, while it waits for its backoff to end: an
    /// attempt's, or a multipart upload's part's, Complete's or ListParts'; `nil` otherwise. A part retries only once
    /// it also has a part slot. `deadline` is no later. A `handleBackgroundEvents` call whose bound is later waits
    /// until then, and then for the retry's task or request if it starts. A download's move that waits for the device
    /// to be unlocked isn't a retry.
    var retryDeadline: UInt64? { get }

    /// How many of the coordinator's part slots it holds; only a multipart upload holds any.
    var partSlots: Int { get }

    /// Whether it has a part to start with a slot the coordinator grants it.
    var wantsPartSlot: Bool { get }

    /// Whether it still waits for the copy of `tag`'s part, which otherwise stops before its next step.
    func wantsCopy(for tag: TaskTag) -> Bool

    /// Whether it still waits for the end of `tag`'s stopped task, which it takes as ended after 30 s (T6).
    func awaitsStop(of tag: TaskTag) -> Bool

    /// Whether it still waits for `uploadData`'s bytes to be written, which otherwise stop before their next step.
    var wantsStaging: Bool { get }

    /// A machine rebuilt from a record, as it takes a client's context: an upload takes that client's stall watchdog,
    /// armed at `now` if its task runs and has sent some of its body but not all. Only uploads have one (D14).
    mutating func takeStallWatchdog(_ watchdog: StallWatchdog, now: UInt64)

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction]
}

extension TransferMachine {
    var ownedFile: URL? {
        nil
    }

    /// A machine that never retries has none.
    var retryDeadline: UInt64? {
        nil
    }

    var partSlots: Int {
        0
    }

    var wantsPartSlot: Bool {
        false
    }

    func wantsCopy(for tag: TaskTag) -> Bool {
        false
    }

    func awaitsStop(of tag: TaskTag) -> Bool {
        false
    }

    var wantsStaging: Bool {
        false
    }

    mutating func takeStallWatchdog(_ watchdog: StallWatchdog, now: UInt64) {}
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
    /// The upload's local file is a regular file the app can read, with these attributes.
    case fileInspected(UploadSource.Attributes)
    /// The upload's local file failed its checks, or could not be inspected.
    case inspectFailed(any Error)
    /// `uploadData`'s bytes were written to `file` in the scope's staging directory.
    case dataStaged(URL)
    /// `uploadData`'s bytes could not be written; no file is left.
    case stageFailed(any Error)
    /// The transfer's path resolved to `key`.
    case resolved(key: String)
    /// The transfer's path could not be resolved; the error is an `S3Error`.
    case resolveFailed(any Error)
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
    /// A resumed task ended; one paused for its resume data had finished first, with a 2xx; or one `.stopTask` stopped
    /// ended, whatever its result. A staged file the machine doesn't take with `.readFile` or `.moveFile` is deleted. A
    /// download's failure after which URLSession kept its bytes is a `ResumableDownloadFailure`.
    case completed(TaskTag, Result<TaskResponse, any Error>)
    /// The task for `tag` was cancelled for a pause; `resumeData` is `nil` when URLSession kept none, and `eTag` is that
    /// of its response. A task made from resume data has its own response, which names only the bytes it brought.
    case taskPaused(TaskTag, resumeData: Data?, eTag: String?)
    /// The file `tag`'s download staged was read into memory, then deleted.
    case fileRead(TaskTag, Data)
    /// The file `tag`'s download staged could not be read; it was deleted.
    case readFailed(TaskTag, any Error)
    /// The file `tag`'s download staged, of `size` bytes, was moved to the download's local file.
    case fileMoved(TaskTag, size: Int64)
    /// The file `tag`'s download staged could not be moved; it was deleted, unless the move must wait for its
    /// protection class (`DownloadDestination.Failure.protectionUnavailable`), which changed nothing.
    case moveFailed(TaskTag, any Error)
    /// CreateMultipartUpload made the upload `uploadId`; `key` is the CreateRequest's.
    case created(key: String, uploadId: String)
    /// CreateMultipartUpload failed.
    case createFailed(any Error)
    /// One of the coordinator's part slots is free for the transfer's next part.
    case slotGranted
    /// The bytes of `tag`'s part were copied to `file`, which the machine then owns.
    case partSliced(TaskTag, URL)
    /// The bytes of `tag`'s part could not be copied.
    case sliceFailed(TaskTag, any Error)
    /// CompleteMultipartUpload made the object, with this ETag and version ID.
    case uploadCompleted(eTag: String?, versionID: String?)
    /// CompleteMultipartUpload failed.
    case completeFailed(any Error)
    /// HeadObject read the object a multipart upload S3 no longer has would have made.
    case objectHeaded(MultipartUploadMachine.HeadedObject)
    /// That HeadObject failed.
    case headFailed(any Error)
    /// `deadline` has passed.
    case due
    /// As the session first opens after a relaunch: the tasks of the transfer's earlier launch, which it may adopt.
    /// Only a transfer the coordinator loaded from its store is given it, once.
    case linked(LinkedTasks)
    /// ListParts listed the parts S3 has of a multipart upload found in the store.
    case partsListed([MultipartUploadMachine.ListedPart])
    /// ListParts failed.
    case listPartsFailed(any Error)
    /// Startup cleanup ends a transfer loaded from the store with `error`: one that had not run for 7 days, or an
    /// upload whose local file is missing or changed (§5.9). A multipart upload ends as for a cancel, with its abort,
    /// but one whose ListParts, Complete or HeadObject is in flight, or whose Complete waits to be sent again, ends as
    /// S3's answer decides.
    case fail(S3Error)
}

extension TransferMachine {
    /// Whether `.linked(tasks)` has it adopt a task: asked of a copy, since `transition` changes only the machine.
    func adopts(_ tasks: LinkedTasks, context: TransferMachineContext) -> Bool {
        var copy = self
        return copy.transition(.linked(tasks), context: context).contains { action in
            if case .resumeTask = action {
                return true
            }
            return false
        }
    }
}

/// The tasks of a transfer's earlier launch, as its session first opens after a relaunch (§5.9).
struct LinkedTasks: Sendable, Equatable {
    /// The tasks it may adopt: those the session lists, and those whose end the session reported before it listed them.
    /// It resumes each it adopts, which runs on; the coordinator cancels the others.
    let tags: Set<TaskTag>
    /// The latest attempt of each part that a listed task or a reported event showed: a new attempt goes past it, so an
    /// old task's late event is stale (T5).
    let lastAttempts: [Int: Int]
    /// The staged file each multipart upload's part task sends.
    let partFiles: [TaskTag: URL]
    /// The bytes of its body each task had sent as it was linked, as URLSession counts them; 0, or none, for one whose
    /// end the session reported before it listed it. An adopted upload task is watched for a stall only once it has
    /// sent some.
    let bytesSent: [TaskTag: Int64]

    /// The task of `part`'s latest attempt, if it may adopt it; an older attempt's is stale.
    func current(ofPart part: Int) -> TaskTag? {
        guard let attempt = lastAttempts[part] else {
            return nil
        }
        return tags.first { $0.part == part && $0.attempt == attempt }
    }
}

/// What a machine asks of the coordinator.
enum TransferAction: Sendable {
    /// Checks that `file`, an upload's local file, is a regular file the app can read, and reads its size, modification
    /// date and inode number, on the coordinator's blocking-I/O queue; `.fileInspected` or `.inspectFailed` follows.
    case inspectFile(URL)
    /// Writes `uploadData`'s bytes to a file of the transfer's own in the scope's staging directory, on the
    /// coordinator's blocking-I/O queue, a step at a time while `wantsStaging`; `.dataStaged` or `.stageFailed`
    /// follows.
    case stageData(Data)
    /// Resolves `path` to its object key with the identity ID provider of the client that submitted the transfer;
    /// `.resolved` or `.resolveFailed` follows.
    case resolveKey(S3Path)
    /// Presigns `request` with the credentials of the client that submitted the transfer; `.presigned` or
    /// `.presignFailed` follows.
    case presign(TaskTag, PresignRequest)
    /// Makes a suspended task for `request`; `.taskCreated` or `.taskFailed` follows.
    case startTask(TaskTag, TransportRequest)
    /// Resumes a task that was just made.
    case resumeTask(TaskTag)
    /// Cancels a task; its later events are dropped.
    case cancelTask(TaskTag)
    /// Cancels a task for its resume data; `.taskPaused` follows. Its later events are dropped, but for a 2xx completion
    /// of a task that had finished.
    case pauseTask(TaskTag)
    /// Reads `file`, which `tag`'s download staged, into memory on the coordinator's blocking-I/O queue, then deletes
    /// it; `.fileRead` or `.readFailed` follows.
    case readFile(TaskTag, URL)
    /// Moves `file`, which `tag`'s download staged, to `destination` on the coordinator's blocking-I/O queue, replacing
    /// a file there; a file it can't move is deleted, unless the move must wait for its protection class.
    /// `.fileMoved` or `.moveFailed` follows.
    case moveFile(TaskTag, URL, destination: URL)
    /// Writes the transfer's record, unless it is not persisted; the coordinator sets its revision and its dates.
    case persist(TransferRecord)
    /// Ends the transfer. Its handle gets `outcome` once the transfer's writes so far are saved, or failed.
    case finish(TransferOutcome)
    /// Sends CreateMultipartUpload with the credentials of the client that submitted the transfer; `.created` or
    /// `.createFailed` follows.
    case createUpload(MultipartUploadMachine.CreateRequest)
    /// Copies a part's bytes to a staged file of its own on the coordinator's blocking-I/O queue; `.partSliced` or
    /// `.sliceFailed` follows.
    case slicePart(TaskTag, MultipartUploadMachine.PartSlice)
    /// Presigns an UploadPart for `tag`'s attempt; `.presigned` or `.presignFailed` follows.
    case presignPart(TaskTag, MultipartUploadMachine.PartRequest)
    /// Cancels a running task, whose completion still follows, whatever it is (T6).
    case stopTask(TaskTag)
    /// Deletes a staged part file on the coordinator's blocking-I/O queue, once no task is being made from it.
    case removeFile(URL)
    /// Sends CompleteMultipartUpload; `.uploadCompleted` or `.completeFailed` follows.
    case completeUpload(MultipartUploadMachine.CompleteRequest)
    /// Aborts an upload, with at most one abort in flight per upload ID (T4); nothing follows. A finished transfer's
    /// record keeps its own upload's ID until the abort clears.
    case abortUpload(MultipartUploadMachine.AbortRequest)
    /// Writes the record of a part S3 has, unless the transfer is not persisted.
    case persistPart(PartRecord)
    /// Lists the parts S3 has of a multipart upload found in the store, every page, with the credentials of the client
    /// it runs with; `.partsListed` or `.listPartsFailed` follows.
    case listParts(MultipartUploadMachine.ListPartsRequest)
    /// Reads, with HeadObject, the object a multipart upload S3 no longer has would have made; `.objectHeaded` or
    /// `.headFailed` follows.
    case headObject(MultipartUploadMachine.HeadRequest)
}

extension TransferAction {
    /// Whether the action takes over `file`, a download's staged file, which the coordinator then leaves to it.
    func takes(_ file: URL) -> Bool {
        switch self {
        case .readFile(_, let taken), .moveFile(_, let taken, _):
            taken == file
        case .inspectFile, .stageData, .resolveKey, .presign, .startTask, .resumeTask, .cancelTask, .pauseTask, .persist,
             .finish, .createUpload, .slicePart, .presignPart, .stopTask, .removeFile, .completeUpload, .abortUpload,
             .persistPart, .listParts, .headObject:
            false
        }
    }
}

/// An object URL an attempt presigns, valid for `TransferCoordinator.presignedURLLifetime`.
struct PresignRequest: Sendable, Equatable {
    let method: S3AccessMethod
    let key: String
    let target: BucketTarget
    let accelerate: Bool
    /// For a GET, the `Content-Encoding` S3 is to answer with, which the URL signs; `nil` for the stored one.
    var responseContentEncoding: String?
    /// A PUT's user metadata, which the URL carries as `x-amz-meta-` query items; a GET has none.
    var metadata: [String: String] = [:]
}
