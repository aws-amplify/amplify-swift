//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// `uploadFile`'s upload of a local file, as a pure and total `TransferMachine`: one PUT, or a multipart upload.
///
/// - The local file is checked first, on the coordinator's blocking-I/O queue: it must be a regular file the app can
///   read. Its size picks the route: a file larger than the multipart threshold, and any upload with server-side
///   encryption, which a query-signed PUT can't carry, go to a `MultipartUploadMachine`, which then gets every event
///   (`UploadMachine+Multipart.swift`). Otherwise its path resolves once, and one PUT uploads it, as follows.
/// - Each attempt presigns a PUT of the key, with the metadata as `x-amz-meta-` query items, and uploads the file with
///   the content type as a header.
/// - A pause cancels the task. An upload task keeps no resume data, so a resume sends the whole file again, from its
///   first byte, with a new URL. A pause that comes after the task finished can't stop it (T7): the upload shows
///   paused until the task's 2xx comes, then takes it, even once a resume has started another attempt.
/// - A failed attempt is retried as `RetryPolicy` says, and a resume starts the count again.
/// - Every attempt after the first checks the file again, and the upload fails with `S3Error.localFile` unless the file
///   still has the inspection's attributes.
/// - The stall watchdog, if the upload has one, is armed only while a task runs, from its first progress report and on
///   each later one, until the task has sent its whole body: a task URLSession holds back sends nothing, and isn't a
///   stall. A stall fails the upload with reason `.stall`.
/// - It is persisted (D15): its record is written once its key is known, then when it pauses, when it resumes, and when
///   it ends, before its handle gets the result (T3). `uploadData`'s upload of its staged file owns that file.
/// - After a relaunch it goes on from its record (`UploadMachine+Reattach.swift`). A task it adopts that has already
///   sent some of its body, but not all, is watched from the link.
struct UploadMachine: TransferMachine {
    /// What the upload asks S3 to store with the file's bytes, and where. A multipart upload sends the content type,
    /// the metadata and the server-side encryption only as headers of its CreateMultipartUpload (D19).
    struct Request: Sendable, Equatable {
        let target: BucketTarget
        /// Sent as the PUT's `Content-Type` header.
        let contentType: String
        /// Sent, as given, as `x-amz-meta-` query items of the presigned PUT.
        let metadata: [String: String]
        /// Whether the PUT, or a multipart upload's parts, go through S3 Transfer Acceleration.
        let accelerate: Bool
        /// Sent only on a multipart upload's CreateMultipartUpload: a query-signed PUT can't carry it, so an upload with
        /// it is a multipart upload (D19).
        let serverSideEncryption: S3ServerSideEncryption?
    }

    enum Phase: Equatable {
        /// Not submitted yet.
        case idle
        /// Waiting for the local file's attributes; `paused` once paused meanwhile.
        case inspecting(paused: Bool)
        /// Waiting for the key; `paused` once paused meanwhile.
        case resolving(paused: Bool)
        /// Checking, before an attempt after the first, or the first since it was loaded from the store, that the local
        /// file still has the attributes the upload inspected, or its record has.
        case verifying
        case presigning(TaskTag)
        case starting(TaskTag)
        case running(TaskTag)
        case backingOff(until: UInt64)
        /// Waiting for the cancelled task's pause to be through; `resumes` once resumed meanwhile.
        case pausing(TaskTag, resumes: Bool)
        case paused
        case finished(S3TransferState)
        /// Handed to `multipart`, which gets every event from then on.
        case multipart
        /// Loaded from the store unfinished, waiting for its earlier launch's tasks (`.linked`); `paused` once paused
        /// meanwhile.
        case reattaching(paused: Bool)
    }

    /// The fixed phrase the error mapper's texts and logs use, after "could not".
    static let action = "upload the file"
    /// The content type an upload sends when its options give none, as V2 does, with no inference (Q14).
    static let defaultContentType = "application/octet-stream"

    let id: TransferID
    let path: S3Path
    /// The file to upload.
    let local: URL
    let request: Request
    /// The API it came from, which its records name.
    let kind: TransferKind
    /// The largest file one PUT uploads; a larger one uses multipart upload.
    let multipartUploadThreshold: Int64
    /// The configured part size, which a multipart upload's parts start from.
    let multipartUploadPartSize: Int64
    // Its state, which only its own handlers change, here and in its `+Attempts`, `+Multipart` and `+Reattach` files.
    var phase = Phase.idle
    /// The local file's attributes, once inspected.
    var attributes: UploadSource.Attributes?
    /// The resolved key, once known.
    var key: String?
    var attempt = 0
    var budget = RetryBudget()
    /// Armed only while a task runs, from its first progress report; `nil` for an upload with no stall timeout.
    var watchdog: StallWatchdog?
    /// The tasks paused while they ran, any of which may have finished first: its 2xx completes the upload (T7).
    var pausedTasks: Set<TaskTag> = []
    /// The uploaded object, once S3 has it.
    var item: S3Item?
    var transferred: Int64 = 0
    /// The multipart upload the inspected file went to, if it did.
    var multipart: MultipartUploadMachine?

    init(
        id: TransferID = .new(),
        path: S3Path,
        local: URL,
        request: Request,
        kind: TransferKind = .uploadFile,
        multipartUploadThreshold: Int64,
        multipartUploadPartSize: Int64,
        watchdog: StallWatchdog? = nil
    ) {
        self.id = id
        self.path = path
        self.local = local
        self.request = request
        self.kind = kind
        self.multipartUploadThreshold = multipartUploadThreshold
        self.multipartUploadPartSize = multipartUploadPartSize
        self.watchdog = watchdog
    }

    /// The bytes sent, never fewer than before (T9): a resume sends the file again from its first byte. Of the file's
    /// size once it is known, or of the bytes sent if they are more, as for a file that grew since. A multipart
    /// upload's own.
    var progress: S3TransferProgress {
        if let multipart {
            return multipart.progress
        }
        return S3TransferProgress(transferredBytes: transferred, totalBytes: attributes.map { max($0.size, transferred) }, state: state)
    }

    var partSlots: Int {
        multipart?.partSlots ?? 0
    }

    var wantsPartSlot: Bool {
        multipart?.wantsPartSlot ?? false
    }

    /// `uploadData`'s staged file; the app's own file is never deleted.
    var ownedFile: URL? {
        kind == .uploadData ? local : nil
    }

    var deadline: UInt64? {
        if let multipart {
            return multipart.deadline
        }
        return switch phase {
        case .backingOff(let until):
            until
        case .running:
            watchdog?.deadline
        default:
            nil
        }
    }

    /// Its backoff's end, or its multipart upload's; never the stall watchdog's.
    var retryDeadline: UInt64? {
        if let multipart {
            return multipart.retryDeadline
        }
        guard case .backingOff(let until) = phase else {
            return nil
        }
        return until
    }

    var currentTag: TaskTag {
        TaskTag(transfer: id, part: 0, attempt: attempt)
    }

    private var state: S3TransferState {
        switch phase {
        case .inspecting(paused: true), .resolving(paused: true), .pausing(_, resumes: false), .paused, .reattaching(paused: true):
            .paused
        case .running:
            .inProgress
        case .idle, .inspecting, .resolving, .verifying, .presigning, .starting, .backingOff, .pausing, .multipart, .reattaching:
            // No bytes move: it waits for its file's checks, the identity ID, credentials, a task or its next attempt.
            .waiting
        case .finished(let state):
            state
        }
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        if phase == .multipart {
            return multipartTransition(event, context: context)
        }
        if case .finished = phase {
            return []
        }
        switch event {
        case .start:
            return start()
        case .command(let command):
            return apply(command)
        case .fileInspected, .inspectFailed, .resolved, .resolveFailed:
            return prepare(event, context: context)
        case .due:
            return due(context)
        case .presigned, .presignFailed, .taskCreated, .taskFailed, .progress, .completed, .taskPaused:
            return attemptEvent(event, context: context)
        case .linked(let tasks):
            return linked(tasks, context: context)
        case .fail(let error):
            // The coordinator cancels the transfer's tasks.
            return finish(.failure(error))
        case .dataStaged, .stageFailed, .fileRead, .readFailed, .fileMoved, .moveFailed, .created, .createFailed, .slotGranted,
             .partSliced, .sliceFailed, .uploadCompleted, .completeFailed, .partsListed, .listPartsFailed, .objectHeaded,
             .headFailed:
            // `uploadData` stages its file before it starts, only a download reads or moves a staged file, and only a
            // multipart upload has the rest.
            return []
        }
    }

    /// `error` as an `S3Error`; the mapper passes an `S3Error` through. URLSession's error for a file it couldn't send
    /// has the texts the inspection gives `kind`'s file for the same problem; the mapper's texts name what it sends.
    static func map(_ error: Error, of kind: TransferKind = .uploadFile) -> S3Error {
        if let unsent = UploadSource.sendFailure(error, of: kind) {
            return unsent
        }
        return S3ErrorMapper.map(error, action: kind.uploadAction) as? S3Error
            ?? .unknown("The client could not \(kind.uploadAction).", S3ErrorMapper.Text.retry, error)
    }
}

// MARK: - Commands, the local file and the path

private extension UploadMachine {
    mutating func start() -> [TransferAction] {
        guard phase == .idle else {
            return []
        }
        if let invalid = UploadSource.validate(local) {
            return finish(.failure(invalid))
        }
        phase = .inspecting(paused: false)
        return [.inspectFile(local)]
    }

    mutating func apply(_ command: TransferCommand) -> [TransferAction] {
        switch command {
        case .pause:
            pause()
        case .resume:
            resume()
        case .cancel:
            // The coordinator cancels the transfer's tasks.
            finish(.failure(Self.cancelled))
        }
    }

    mutating func pause() -> [TransferAction] {
        switch phase {
        case .inspecting:
            phase = .inspecting(paused: true)
            return []
        case .resolving:
            phase = .resolving(paused: true)
            return []
        case .verifying, .presigning, .starting, .backingOff:
            // No task is made for the attempt; one already being made isn't resumed, so the coordinator cancels it. A
            // check of the local file in flight is ignored, and made again by the next attempt.
            phase = .paused
            return persist()
        case .reattaching:
            // Applied once its tasks are linked.
            phase = .reattaching(paused: true)
            return []
        case .running(let tag):
            // An upload task keeps no resume data, so the pause is saved at once.
            watchdog?.disarm()
            pausedTasks.insert(tag)
            phase = .pausing(tag, resumes: false)
            return persist() + [.pauseTask(tag)]
        case .pausing(let tag, _):
            phase = .pausing(tag, resumes: false)
            return []
        case .idle, .paused, .finished, .multipart:
            return []
        }
    }

    mutating func resume() -> [TransferAction] {
        switch phase {
        case .inspecting(paused: true):
            phase = .inspecting(paused: false)
            return []
        case .resolving(paused: true):
            phase = .resolving(paused: false)
            return []
        case .pausing(let tag, _):
            // Saved as the next attempt starts, once the pause is through.
            phase = .pausing(tag, resumes: true)
            return []
        case .paused:
            budget = RetryBudget()
            return beginAttemptAndPersist()
        case .reattaching(paused: true):
            phase = .reattaching(paused: false)
            return []
        case .idle, .inspecting, .resolving, .verifying, .presigning, .starting, .running, .backingOff, .finished, .multipart,
             .reattaching:
            return []
        }
    }

    /// The steps before the first attempt: the local file's checks, then the path; or, before a later attempt or the
    /// first since the upload was loaded from the store, the check of the local file against the first inspection or
    /// its record.
    mutating func prepare(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        if phase == .verifying {
            return verify(event)
        }
        return switch event {
        case .fileInspected(let attributes):
            inspected(attributes, context: context)
        case .inspectFailed(let error):
            inspectFailed(error)
        case .resolved(let key):
            resolved(key)
        case .resolveFailed(let error):
            resolveFailed(error)
        default:
            []
        }
    }

    mutating func inspected(_ attributes: UploadSource.Attributes, context: TransferMachineContext) -> [TransferAction] {
        guard case .inspecting(let paused) = phase else {
            return []
        }
        self.attributes = attributes
        if isMultipart(attributes) {
            return routeToMultipart(attributes, paused: paused, context: context)
        }
        phase = .resolving(paused: paused)
        return [.resolveKey(path)]
    }

    mutating func inspectFailed(_ error: Error) -> [TransferAction] {
        guard case .inspecting = phase else {
            return []
        }
        return finish(.failure(UploadSource.failure(error, of: kind)))
    }

    mutating func resolved(_ key: String) -> [TransferAction] {
        guard case .resolving(let paused) = phase else {
            return []
        }
        // The key is known, so the first record can be written.
        self.key = key
        guard !paused else {
            phase = .paused
            return persist()
        }
        // The file was just inspected, so the first attempt doesn't check it again.
        let first = presignAttempt()
        return persist() + first
    }

    mutating func resolveFailed(_ error: Error) -> [TransferAction] {
        guard case .resolving = phase else {
            return []
        }
        return fail(with: error)
    }

    mutating func due(_ context: TransferMachineContext) -> [TransferAction] {
        switch phase {
        case .backingOff(let until) where context.now >= until:
            return beginAttempt()
        case .running:
            guard watchdog?.check(now: context.now) == true, let interval = watchdog?.interval else {
                return []
            }
            // The coordinator cancels the task as the upload finishes.
            return finish(.failure(.stalled(after: TimeInterval(interval) / 1_000_000_000)))
        default:
            return []
        }
    }
}
