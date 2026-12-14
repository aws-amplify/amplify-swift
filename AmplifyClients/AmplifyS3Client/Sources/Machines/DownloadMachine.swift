//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A download, `downloadData`'s into memory or `downloadFile`'s to a local file, as a pure and total `TransferMachine`.
///
/// - Its path resolves once, with the identity ID provider of the client that submitted it.
/// - A new download presigns a GET of the key, with `Range: bytes=L-U` when it has a range; an attempt from resume data
///   reuses the paused task's URL. On the coordinator's blocking-I/O queue, the file the download staged is read into
///   memory and deleted, or moved to the local file, replacing a file there.
/// - A pause cancels the task for its resume data, and the first one pins its response's `ETag`: the version the
///   download is for. A resume continues from that data; URLSession asks for the rest with `If-Range`, which S3 doesn't
///   document, and joins what comes back to the kept bytes without checking its `ETag`. So a resumed response of
///   another version is never taken: its result is deleted, a pause of it drops its resume data, and a ranged one that
///   brings the whole object is cancelled at its first progress.
/// - Without usable resume data the next attempt downloads the range again from its first byte, since a download task
///   keeps its bytes only in its resume data, with `If-Match` on the pinned version. A 412 there means the object
///   changed: the download starts again from its first byte once, and the next time it fails.
/// - A failed attempt is retried as `RetryPolicy` says, and a resume starts the count again. An attempt from resume
///   data that gets no response, or a 416 for an offset past the end of what S3 has now, falls back to a new download
///   at once, uncounted.
/// - A pause that comes after the task finished is a no-op (T7): the download takes its result. So is a pause while the
///   staged file is read or moved, the last step; a cancel then wins over a read, but not over a move, which changes
///   the app's file.
/// - Only a download to a local file is persisted (D15): its record is written once its key is known, then when it
///   pauses, with the resume data and the pinned `ETag`, when it resumes, and when it ends, before its handle gets the
///   result (T3). A result in memory has no one to go to after a relaunch.
/// - After a relaunch it goes on from its record (`DownloadMachine+Reattach.swift`).
struct DownloadMachine: TransferMachine {
    /// Where a finished download goes.
    enum Destination: Equatable {
        /// Into memory, for `downloadData`; never persisted.
        case memory
        /// To this local file, for `downloadFile`; persisted.
        case file(URL)
    }

    enum Phase: Equatable {
        /// Not submitted yet.
        case idle
        /// Waiting for the key; `paused` once paused meanwhile.
        case resolving(paused: Bool)
        case presigning(TaskTag)
        /// Waiting for the task, which `fromResumeData` makes from the paused task's resume data.
        case starting(TaskTag, fromResumeData: Bool)
        case running(TaskTag, fromResumeData: Bool)
        case backingOff(until: UInt64)
        /// Waiting for the resume data; `resumes` once resumed meanwhile.
        case pausing(TaskTag, resumes: Bool)
        case paused
        /// Waiting for the staged file's bytes.
        case reading(TaskTag)
        /// Waiting for the staged file to be moved to the local file.
        case moving(TaskTag)
        case finished(S3TransferState)
        /// Loaded from the store unfinished, waiting for its earlier launch's tasks (`.linked`); `paused` once paused
        /// meanwhile.
        case reattaching(paused: Bool)
    }

    /// The fixed phrase the error mapper's texts and logs use, after "could not".
    static let action = "download the object"

    let id: TransferID
    let path: S3Path
    let target: BucketTarget
    let accelerate: Bool
    let range: ClosedRange<Int64>?
    let destination: Destination
    // Its state, which only its own handlers change, here and in its `+Attempts` and `+Reattach` files.
    var phase = Phase.idle
    /// The resolved key, once known.
    var key: String?
    var attempt = 0
    var budget = RetryBudget()
    /// The paused task's resume data, until a task made from it runs.
    var resumeData: Data?
    /// The `ETag` of the version the download is for, from the first paused task's response, until the download starts
    /// over for a changed object. A later attempt must get that version: it is sent as `If-Match`.
    var eTag: String?
    /// The tag of a task paused without resume data, which may have finished first, until the next attempt.
    var finishing: TaskTag?
    /// Whether the download started again from its first byte because the object changed.
    var hasRestarted = false
    /// The object, from the response whose file is being read or moved.
    var item: S3Item?
    var transferred: Int64 = 0
    var total: Int64?

    init(
        id: TransferID = .new(),
        path: S3Path,
        target: BucketTarget,
        accelerate: Bool,
        range: ClosedRange<Int64>?,
        destination: Destination = .memory
    ) {
        self.id = id
        self.path = path
        self.target = target
        self.accelerate = accelerate
        self.range = range
        self.destination = destination
        self.total = range.flatMap(Self.size(of:))
    }

    /// Whether its records are written: only a download to a local file's are (D15).
    var isPersisted: Bool {
        destination != .memory
    }

    /// The bytes received, never fewer than before (T9), of the range's size when it has one, else of the size
    /// URLSession reports from `Content-Length`; never of fewer than the bytes counted, which a version the download
    /// started over from may have taken past the result's size.
    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: transferred, totalBytes: total, state: state)
    }

    var deadline: UInt64? {
        guard case .backingOff(let until) = phase else {
            return nil
        }
        return until
    }

    var retryDeadline: UInt64? {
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
        case .resolving(paused: true), .pausing(_, resumes: false), .paused, .reattaching(paused: true):
            .paused
        case .running, .reading, .moving:
            .inProgress
        case .idle, .resolving, .presigning, .starting, .backingOff, .pausing, .reattaching:
            // No bytes move: it waits for its turn, the identity ID, credentials, a task or its next attempt.
            .waiting
        case .finished(let state):
            state
        }
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        if case .finished = phase {
            return []
        }
        switch event {
        case .start:
            return start()
        case .command(let command):
            return apply(command)
        case .resolved(let key):
            return resolved(key)
        case .resolveFailed(let error):
            return resolveFailed(error)
        case .due:
            return due(context)
        case .presigned, .presignFailed, .taskCreated, .taskFailed, .progress, .completed, .taskPaused, .fileRead,
             .readFailed, .fileMoved, .moveFailed:
            return attemptEvent(event, context: context)
        case .linked(let tasks):
            return linked(tasks, context: context)
        case .fail(let error):
            return end(with: error)
        case .fileInspected, .inspectFailed, .dataStaged, .stageFailed, .created, .createFailed, .slotGranted, .partSliced,
             .sliceFailed, .uploadCompleted, .completeFailed, .partsListed, .listPartsFailed, .objectHeaded, .headFailed:
            // Only an upload inspects or stages a local file, and only a multipart upload has the rest.
            return []
        }
    }

    /// The bytes `range` holds, at most `Int64.max`; `nil` for a range that starts below 0.
    static func size(of range: ClosedRange<Int64>) -> Int64? {
        guard range.lowerBound >= 0 else {
            return nil
        }
        let (size, overflow) = (range.upperBound - range.lowerBound).addingReportingOverflow(1)
        return overflow ? .max : size
    }

    /// `error` as an `S3Error`; the mapper passes an `S3Error` through.
    static func map(_ error: Error) -> S3Error {
        S3ErrorMapper.map(error, action: action) as? S3Error
            ?? .unknown("The client could not \(action).", S3ErrorMapper.Text.retry, error)
    }
}

// MARK: - Commands and the path

private extension DownloadMachine {
    mutating func start() -> [TransferAction] {
        guard phase == .idle else {
            return []
        }
        if let range, range.lowerBound < 0 {
            return finish(.failure(Self.negativeRange(range)))
        }
        if case .file(let local) = destination, let invalid = DownloadDestination.validate(local) {
            return finish(.failure(invalid))
        }
        phase = .resolving(paused: false)
        return [.resolveKey(path)]
    }

    mutating func apply(_ command: TransferCommand) -> [TransferAction] {
        switch command {
        case .pause:
            return pause()
        case .resume:
            return resume()
        case .cancel:
            if case .moving = phase {
                // A move changes the app's file, which a cancel couldn't undo: the download ends as the move does.
                return []
            }
            // The coordinator cancels the transfer's tasks, and a file being read is deleted once read.
            return finish(.failure(Self.cancelled))
        }
    }

    mutating func pause() -> [TransferAction] {
        switch phase {
        case .resolving:
            phase = .resolving(paused: true)
            return []
        case .presigning, .starting, .backingOff:
            // The task that comes for the attempt isn't resumed, so the coordinator cancels it; resume data that a
            // task was being made from stays for the next attempt.
            phase = .paused
            return persist()
        case .running(let tag, _):
            // Saved once the task's resume data comes.
            phase = .pausing(tag, resumes: false)
            return [.pauseTask(tag)]
        case .pausing(let tag, _):
            phase = .pausing(tag, resumes: false)
            return []
        case .reattaching:
            // Applied once its tasks are linked.
            phase = .reattaching(paused: true)
            return []
        case .idle, .paused, .reading, .moving, .finished:
            // Reading or moving the file is the download's last step, which a pause doesn't stop (T7).
            return []
        }
    }

    mutating func resume() -> [TransferAction] {
        switch phase {
        case .resolving(paused: true):
            phase = .resolving(paused: false)
            return []
        case .pausing(let tag, _):
            // Saved once the task's resume data comes.
            phase = .pausing(tag, resumes: true)
            return []
        case .paused:
            budget = RetryBudget()
            return beginAttemptAndPersist()
        case .reattaching(paused: true):
            phase = .reattaching(paused: false)
            return []
        case .idle, .resolving, .presigning, .starting, .running, .backingOff, .reading, .moving, .finished, .reattaching:
            return []
        }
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
        return beginAttemptAndPersist()
    }

    mutating func resolveFailed(_ error: Error) -> [TransferAction] {
        guard case .resolving = phase else {
            return []
        }
        return fail(with: error)
    }

    mutating func due(_ context: TransferMachineContext) -> [TransferAction] {
        guard case .backingOff(let until) = phase, context.now >= until else {
            return []
        }
        return beginAttempt()
    }
}

// MARK: - Shared with the attempt handlers

extension DownloadMachine {
    /// Starts the next attempt: a task from the paused task's resume data, if it kept some, else a presign of the GET.
    mutating func beginAttempt() -> [TransferAction] {
        finishing = nil
        guard let key else {
            phase = .resolving(paused: false)
            return [.resolveKey(path)]
        }
        attempt += 1
        let tag = currentTag
        if let resumeData {
            phase = .starting(tag, fromResumeData: true)
            return [.startTask(tag, .resumeDownload(resumeData))]
        }
        phase = .presigning(tag)
        return [.presign(tag, PresignRequest(method: .get, key: key, target: target, accelerate: accelerate))]
    }

    /// Starts the next attempt, the first or one after a pause, and saves the record with the state it starts in.
    mutating func beginAttemptAndPersist() -> [TransferAction] {
        let attempt = beginAttempt()
        return persist() + attempt
    }

    mutating func fail(with error: Error) -> [TransferAction] {
        finish(.failure(Self.map(error)))
    }

    /// Ends the download, after saving its terminal record, so its handle gets the outcome only once that is saved (T3).
    mutating func finish(_ outcome: TransferOutcome) -> [TransferAction] {
        let state: S3TransferState = switch outcome {
        case .success: .completed
        case .failure(.cancelled): .cancelled
        case .failure: .failed
        }
        let error: S3Error? = switch outcome {
        case .success: nil
        case .failure(let error): error
        }
        phase = .finished(state)
        return persist(error: error) + [.finish(outcome)]
    }
}
