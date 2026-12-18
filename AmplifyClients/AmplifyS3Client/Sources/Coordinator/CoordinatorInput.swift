//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Everything that reaches a coordinator. Its pump applies each in the order it was yielded, one at a time.
enum CoordinatorInput: Sendable {
    /// A transfer API's new transfer.
    case submit(TransferRequest)
    /// A client leased the scope, or registered for it while the coordinator runs: credentials for transfers no client
    /// submitted, such as those found after a relaunch.
    case bind(ServiceContext)
    /// A read of the store's records, when the coordinator's session is first needed or `listTransfers` first lists
    /// (§5.9), and again after a read that failed: the records, or why there are none.
    case loaded(StoreWriter.Loaded)
    /// The tasks the scope's session listed as it first opened, to link to the loaded transfers, with the names of the
    /// part copies staged then and whether the session keeps an earlier launch's tasks; the opening returns the session
    /// to no caller until `applied` runs.
    case listed([SessionTask], partCopies: Set<String>, keepsEarlierLaunchesTasks: Bool, applied: @Sendable () -> Void)
    /// `listTransfers`: the scope's persisted transfers, each with its operation, for `reply`.
    case list(@Sendable ([S3Transfer]) -> Void)
    /// A handle's pause, resume or cancel, in the order the app called them. It holds `sender`, the handle, until it is
    /// applied, so the handle's weak slot can't empty while a command it sent waits, and no drain comes before it.
    case command(TransferID, TransferCommand, sender: any AnyObject & Sendable)
    /// What the scope's session reported.
    case session(SessionEvent)
    /// An effect's one result.
    case effect(EffectResult)
    /// The store writer finished a write, saved or not.
    case persisted(StoreToken)
    /// The wake task armed as `generation` woke at `now`; any other generation's tick is stale.
    case tick(generation: UInt64, now: UInt64)
    /// A transfer's handle deinitialized.
    case handleReleased(TransferID)
    /// The scope's last lease went at `generation`; a lease since then makes it stale.
    case drain(generation: UInt64)
    /// Runs `body` once every input yielded before it has been applied.
    case barrier(@Sendable () -> Void)
}

/// A new transfer, as a transfer API submits it.
struct TransferRequest: Sendable {
    let id: TransferID
    let machine: any TransferMachine
    /// Held strongly until the coordinator takes the transfer in, and weakly from then on.
    let handle: any TransferHandleRef
    /// The `S3Operation` around the handle, also held weakly once taken in.
    let operation: (any AnyObject & Sendable)?
    /// The client that submitted it; the transfer runs with its credentials, even after the client is released.
    let context: ServiceContext
    /// Whether its records are written to the store; `downloadData` transfers' are not.
    let isPersisted: Bool
}

/// Identifies one effect in the coordinator's effects map.
struct EffectID: Hashable, Sendable {
    let rawValue: UInt64
}

/// Work that suspends. It runs off the actor in a task of its own, reaches the coordinator only through its async
/// methods, and yields one result.
enum TransferEffect: Sendable {
    /// Checks and reads the attributes of transfer `id`'s local file on the blocking-I/O queue.
    case inspectFile(TransferID, URL)
    /// Writes transfer `id`'s bytes to its file in `staging` on the blocking-I/O queue, a step at a time.
    case stageData(TransferID, Data, StagingDirectory)
    /// Resolves transfer `id`'s path with `context`'s identity ID provider, that of the client that submitted it.
    case resolveKey(TransferID, S3Path, ServiceContext)
    /// Presigns `request` with `context`, the credentials and SDK configurations of the client that submitted the
    /// transfer.
    case presign(TaskTag, PresignRequest, ServiceContext)
    /// Opens the session if it is not open, then makes a suspended task for `request`.
    case startTask(TaskTag, TransportRequest)
    /// Cancels `tag`'s task, if it has one, for its resume data.
    case pauseTask(TaskTag, (any TransferTask)?)
    /// Reads a staged download into memory on the blocking-I/O queue, then deletes it.
    case readFile(TaskTag, URL)
    /// Moves a staged download to its local file on the blocking-I/O queue, or deletes it if it can't.
    case moveFile(TaskTag, URL, destination: URL)
    /// A multipart upload's SDK call, or its part's copy or presign.
    case multipart(MultipartEffect)
    /// Startup cleanup's file work on the blocking-I/O queue.
    case cleanup(CleanupEffect)

    /// The result of an effect refused because the coordinator is draining.
    func refused(with error: Error) -> EffectOutcome {
        switch self {
        case .inspectFile(let id, _):
            .inspectFailed(id, error)
        case .stageData(let id, _, _):
            .stageFailed(id, error)
        case .resolveKey(let id, _, _):
            .resolveFailed(id, error)
        case .presign(let tag, _, _):
            .presignFailed(tag, error)
        case .startTask(let tag, _):
            .taskFailed(tag, error)
        case .pauseTask(let tag, _):
            .taskPaused(tag, resumeData: nil, eTag: nil)
        case .readFile(let tag, _):
            .readFailed(tag, error)
        case .moveFile(let tag, _, _):
            .moveFailed(tag, error)
        case .multipart(let effect):
            effect.refused(with: error)
        case .cleanup(let effect):
            // A refused cleanup checks and deletes nothing.
            .cleanup(effect.nothingFound)
        }
    }
}

/// An effect's result.
struct EffectResult: Sendable {
    let id: EffectID
    let outcome: EffectOutcome
}

/// What an effect came back with.
enum EffectOutcome: Sendable {
    /// Transfer `id`'s local file is a regular file the app can read, with these attributes.
    case fileInspected(TransferID, UploadSource.Attributes)
    /// Transfer `id`'s local file failed its checks, or could not be inspected.
    case inspectFailed(TransferID, any Error)
    /// Transfer `id`'s bytes are in `file`.
    case dataStaged(TransferID, URL)
    /// Transfer `id`'s bytes could not be written; no file is left.
    case stageFailed(TransferID, any Error)
    /// Transfer `id`'s path resolved to `key`.
    case resolved(TransferID, key: String)
    /// Transfer `id`'s path could not be resolved; the error is an `S3Error`.
    case resolveFailed(TransferID, any Error)
    /// The URL presigned for `tag`.
    case presigned(TaskTag, URL)
    /// No URL could be presigned for `tag`; the error is an `S3Error`.
    case presignFailed(TaskTag, any Error)
    /// The task for `tag`, suspended.
    case taskCreated(TaskTag, any TransferTask)
    /// No task could be made for `tag`.
    case taskFailed(TaskTag, any Error)
    /// `tag`'s task was cancelled for its resume data, `nil` if URLSession kept none or there was no task, and `eTag`
    /// is its response's.
    case taskPaused(TaskTag, resumeData: Data?, eTag: String?)
    /// The bytes of `tag`'s staged download.
    case fileRead(TaskTag, Data)
    /// `tag`'s staged download could not be read.
    case readFailed(TaskTag, any Error)
    /// `tag`'s staged download, of `size` bytes, is at its local file.
    case fileMoved(TaskTag, size: Int64)
    /// `tag`'s staged download could not be moved to its local file.
    case moveFailed(TaskTag, any Error)
    /// What a multipart upload's SDK call or part copy came back with.
    case multipart(MultipartOutcome)
    /// What startup cleanup's file work found.
    case cleanup(CleanupOutcome)

    /// The transfer the outcome is for, and the event its machine is given; `.taskCreated`'s once the task is kept.
    /// `nil` for an abort's or startup cleanup's, which the coordinator settles itself.
    var routed: (transfer: TransferID, event: TransferEvent)? {
        switch self {
        case .fileInspected(let id, let attributes):
            (id, .fileInspected(attributes))
        case .inspectFailed(let id, let error):
            (id, .inspectFailed(error))
        case .dataStaged(let id, let file):
            (id, .dataStaged(file))
        case .stageFailed(let id, let error):
            (id, .stageFailed(error))
        case .resolved(let id, let key):
            (id, .resolved(key: key))
        case .resolveFailed(let id, let error):
            (id, .resolveFailed(error))
        case .presigned(let tag, let url):
            (tag.transfer, .presigned(tag, url))
        case .presignFailed(let tag, let error):
            (tag.transfer, .presignFailed(tag, error))
        case .taskCreated(let tag, _):
            (tag.transfer, .taskCreated(tag))
        case .taskFailed(let tag, let error):
            (tag.transfer, .taskFailed(tag, error))
        case .taskPaused(let tag, let resumeData, let eTag):
            (tag.transfer, .taskPaused(tag, resumeData: resumeData, eTag: eTag))
        case .fileRead(let tag, let data):
            (tag.transfer, .fileRead(tag, data))
        case .readFailed(let tag, let error):
            (tag.transfer, .readFailed(tag, error))
        case .fileMoved(let tag, let size):
            (tag.transfer, .fileMoved(tag, size: size))
        case .moveFailed(let tag, let error):
            (tag.transfer, .moveFailed(tag, error))
        case .multipart(let outcome):
            outcome.routed
        case .cleanup:
            nil
        }
    }
}

/// Identifies a store write in its acknowledgement.
struct StoreToken: Hashable, Sendable {
    /// The transfer written.
    let transfer: TransferID
    /// The write's number; a coordinator numbers its writes from 1.
    let write: UInt64
}
