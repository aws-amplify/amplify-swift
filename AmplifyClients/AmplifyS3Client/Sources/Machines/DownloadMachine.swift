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
/// - A new download presigns a GET of the key, with `Range: bytes=L-U` for a closed range or `Range: bytes=N-` for a
///   range from an offset, when it has one; an attempt from resume data reuses the paused task's URL. The URL signs
///   `response-content-encoding=identity`, so S3 answers `Content-Encoding: identity` and URLSession leaves the body
///   as stored, which a range of an object stored with a `Content-Encoding` such as gzip needs. On the coordinator's
///   blocking-I/O queue, the file the download staged is read into memory and deleted, or moved to the local file,
///   replacing a file there.
/// - A pause cancels the task for its resume data, and the first one pins its response's `ETag`: the version the
///   download is for; resume data with no version to pin, as when the task had no response yet, isn't kept. A task
///   being made from resume data is cancelled for its data once made, as a running one is, since a plain cancel spends
///   the data it was made from. A resume continues from that data; URLSession asks for the rest with `If-Range`, which
///   S3 doesn't document, and joins what comes back to the kept bytes without checking its `ETag`. So a resumed
///   response of another version is never taken, except a 200 without a range, which URLSession writes to a new file:
///   that whole new version is the one restart. Otherwise its result is deleted, a pause of it drops its resume data,
///   and a ranged one that brings the whole object is cancelled at its first progress. A resumed result is taken only
///   if its file holds exactly the bytes asked for, as `Content-Range` gives them.
/// - Without usable resume data the next attempt downloads the range again from its first byte, since a download task
///   keeps its bytes only in its resume data, with `If-Match` on the pinned version. A 412 there means the object
///   changed: the download starts again from its first byte once, and the next time it fails.
/// - A failed attempt is retried as `RetryPolicy` says, a failed presign too, such as one whose credentials provider
///   failed for a reason that may pass, and a task the session refused as the system closed it, and a resume starts the
///   count again. A retry after a failure that left resume data, such as a lost connection, continues from it, pinned
///   and checked as a pause's is. An attempt from resume data whose failure the policy calls permanent, as when
///   URLSession had lost its file, that gets a 416 for an offset past the end of what S3 has now, or whose result
///   doesn't hold the range, falls back to a new download at once, uncounted. A new download's result that doesn't hold
///   its range, as from an endpoint that ignores `Range`, fails it with `.service`.
/// - Resume data the download lets go of, when it is cancelled or released while paused, gets another version's, or
///   can't use it, is discarded: the coordinator cancels a task made from it that nothing resumes, and lets it go, so
///   URLSession deletes the bytes the data kept.
/// - A pause that comes after the task finished is a no-op (T7): the download takes its result, even once a resume has
///   started the next attempt, which is then cancelled. So is a pause while the staged file is read or moved, the last
///   step; a cancel then wins over a read, but not over a move, which changes the app's file. A move that can't yet
///   give the file its directory's protection class changes nothing, and is tried again every 10 s; a cancel wins
///   while it waits.
/// - Only a download to a local file is persisted (D15): its record is written once its key is known, then when it
///   pauses, at once and again with the resume data and the pinned `ETag`, when it resumes, when it starts again for a
///   changed object, without the pin, and when it ends, before its handle gets the result (T3). A result in memory has
///   no one to go to after a relaunch.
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
        /// Waiting for the resume data of the running task, or of the task being made from resume data, which is
        /// cancelled for it once made; `resumes` once resumed meanwhile.
        case pausing(TaskTag, resumes: Bool)
        case paused
        /// Waiting for the staged file's bytes.
        case reading(TaskTag)
        /// Waiting for the staged file to be moved to the local file, or, while `moveRetryAt` is set, to move it again.
        case moving(TaskTag)
        case finished(S3TransferState)
    }

    /// The fixed phrase the error mapper's texts and logs use, after "could not".
    static let action = "download the object"

    /// How long a move that must wait for the device to be unlocked waits before it is tried again: 10 seconds.
    static let protectionRetryDelay: UInt64 = 10_000_000_000

    let id: TransferID
    let path: S3Path
    let target: BucketTarget
    let accelerate: Bool
    let range: S3ByteRange?
    let destination: Destination
    // Its state, which only its own handlers change, here and in `DownloadMachine+Attempts.swift`.
    var phase = Phase.idle
    /// The resolved key, once known.
    var key: String?
    var attempt = 0
    var budget = RetryBudget()
    /// The resume data of the paused task, or of a failed one URLSession kept it for, until a task made from it runs.
    var resumeData: Data?
    /// The `ETag` of the version the download is for, from the first paused task's response, until the download starts
    /// over for a changed object. A later attempt must get that version: it is sent as `If-Match`.
    var eTag: String?
    /// The tag of the last task paused without resume data, which may have finished first: its 2xx completion is still
    /// taken after a resume, and the newer attempt is cancelled.
    var finishing: TaskTag?
    /// Whether the download started again from its first byte because the object changed.
    var hasRestarted = false
    /// The object, from the response whose file is being read or moved.
    var item: S3Item?
    /// The staged file being moved to the local file.
    var movingFile: URL?
    /// When a move that must wait for the device to be unlocked is tried again; `nil` while none waits.
    var moveRetryAt: UInt64?
    var transferred: Int64 = 0
    var total: Int64?

    init(
        id: TransferID = .new(),
        path: S3Path,
        target: BucketTarget,
        accelerate: Bool,
        range: S3ByteRange?,
        destination: Destination = .memory
    ) {
        self.id = id
        self.path = path
        self.target = target
        self.accelerate = accelerate
        self.range = range
        self.destination = destination
        // A closed range has its size from the start; a range from an offset, like no range, waits for S3's.
        self.total = range?.size
    }

    /// Whether its records are written: only a download to a local file's are (D15).
    var isPersisted: Bool {
        destination != .memory
    }

    /// The bytes received, never fewer than before (T9), of a closed range's size, or of the fewer bytes a new
    /// download's response gives for one past the object's end, else of the size URLSession reports from
    /// `Content-Length`; never of fewer than the bytes counted, which a version the download started over from may have
    /// taken past the result's size.
    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: transferred, totalBytes: total, state: state)
    }

    var deadline: UInt64? {
        switch phase {
        case .backingOff(let until):
            until
        case .moving:
            moveRetryAt
        default:
            nil
        }
    }

    /// The staged file while its move waits to be tried again, which nothing else then holds.
    var ownedFile: URL? {
        moveRetryAt == nil ? nil : movingFile
    }

    var currentTag: TaskTag {
        TaskTag(transfer: id, part: 0, attempt: attempt)
    }

    private var state: S3TransferState {
        switch phase {
        case .resolving(paused: true), .pausing(_, resumes: false), .paused:
            .paused
        case .running, .reading, .moving:
            .inProgress
        case .idle, .resolving, .presigning, .starting, .backingOff, .pausing:
            // No task is resumed: it waits for its turn, the identity ID, credentials, a task or its next attempt.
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
        }
    }

    /// The most bytes a task made from resume data may report for the range: a closed range's size, or for one from an
    /// offset the total its earlier response gave, if any; more means S3 sent the whole object. `nil` without a range.
    var resumedRangeLimit: Int64? {
        guard let range else {
            return nil
        }
        if case .from = range {
            return total
        }
        return range.size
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
            if case .moving = phase, moveRetryAt == nil {
                // A move changes the app's file, which a cancel couldn't undo: the download ends as the move does.
                return []
            }
            // The coordinator cancels its tasks; a file being read is deleted once read, a waiting move's at delivery.
            return finish(.failure(Self.cancelled))
        }
    }

    mutating func pause() -> [TransferAction] {
        switch phase {
        case .resolving:
            phase = .resolving(paused: true)
            return []
        case .starting(let tag, fromResumeData: true):
            // Once made, its task is cancelled for its resume data, as a running one is: a plain cancel would delete
            // the bytes the data names. Saved paused now, as a running one is.
            phase = .pausing(tag, resumes: false)
            return persist()
        case .presigning, .starting, .backingOff:
            // A new download's task isn't resumed, so the coordinator cancels it plainly; resume data that a failed
            // attempt left stays for the next attempt.
            phase = .paused
            return persist()
        case .running(let tag, _):
            // Saved paused now, so a relaunch before the resume data comes doesn't run it, and again with that data.
            phase = .pausing(tag, resumes: false)
            return persist() + [.pauseTask(tag)]
        case .pausing(let tag, let resumes):
            // A resume meanwhile saved it waiting.
            phase = .pausing(tag, resumes: false)
            return resumes ? persist() : []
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
        case .pausing(let tag, let resumes):
            // Saved waiting now, and again once the resume data starts the next attempt.
            phase = .pausing(tag, resumes: true)
            return resumes ? [] : persist()
        case .paused:
            budget = RetryBudget()
            return beginAttemptAndPersist()
        case .idle, .resolving, .presigning, .starting, .running, .backingOff, .reading, .moving, .finished:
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
        switch phase {
        case .backingOff(let until) where context.now >= until:
            return beginAttempt()
        case .moving(let tag):
            guard let retryAt = moveRetryAt, context.now >= retryAt, let file = movingFile,
                  case .file(let local) = destination else {
                return []
            }
            moveRetryAt = nil
            return [.moveFile(tag, file, destination: local)]
        default:
            return []
        }
    }
}

// MARK: - Shared with the attempt handlers

extension DownloadMachine {
    /// Starts the next attempt: a task from the paused task's resume data, if it kept some, else a presign of the GET.
    mutating func beginAttempt() -> [TransferAction] {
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
        // S3 then answers `Content-Encoding: identity`, so URLSession never decodes the body, which a range can't be.
        let request = PresignRequest(method: .get, key: key, target: target, accelerate: accelerate, responseContentEncoding: "identity")
        return [.presign(tag, request)]
    }

    /// Starts the next attempt, the first, one after a pause, or one after the object changed, and saves the record with
    /// the state it starts in.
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
        var discards: [TransferAction] = []
        switch phase {
        case .starting(_, fromResumeData: true), .pausing:
            // A task is being made from the data, or paused for it: its cancel, or the pause's result, releases it.
            break
        default:
            discards = discardResumeData()
        }
        phase = .finished(state)
        return discards + persist(error: error) + [.finish(outcome)]
    }

    /// A task made from `data` that nothing resumes: the coordinator cancels it and lets it go, so URLSession deletes
    /// the bytes the data kept.
    func discarding(_ data: Data) -> TransferAction {
        .startTask(TaskTag(transfer: id, part: 0, attempt: 0), .resumeDownload(data))
    }

    /// Discards the resume data the download kept, if any, and forgets it.
    mutating func discardResumeData() -> [TransferAction] {
        defer { resumeData = nil }
        return resumeData.map { [discarding($0)] } ?? []
    }
}

extension S3ByteRange {
    /// The first byte asked for.
    var lowerBound: Int64 {
        switch self {
        case .closed(let range): range.lowerBound
        case .from(let offset): offset
        }
    }

    /// The bytes a closed range holds, at most `Int64.max`; `nil` for a range from an offset, whose size only S3's
    /// response gives, and for one that starts below 0.
    var size: Int64? {
        guard case .closed(let range) = self, range.lowerBound >= 0 else {
            return nil
        }
        let (size, overflow) = (range.upperBound - range.lowerBound).addingReportingOverflow(1)
        return overflow ? .max : size
    }

    /// The `Range` header's value: `bytes=L-U`, or `bytes=N-`.
    var headerValue: String {
        switch self {
        case .closed(let range): "bytes=\(range.lowerBound)-\(range.upperBound)"
        case .from(let offset): "bytes=\(offset)-"
        }
    }
}
