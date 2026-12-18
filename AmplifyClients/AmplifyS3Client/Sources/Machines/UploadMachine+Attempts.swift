//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Attempts

extension UploadMachine {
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
        case .progress(let tag, let bytes, let total):
            progressed(tag, bytes: bytes, total: total, context: context)
        case .completed(let tag, let result):
            completed(tag, result, context: context)
        case .taskPaused(let tag, _, _):
            taskPaused(tag)
        default:
            // `transition` handles the rest.
            []
        }
    }

    /// Presigns the PUT of the next attempt, once the file's checks for it are through.
    mutating func presignAttempt() -> [TransferAction] {
        guard let key else {
            phase = .resolving(paused: false)
            return [.resolveKey(path)]
        }
        attempt += 1
        let tag = currentTag
        phase = .presigning(tag)
        let presign = PresignRequest(
            method: .put,
            key: key,
            target: request.target,
            accelerate: request.accelerate,
            metadata: request.metadata
        )
        return [.presign(tag, presign)]
    }

    /// The check of the local file before an attempt after the first: the attempt goes on if the file still has the
    /// attributes the upload inspected; the upload fails with `S3Error.localFile` if it changed, or failed its checks.
    mutating func verify(_ event: TransferEvent) -> [TransferAction] {
        switch event {
        case .fileInspected(let found) where found == attributes:
            presignAttempt()
        case .fileInspected:
            finish(.failure(UploadSource.failure(UploadSource.Failure.changed, of: kind)))
        case .inspectFailed(let error):
            finish(.failure(UploadSource.failure(error, of: kind)))
        default:
            // No path is resolved while it checks.
            []
        }
    }
}

private extension UploadMachine {
    mutating func presigned(_ tag: TaskTag, _ url: URL) -> [TransferAction] {
        guard phase == .presigning(tag) else {
            return []
        }
        var upload = URLRequest(url: url)
        upload.httpMethod = "PUT"
        // As V2 sends its uploads.
        upload.networkServiceType = .responsiveData
        upload.setValue(request.contentType, forHTTPHeaderField: "Content-Type")
        phase = .starting(tag)
        return [.startTask(tag, .upload(upload, file: local))]
    }

    mutating func presignFailed(_ tag: TaskTag, _ error: Error, context: TransferMachineContext) -> [TransferAction] {
        guard phase == .presigning(tag) else {
            return []
        }
        // A credentials provider's failure that may pass is retried, as an attempt's is; any other fails at once.
        return failed(error, context: context)
    }

    mutating func taskCreated(_ tag: TaskTag) -> [TransferAction] {
        guard phase == .starting(tag) else {
            return []
        }
        phase = .running(tag)
        // Watched from its first progress report: URLSession may hold the task back.
        return [.resumeTask(tag)]
    }

    mutating func taskFailed(_ tag: TaskTag, _ error: Error, context: TransferMachineContext) -> [TransferAction] {
        guard phase == .starting(tag) else {
            return []
        }
        // A closing session's refusal is retried as a failed attempt is; any other, as a missing file's, fails at once.
        return failed(error, context: context)
    }

    mutating func progressed(_ tag: TaskTag, bytes: Int64, total: Int64?, context: TransferMachineContext) -> [TransferAction] {
        guard phase == .running(tag) else {
            return []
        }
        // An attempt sends one body, though URLSession may count one it sends again, as after a redirect.
        transferred = max(transferred, min(bytes, total ?? bytes))
        if let total, bytes >= total {
            // The body is sent: URLSession's request timeout bounds the wait for S3's response, and a retry follows it.
            watchdog?.disarm()
        } else {
            // Bytes moved, even if not yet past those an earlier attempt sent.
            watchdog?.arm(now: context.now)
        }
        return []
    }

    mutating func completed(
        _ tag: TaskTag,
        _ result: Result<TaskResponse, any Error>,
        context: TransferMachineContext
    ) -> [TransferAction] {
        if phase == .running(tag) {
            watchdog?.disarm()
            return attemptEnded(result, context: context)
        }
        guard pausedTasks.contains(tag) else {
            return []
        }
        return pausedTaskFinished(result)
    }

    mutating func attemptEnded(_ result: Result<TaskResponse, any Error>, context: TransferMachineContext) -> [TransferAction] {
        switch result {
        case .success(let response) where (200 ..< 300).contains(response.statusCode):
            return take(response)
        case .success(let response):
            // An upload's error body comes with its completion.
            let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
            return failed(failure, context: context)
        case .failure(let error):
            return failed(error, context: context)
        }
    }

    /// A paused task's own completion, which the coordinator passes on only with a 2xx: the task finished before the
    /// pause could cancel it, so S3 has the object (T7). The upload takes it in any phase, and the coordinator cancels
    /// the task of an attempt a resume started since.
    mutating func pausedTaskFinished(_ result: Result<TaskResponse, any Error>) -> [TransferAction] {
        guard case .success(let response) = result, (200 ..< 300).contains(response.statusCode) else {
            return []
        }
        return take(response)
    }

    /// Ends the upload with the object: its `ETag` and version ID from S3's response, the rest from the request.
    mutating func take(_ response: TaskResponse) -> [TransferAction] {
        guard let key else {
            // A task runs only once the key is known.
            return beginAttempt()
        }
        let size = attributes?.size ?? transferred
        // Every byte is sent: the file's size, unless an attempt counted more (T9).
        transferred = max(transferred, size)
        let item = S3Item(
            path: key,
            size: size,
            eTag: response.header("ETag"),
            contentType: request.contentType,
            metadata: request.metadata,
            versionID: response.header("x-amz-version-id")
        )
        self.item = item
        return finish(.success(.upload(S3UploadResult(item: item))))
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

    /// The cancelled task's pause is through. An upload task keeps no resume data, so the next attempt sends the whole
    /// file again.
    mutating func taskPaused(_ tag: TaskTag) -> [TransferAction] {
        guard case .pausing(tag, let resumes) = phase else {
            return []
        }
        // The task stays in `pausedTasks`: it may have finished before the cancel.
        guard resumes else {
            phase = .paused
            return []
        }
        budget = RetryBudget()
        return beginAttemptAndPersist()
    }
}

// MARK: - Shared with the upload's other handlers

extension UploadMachine {
    /// Starts an attempt after the first, a resume's, a retry's or a re-presign's, which sends the whole file again: it
    /// checks the local file first (`verify(_:)`).
    mutating func beginAttempt() -> [TransferAction] {
        watchdog?.disarm()
        phase = .verifying
        return [.inspectFile(local)]
    }

    /// Starts an attempt after a pause, and saves the record with the state it starts in.
    mutating func beginAttemptAndPersist() -> [TransferAction] {
        let attempt = beginAttempt()
        return persist() + attempt
    }

    mutating func fail(with error: Error) -> [TransferAction] {
        finish(.failure(Self.map(error, of: kind)))
    }

    /// Ends the upload, after saving its terminal record, so its handle gets the outcome only once that is saved (T3).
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
        watchdog?.disarm()
        phase = .finished(state)
        return persist(error: error) + [.finish(outcome)]
    }
}

// MARK: - Errors

extension UploadMachine {
    static let cancelled = S3Error.cancelled("The upload was cancelled.", "Start the upload again.")
}
