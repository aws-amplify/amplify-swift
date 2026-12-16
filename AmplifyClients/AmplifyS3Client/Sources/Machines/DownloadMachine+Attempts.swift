//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Attempts

extension DownloadMachine {
    /// An event of one attempt; an attempt other than the current one's is stale, and ignored (T5).
    mutating func attemptEvent(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        switch event {
        case .presigned(let tag, let url):
            presigned(tag, url)
        case .presignFailed(let tag, let error):
            presignFailed(tag, error, context: context)
        case .taskCreated(let tag):
            taskCreated(tag)
        case .taskFailed(let tag, let error):
            taskFailed(tag, error, context: context)
        case .progress(let tag, let bytes, let reported):
            progressed(tag, bytes: bytes, total: reported)
        case .completed(let tag, let result):
            completed(tag, result, context: context)
        case .taskPaused(let tag, let resumeData, let eTag):
            taskPaused(tag, resumeData, eTag: eTag)
        case .fileRead, .readFailed, .fileMoved, .moveFailed:
            fileEvent(event, context: context)
        default:
            // `transition` handles the rest.
            []
        }
    }

    /// The result of reading or moving the staged file.
    private mutating func fileEvent(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        switch event {
        case .fileRead(let tag, let data):
            fileRead(tag, data)
        case .readFailed(let tag, let error):
            readFailed(tag, error)
        case .fileMoved(let tag, let size):
            fileMoved(tag, size: size)
        case .moveFailed(let tag, let error):
            moveFailed(tag, error, context: context)
        default:
            []
        }
    }
}

private extension DownloadMachine {
    mutating func presigned(_ tag: TaskTag, _ url: URL) -> [TransferAction] {
        guard phase == .presigning(tag) else {
            return []
        }
        var request = URLRequest(url: url)
        if let range {
            request.setValue(range.headerValue, forHTTPHeaderField: "Range")
        }
        if let eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-Match")
        }
        phase = .starting(tag, fromResumeData: false)
        return [.startTask(tag, .download(request))]
    }

    /// A presign that may pass, as when the credentials provider failed transiently, is retried as a failed attempt.
    mutating func presignFailed(_ tag: TaskTag, _ error: Error, context: TransferMachineContext) -> [TransferAction] {
        guard phase == .presigning(tag) else {
            return []
        }
        return failed(error, context: context)
    }

    mutating func taskCreated(_ tag: TaskTag) -> [TransferAction] {
        switch phase {
        case .starting(tag, let fromResumeData):
            if fromResumeData {
                resumeData = nil
            }
            phase = .running(tag, fromResumeData: fromResumeData)
            return [.resumeTask(tag)]
        case .pausing(tag, resumes: false):
            // Made from resume data and paused meanwhile: cancelled for its resume data, as a running task is.
            return [.pauseTask(tag)]
        case .pausing(tag, resumes: true):
            // Paused and resumed while it was made: the resume runs it, and the count starts again.
            budget = RetryBudget()
            resumeData = nil
            phase = .running(tag, fromResumeData: true)
            return [.resumeTask(tag)]
        default:
            return []
        }
    }

    mutating func taskFailed(_ tag: TaskTag, _ error: Error, context: TransferMachineContext) -> [TransferAction] {
        switch phase {
        case .starting(tag, fromResumeData: false):
            // A refusal that may pass, as by a session the system closed, is retried; any other fails at once.
            return failed(error, context: context)
        case .starting(tag, fromResumeData: true):
            // URLSession can't use the resume data: download the range again.
            return discardResumeData() + beginAttempt()
        case .pausing(tag, let resumes):
            // The session refused the resume data, unreadable or closing, while the task was paused: without it, the
            // resume downloads the range again. The record, still waiting, follows the pause or the resume.
            let discards = discardResumeData()
            guard resumes else {
                phase = .paused
                return discards + persist()
            }
            budget = RetryBudget()
            return discards + beginAttemptAndPersist()
        default:
            return []
        }
    }

    mutating func progressed(_ tag: TaskTag, bytes: Int64, total reported: Int64?) -> [TransferAction] {
        guard case .running(tag, let fromResumeData) = phase else {
            return []
        }
        if fromResumeData, let reported, let limit = resumedRangeLimit, reported > limit {
            // S3 answered the resumed range with the whole object, as for a changed one: ask for the range again.
            return [.cancelTask(tag)] + beginAttempt()
        }
        transferred = max(transferred, bytes)
        if range?.size == nil, let reported {
            // No range, or one from an offset: out of the size S3 sends.
            total = max(reported, transferred)
        } else if !fromResumeData, let size = range?.size, let reported {
            // A closed range that runs past the object's end gets fewer bytes, as a new download's response says.
            total = max(min(reported, size), transferred)
        }
        return []
    }

    mutating func completed(
        _ tag: TaskTag,
        _ result: Result<TaskResponse, any Error>,
        context: TransferMachineContext
    ) -> [TransferAction] {
        switch phase {
        case .running(tag, let fromResumeData):
            attemptEnded(tag, result, fromResumeData: fromResumeData, context: context)
        case .pausing(tag, _):
            pausedTaskFinished(tag, result)
        case .paused, .presigning, .starting, .running, .backingOff:
            finishing == tag ? finishedTaskCompleted(tag, result) : []
        default:
            []
        }
    }

    /// The completion of a task an earlier pause found finished, which can come after a resume started the next
    /// attempt: it is taken as `pausedTaskFinished` takes it (T7), and the newer attempt's running task is cancelled.
    mutating func finishedTaskCompleted(_ tag: TaskTag, _ result: Result<TaskResponse, any Error>) -> [TransferAction] {
        let newer: TaskTag? = if case .running(let running, _) = phase { running } else { nil }
        let actions = pausedTaskFinished(tag, result)
        guard let newer, phase == .reading(tag) || phase == .moving(tag) else {
            return actions
        }
        return [.cancelTask(newer)] + actions
    }

    mutating func attemptEnded(
        _ tag: TaskTag,
        _ result: Result<TaskResponse, any Error>,
        fromResumeData: Bool,
        context: TransferMachineContext
    ) -> [TransferAction] {
        switch result {
        case .success(let response) where (200 ..< 300).contains(response.statusCode):
            if fromResumeData, !response.holdsBytes(of: range) {
                // URLSession joined bytes that aren't the range's: download it again, uncounted, as for another version.
                return beginAttempt()
            }
            if range != nil, !response.holdsBytes(of: range) {
                // An endpoint that ignores `Range` answers with the whole object, and would again.
                return fail(with: Self.notTheRange(response))
            }
            if fromResumeData, let eTag, response.header("ETag") != eTag, !restarts(with: response) {
                // URLSession may have joined another version's bytes to the paused ones. The file isn't taken, so the
                // coordinator deletes it; a new download with `If-Match` lets S3 say whether the object changed.
                return beginAttempt()
            }
            return take(response, of: tag)
        case .success(let response):
            let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
            if failure.statusCode == 412, eTag != nil {
                return objectChanged(failure)
            }
            if fromResumeData, failure.statusCode == 416 {
                // The resumed offset is past the end of what S3 has now, as for a smaller version: download it again.
                return beginAttempt()
            }
            return failed(failure, context: context)
        case .failure(let failure):
            let resumable = failure as? ResumableDownloadFailure
            let error = resumable?.error ?? failure
            if fromResumeData, RetryPolicy.classify(error) == .permanent {
                // The resume data was unusable, as when URLSession had lost its file (-1002 locally, -3003 in the
                // background): download it again at once, uncounted.
                return (resumable.map { [discarding($0.resumeData)] } ?? []) + beginAttempt()
            }
            var discards: [TransferAction] = []
            if let resumable {
                discards = keepResumeData(of: resumable)
            }
            return discards + failed(error, context: context)
        }
    }

    /// Keeps the resume data URLSession left in a failed task's error for the retry, pinned as a pause's is: a
    /// failure's data of another version than the pinned one is discarded, since URLSession may have joined two
    /// versions' bytes, and so is one with no version to pin.
    mutating func keepResumeData(of failure: ResumableDownloadFailure) -> [TransferAction] {
        guard let version = eTag ?? failure.eTag, failure.eTag ?? version == version else {
            // Of another version, or of none that a resumed response could be checked against.
            return [discarding(failure.resumeData)]
        }
        resumeData = failure.resumeData
        eTag = version
        return []
    }

    /// A paused task's own completion, which the coordinator passes on only with a 2xx: the task finished before the
    /// pause could cancel it, so the pause is a no-op (T7) and the result is taken, if it is of the pinned version and
    /// holds the range.
    mutating func pausedTaskFinished(_ tag: TaskTag, _ result: Result<TaskResponse, any Error>) -> [TransferAction] {
        guard case .success(let response) = result, (200 ..< 300).contains(response.statusCode),
              response.holdsBytes(of: range), eTag == nil || response.header("ETag") == eTag || restarts(with: response) else {
            return []
        }
        return take(response, of: tag)
    }

    /// Whether `response`, of another version than the pinned one, is taken as the download's one restart for a changed
    /// object, which it then pins: a 200 without a range, which URLSession writes to a fresh file, so the file holds
    /// only that whole new version.
    mutating func restarts(with response: TaskResponse) -> Bool {
        guard response.statusCode == 200, range == nil, !hasRestarted else {
            return false
        }
        hasRestarted = true
        eTag = response.header("ETag")
        return true
    }

    /// Takes the file `response` staged: reads it into memory, or moves it to the local file.
    mutating func take(_ response: TaskResponse, of tag: TaskTag) -> [TransferAction] {
        guard let file = response.file, let key else {
            return finish(.failure(StagingDirectory.missingDownload))
        }
        item = S3Item(key: key, downloadResponse: response)
        switch destination {
        case .memory:
            phase = .reading(tag)
            return [.readFile(tag, file)]
        case .file(let local):
            phase = .moving(tag)
            movingFile = file
            return [.moveFile(tag, file, destination: local)]
        }
    }

    /// S3 refused `If-Match` on the pinned version: the object changed. The first time the download starts again from
    /// its first byte, without `If-Match`, uncounted, and saves its record without the pin, so a relaunch doesn't check
    /// the new version's download against the old one; the next time it fails with S3's 412.
    mutating func objectChanged(_ failure: TransferResponseFailure) -> [TransferAction] {
        guard !hasRestarted else {
            return fail(with: failure)
        }
        hasRestarted = true
        eTag = nil
        return beginAttemptAndPersist()
    }

    mutating func failed(_ error: Error, context: TransferMachineContext) -> [TransferAction] {
        switch context.retryDecision(after: error, budget: &budget) {
        case .represign:
            return beginAttempt()
        case .retry(let delay):
            phase = .backingOff(until: context.now.adding(saturating: delay.nanoseconds))
            return []
        case .fail(let last):
            return fail(with: last)
        }
    }

    mutating func taskPaused(_ tag: TaskTag, _ data: Data?, eTag paused: String?) -> [TransferAction] {
        guard case .pausing(tag, let resumes) = phase else {
            return []
        }
        // Only a task cancelled before it ran leaves data here, since a task made from resume data clears it once it
        // runs: a cancel that gives none keeps the data the task was made from.
        resumeData = data ?? resumeData
        var discards: [TransferAction] = []
        if eTag == nil {
            eTag = paused
        } else if let paused, paused != eTag {
            // A resumed response of another version, whose bytes URLSession joined to the kept ones.
            discards = discardResumeData()
        }
        if eTag == nil {
            // No version to check a resumed response against, as when the task had no response yet: start again.
            discards = discardResumeData()
        }
        // Without resume data the task may have finished: its completion is still taken, even after a resume.
        finishing = data == nil ? tag : nil
        guard resumes else {
            phase = .paused
            // Saved with the resume data and the pinned `ETag`, so a relaunch can resume from them.
            return discards + persist()
        }
        budget = RetryBudget()
        return discards + beginAttemptAndPersist()
    }

    mutating func fileRead(_ tag: TaskTag, _ data: Data) -> [TransferAction] {
        guard phase == .reading(tag), let item else {
            return []
        }
        transferred = max(transferred, Int64(data.count))
        // The data's size, unless a version the download started over from counted more (T9).
        total = transferred
        return finish(.success(.downloadData(S3DownloadDataResult(item: item, data: data))))
    }

    mutating func readFailed(_ tag: TaskTag, _ error: Error) -> [TransferAction] {
        guard phase == .reading(tag) else {
            return []
        }
        return finish(.failure(Self.unreadable(error)))
    }

    mutating func fileMoved(_ tag: TaskTag, size: Int64) -> [TransferAction] {
        guard phase == .moving(tag), let item, case .file(let local) = destination else {
            return []
        }
        transferred = max(transferred, size)
        // The file's size, unless a version the download started over from counted more (T9).
        total = transferred
        return finish(.success(.download(S3DownloadResult(item: item, localURL: local))))
    }

    /// A move that must wait for the file's protection class changed nothing, and is tried again in 10 s, the download
    /// staying in progress; any other failure ends the download.
    mutating func moveFailed(_ tag: TaskTag, _ error: Error, context: TransferMachineContext) -> [TransferAction] {
        guard phase == .moving(tag) else {
            return []
        }
        if error as? DownloadDestination.Failure == .protectionUnavailable {
            moveRetryAt = context.now.adding(saturating: Self.protectionRetryDelay)
            return []
        }
        return finish(.failure(DownloadDestination.failure(error)))
    }
}

// MARK: - Errors

extension DownloadMachine {
    static let cancelled = S3Error.cancelled("The download was cancelled.", "Start the download again.")

    static func negativeRange(_ range: S3ByteRange) -> S3Error {
        .validation(
            "bytesRange starts at byte \(range.lowerBound); it must start at byte 0 or later.",
            "Pass offsets that count from 0, such as .closed(0...1_023) for the first KiB, or .from(1_024) for the rest of "
                + "the object after it."
        )
    }

    /// A new download's response that isn't the range asked for, as from an endpoint that ignores `Range` and sends the
    /// whole object with a 200.
    static func notTheRange(_ response: TaskResponse) -> S3Error {
        .service(
            "The response is not the byte range asked for. S3 returned HTTP \(response.statusCode).",
            "Check the endpoint and any HTTP interceptors set in configureClient: S3 answers a range with its bytes.",
            TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: nil)
        )
    }

    /// A staged download that couldn't be read, as when the object is too large for memory: starting again could fail
    /// the same way, so the suggestion names `downloadFile`.
    static func unreadable(_ error: Error) -> S3Error {
        .localFile(
            "The downloaded object could not be read into memory.",
            "Start the download again; for a large object, use downloadFile instead.",
            error
        )
    }
}
