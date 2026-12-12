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
            presignFailed(tag, error)
        case .taskCreated(let tag):
            taskCreated(tag)
        case .taskFailed(let tag, let error):
            taskFailed(tag, error)
        case .progress(let tag, let bytes, let reported):
            progressed(tag, bytes: bytes, total: reported)
        case .completed(let tag, let result):
            completed(tag, result, context: context)
        case .taskPaused(let tag, let resumeData, let eTag):
            taskPaused(tag, resumeData, eTag: eTag)
        case .fileRead, .readFailed, .fileMoved, .moveFailed:
            fileEvent(event)
        default:
            // `transition` handles the rest.
            []
        }
    }

    /// The result of reading or moving the staged file.
    private mutating func fileEvent(_ event: TransferEvent) -> [TransferAction] {
        switch event {
        case .fileRead(let tag, let data):
            fileRead(tag, data)
        case .readFailed(let tag, let error):
            readFailed(tag, error)
        case .fileMoved(let tag, let size):
            fileMoved(tag, size: size)
        case .moveFailed(let tag, let error):
            moveFailed(tag, error)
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
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        if let eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-Match")
        }
        phase = .starting(tag, fromResumeData: false)
        return [.startTask(tag, .download(request))]
    }

    mutating func presignFailed(_ tag: TaskTag, _ error: Error) -> [TransferAction] {
        guard phase == .presigning(tag) else {
            return []
        }
        return fail(with: error)
    }

    mutating func taskCreated(_ tag: TaskTag) -> [TransferAction] {
        guard case .starting(tag, let fromResumeData) = phase else {
            return []
        }
        if fromResumeData {
            resumeData = nil
        }
        phase = .running(tag, fromResumeData: fromResumeData)
        return [.resumeTask(tag)]
    }

    mutating func taskFailed(_ tag: TaskTag, _ error: Error) -> [TransferAction] {
        guard case .starting(tag, let fromResumeData) = phase else {
            return []
        }
        guard fromResumeData else {
            return fail(with: error)
        }
        // URLSession can't use the resume data: download the range again.
        resumeData = nil
        return beginAttempt()
    }

    mutating func progressed(_ tag: TaskTag, bytes: Int64, total reported: Int64?) -> [TransferAction] {
        guard case .running(tag, let fromResumeData) = phase else {
            return []
        }
        if fromResumeData, let range, let reported, let size = Self.size(of: range), reported > size {
            // S3 answered the resumed range with the whole object, as for a changed one: ask for the range again.
            return [.cancelTask(tag)] + beginAttempt()
        }
        transferred = max(transferred, bytes)
        if range == nil, let reported {
            total = max(reported, transferred)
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
        case .paused where finishing == tag:
            pausedTaskFinished(tag, result)
        default:
            []
        }
    }

    mutating func attemptEnded(
        _ tag: TaskTag,
        _ result: Result<TaskResponse, any Error>,
        fromResumeData: Bool,
        context: TransferMachineContext
    ) -> [TransferAction] {
        switch result {
        case .success(let response) where (200 ..< 300).contains(response.statusCode):
            if fromResumeData, let eTag, response.header("ETag") != eTag {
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
        case .failure where fromResumeData:
            // Its resume data didn't get a response, such as when URLSession had lost its file: download it again.
            return beginAttempt()
        case .failure(let error):
            return failed(error, context: context)
        }
    }

    /// A paused task's own completion, which the coordinator passes on only with a 2xx: the task finished before the
    /// pause could cancel it, so the pause is a no-op (T7) and the result is taken, if it is of the pinned version.
    mutating func pausedTaskFinished(_ tag: TaskTag, _ result: Result<TaskResponse, any Error>) -> [TransferAction] {
        guard case .success(let response) = result, (200 ..< 300).contains(response.statusCode),
              eTag == nil || response.header("ETag") == eTag else {
            return []
        }
        return take(response, of: tag)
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
            return [.moveFile(tag, file, destination: local)]
        }
    }

    /// S3 refused `If-Match` on the pinned version: the object changed. The first time the download starts again from
    /// its first byte, without `If-Match`, uncounted; the next time it fails with S3's 412.
    mutating func objectChanged(_ failure: TransferResponseFailure) -> [TransferAction] {
        guard !hasRestarted else {
            return fail(with: failure)
        }
        hasRestarted = true
        eTag = nil
        return beginAttempt()
    }

    mutating func failed(_ error: Error, context: TransferMachineContext) -> [TransferAction] {
        switch context.retryPolicy.decision(after: error, budget: &budget) {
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
        resumeData = data
        if eTag == nil {
            eTag = paused
        } else if let paused, paused != eTag {
            // A resumed response of another version, whose bytes URLSession joined to the kept ones.
            resumeData = nil
        }
        guard resumes else {
            phase = .paused
            finishing = data == nil ? tag : nil
            // Saved with the resume data and the pinned `ETag`, so a relaunch can resume from them.
            return persist()
        }
        budget = RetryBudget()
        return beginAttemptAndPersist()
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

    mutating func moveFailed(_ tag: TaskTag, _ error: Error) -> [TransferAction] {
        guard phase == .moving(tag) else {
            return []
        }
        return finish(.failure(DownloadDestination.failure(error)))
    }
}

// MARK: - Errors

extension DownloadMachine {
    static let cancelled = S3Error.cancelled("The download was cancelled.", "Start the download again.")

    static func negativeRange(_ range: ClosedRange<Int64>) -> S3Error {
        .validation(
            "bytesRange starts at byte \(range.lowerBound); it must start at byte 0 or later.",
            "Pass the offsets of the first and last bytes to download, counting from 0, such as 0...1_023 for the first "
                + "KiB."
        )
    }

    static func unreadable(_ error: Error) -> S3Error {
        .localFile("The downloaded object could not be read into memory.", "Start the download again.", error)
    }
}
