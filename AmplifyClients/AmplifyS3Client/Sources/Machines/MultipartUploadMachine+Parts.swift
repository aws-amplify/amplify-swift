//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Part events

extension MultipartUploadMachine {
    /// An event of a part's attempt before its task: a slot, a copy, a URL. One for an attempt other than its part's
    /// current one is stale, and ignored (T5), but a stale copy's file is deleted.
    mutating func attemptEvent(_ event: Event, context: TransferMachineContext) -> [Action] {
        switch event {
        case .slotGranted:
            slotGranted()
        case .partSliced(let tag, let file):
            sliced(tag, file)
        case .sliceFailed(let tag, let error):
            sliceFailed(tag, error, context)
        case .presigned(let tag, let url):
            presigned(tag, url)
        case .presignFailed(let tag, let error):
            presignFailed(tag, error, context)
        default:
            // `transition` handles the rest.
            []
        }
    }

    /// An event of a part's task, ignored unless the task is its part's current one (T5).
    mutating func taskEvent(_ event: Event, context: TransferMachineContext) -> [Action] {
        switch event {
        case .taskCreated(let tag):
            taskCreated(tag)
        case .taskFailed(let tag, let error):
            taskFailed(tag, error, context)
        case .progress(let tag, let bytes, _):
            progressed(tag, bytes: bytes, context)
        case .completed(let tag, let result):
            completed(tag, result, context)
        default:
            // `transition` handles the rest.
            []
        }
    }
}

private extension MultipartUploadMachine {
    /// Starts the lowest-numbered pending part's next attempt with a copy of its bytes.
    mutating func slotGranted() -> [Action] {
        guard wantsPartSlot, let number = parts.firstPending, let part = parts[number],
              let tag = parts.beginAttempt(of: number, transfer: id) else {
            return []
        }
        parts.set(.slicing(tag), of: number)
        return [.slicePart(tag, PartSlice(source: local, offset: part.offset, length: part.size, attributes: attributes))]
    }

    mutating func sliced(_ tag: TaskTag, _ file: URL) -> [Action] {
        guard parts[tag.part]?.state == .slicing(tag) else {
            // The copy is the machine's, so a stale one, such as one a pause, a stop or a cancel dropped, is deleted.
            return [.removeFile(file)]
        }
        guard let request = partRequest(for: tag) else {
            parts.set(.pending, of: tag.part)
            return [.removeFile(file)]
        }
        parts.set(.presigning(tag, file: file), of: tag.part)
        return [.presignPart(tag, request)]
    }

    mutating func sliceFailed(_ tag: TaskTag, _ error: Error, _ context: TransferMachineContext) -> [Action] {
        guard parts[tag.part]?.state == .slicing(tag) else {
            return []
        }
        // Such as for a file that changed or went missing since the upload started.
        return end(with: UploadSource.copyFailure(error, of: kind), context)
    }

    mutating func presigned(_ tag: TaskTag, _ url: URL) -> [Action] {
        guard case .presigning(tag, let file)? = parts[tag.part]?.state else {
            return []
        }
        var upload = URLRequest(url: url)
        upload.httpMethod = "PUT"
        // As V2 sends its parts, with no content type: the Create had the object's.
        upload.networkServiceType = .responsiveData
        parts.set(.starting(tag, file: file), of: tag.part)
        return [.startTask(tag, .upload(upload, file: file))]
    }

    /// A failure that may pass, such as a credentials refresh that failed on the network, counts in the part's budget.
    mutating func presignFailed(_ tag: TaskTag, _ error: Error, _ context: TransferMachineContext) -> [Action] {
        guard case .presigning(tag, let file)? = parts[tag.part]?.state else {
            return []
        }
        guard case .retry(let delay)? = parts.decision(afterSDKCallError: error, ofPart: tag.part, policy: context.retryPolicy) else {
            return end(with: UploadMachine.map(error), context)
        }
        return backOff(tag.part, file, for: delay, context)
    }

    mutating func taskCreated(_ tag: TaskTag) -> [Action] {
        guard case .starting(tag, let file)? = parts[tag.part]?.state else {
            return []
        }
        parts.set(.running(tag, file: file, sent: 0), of: tag.part)
        // Watched from its first progress report: URLSession may hold the task back.
        return [.resumeTask(tag)]
    }

    /// A refusal counts in the part's budget, since the next attempt copies the part again for a new task.
    mutating func taskFailed(_ tag: TaskTag, _ error: Error, _ context: TransferMachineContext) -> [Action] {
        guard case .starting(tag, let file)? = parts[tag.part]?.state else {
            return []
        }
        // Such as for a session the system invalidated, or a part file the session can't find.
        guard case .retry(let delay)? = parts.decision(afterRefusal: error, ofPart: tag.part, policy: context.retryPolicy) else {
            return end(with: Self.partFailure(error, of: kind), context)
        }
        return backOff(tag.part, file, for: delay, context)
    }

    mutating func progressed(_ tag: TaskTag, bytes: Int64, _ context: TransferMachineContext) -> [Action] {
        guard case .running(tag, let file, let sent)? = parts[tag.part]?.state, let size = parts[tag.part]?.size else {
            return []
        }
        parts.set(.running(tag, file: file, sent: min(max(sent, bytes), size)), of: tag.part)
        countProgress()
        if bytes >= size, !parts.isSending {
            // No part is sending: URLSession's request timeout bounds the wait for S3's responses, and is retried.
            watchdog?.disarm()
        } else if bytes > 0 {
            // Bytes moved, even if not yet past those an earlier attempt sent.
            watchdog?.arm(now: context.now)
        }
        return []
    }

    mutating func completed(
        _ tag: TaskTag,
        _ result: Result<TaskResponse, any Error>,
        _ context: TransferMachineContext
    ) -> [Action] {
        switch parts[tag.part]?.state {
        case .running(tag, let file, _)?:
            attemptEnded(tag.part, file, result, context)
        case .stopping(tag, let file, _)?:
            stopEnded(tag.part, file, result, context)
        default:
            []
        }
    }

    mutating func attemptEnded(
        _ number: Int,
        _ file: URL,
        _ result: Result<TaskResponse, any Error>,
        _ context: TransferMachineContext
    ) -> [Action] {
        switch result {
        case .success(let response) where (200 ..< 300).contains(response.statusCode):
            guard let eTag = response.header("ETag"), !eTag.isEmpty else {
                parts.set(.pending, of: number)
                return [.removeFile(file)] + end(with: Self.missingETag, context)
            }
            return uploaded(number, eTag: eTag, file: file, context)
        case .success(let response):
            // A part's error body comes with its completion.
            let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
            return attemptFailed(number, file, failure, context)
        case .failure(let error):
            return attemptFailed(number, file, error, context)
        }
    }

    /// Retries the part as `RetryPolicy` says, from its own budget, or ends the upload with the last attempt's error. A
    /// task that couldn't read the part's copy counts as a refusal, since the next attempt copies the part again. While
    /// ListParts is in flight no attempt starts: a part to presign again waits, pending, for the check. In an upload
    /// found in the store, a part's `NoSuchUpload` goes to HeadObject, as ListParts' does.
    mutating func attemptFailed(_ number: Int, _ file: URL, _ error: Error, _ context: TransferMachineContext) -> [Action] {
        let decision = UploadSource.sendFailure(error) == nil
            ? parts.decision(after: error, ofPart: number, context: context)
            : parts.decision(afterRefusal: error, ofPart: number, policy: context.retryPolicy)
        switch decision {
        case .represign? where isReconciling:
            parts.set(.pending, of: number)
            disarmUnlessSending()
            return [.removeFile(file)]
        case .represign?:
            // At once, with the part's copy and its slot.
            guard let tag = parts.beginAttempt(of: number, transfer: id), let request = partRequest(for: tag) else {
                return []
            }
            parts.set(.presigning(tag, file: file), of: number)
            disarmUnlessSending()
            return [.presignPart(tag, request)]
        case .retry(let delay)?:
            return backOff(number, file, for: delay, context)
        case .fail(let last)? where reattached != nil && (last as? TransferResponseFailure)?.s3ErrorCode == "NoSuchUpload":
            // An upload found in the store whose check was skipped: as for ListParts', HeadObject decides (`+Confirm`).
            parts.set(.pending, of: number)
            return [.removeFile(file)] + confirmGone(last, paused: false, cancelRequested: false, context)
        case .fail(let last)?:
            parts.set(.pending, of: number)
            return [.removeFile(file)] + end(with: Self.partFailure(last, of: kind), context)
        case nil:
            return []
        }
    }

    /// S3 has part `number`: its record is saved and its file deleted, and once S3 has every part the upload completes;
    /// after a relaunch, only once ListParts is through, whose answer then leaves the part as its task left it.
    mutating func uploaded(_ number: Int, eTag: String, file: URL, _ context: TransferMachineContext) -> [Action] {
        parts.set(.uploaded(eTag: eTag), of: number)
        if case .reconciling = phase {
            reattached?.uploadedWhileListing.insert(number)
        }
        countProgress()
        if parts.isSending {
            watchdog?.arm(now: context.now)
        } else {
            watchdog?.disarm()
        }
        let actions = persistPart(number, eTag: eTag) + [.removeFile(file)]
        return parts.allUploaded && (phase == .uploading || phase == .paused) ? actions + complete() : actions
    }

    /// A stopped task's end. While uploading, paused or reconciling, paused or not, a task that finished first leaves S3
    /// its part, which counts, and once S3 has every part the upload completes (T7), after a relaunch once ListParts is
    /// through. While aborting, the abort waits for the last one (T6).
    mutating func stopEnded(
        _ number: Int,
        _ file: URL,
        _ result: Result<TaskResponse, any Error>,
        _ context: TransferMachineContext
    ) -> [Action] {
        if takesStoppedParts, case .success(let response) = result, (200 ..< 300).contains(response.statusCode),
           let eTag = response.header("ETag"), !eTag.isEmpty {
            return uploaded(number, eTag: eTag, file: file, context)
        }
        parts.set(.pending, of: number)
        guard phase == .aborting(awaitingCreate: false), !parts.isStopping else {
            return [.removeFile(file)]
        }
        return [.removeFile(file)] + finish(.failure(ending ?? Self.cancelled))
    }

    /// Whether ListParts is in flight, after a relaunch.
    var isReconciling: Bool {
        if case .reconciling = phase {
            return true
        }
        return false
    }

    /// Whether a stopped task's 2xx counts: unless the upload is ending, or waits for its Create or HeadObject.
    var takesStoppedParts: Bool {
        switch phase {
        case .uploading, .paused, .reconciling:
            true
        case .idle, .resolving, .creating, .completing, .completingBackoff, .aborting, .finished, .reattaching, .confirming:
            false
        }
    }
}

// MARK: - Shared with the upload's handlers

extension MultipartUploadMachine {
    /// While parts upload, the earliest end of a part's backoff, after which that part starts again once it has a part
    /// slot; never the watchdog's deadline or a stopped task's bound, which `deadline` also has.
    var retryDeadline: UInt64? {
        phase == .uploading ? parts.retryDeadline : nil
    }

    /// Stops every running part's task, and sets the parts that have none back to pending, deleting their files. A copy
    /// in flight stops before its next step and comes back stale, and its file is deleted.
    mutating func stopParts(_ context: TransferMachineContext) -> [Action] {
        var actions: [Action] = []
        for number in parts.unsettled.sorted() {
            switch parts[number]?.state {
            case .running(let tag, let file, _)?:
                parts.set(.stopping(tag, file: file, until: context.now.adding(saturating: Self.stopTimeout)), of: number)
                actions.append(.stopTask(tag))
            case .presigning(_, let file)?, .starting(_, let file)?:
                parts.set(.pending, of: number)
                actions.append(.removeFile(file))
            case .slicing?, .backingOff?:
                // A dropped copy stops before its next step.
                parts.set(.pending, of: number)
            case .stopping?, .pending?, .uploaded?, nil:
                break
            }
        }
        return actions
    }

    /// Takes every stopped task whose time is up as ended: its part is pending again, without its file (T6).
    mutating func expireStops(_ context: TransferMachineContext) -> [Action] {
        var actions: [Action] = []
        for number in parts.unsettled.sorted() {
            guard case .stopping(_, let file, let until)? = parts[number]?.state, until <= context.now else {
                continue
            }
            parts.set(.pending, of: number)
            actions.append(.removeFile(file))
        }
        return actions
    }

    /// Sets every part whose backoff is over back to pending, for its next attempt.
    mutating func wakeBackoffs(_ context: TransferMachineContext) {
        for number in parts.unsettled.sorted() {
            if case .backingOff(let until)? = parts[number]?.state, until <= context.now {
                parts.set(.pending, of: number)
            }
        }
    }

    /// Deletes the staged files the parts still hold, as the upload ends.
    func releaseFiles() -> [Action] {
        parts.unsettled.sorted().compactMap { number in
            parts[number]?.state.file.map { Action.removeFile($0) }
        }
    }

    /// Counts the bytes S3 has and those the running tasks have sent, never fewer than before (T9).
    mutating func countProgress() {
        transferred = max(transferred, parts.uploadedBytes + parts.sentBytes)
    }

    /// Stops watching for a stall unless a running part's task is partway through its body.
    mutating func disarmUnlessSending() {
        if !parts.isSending {
            watchdog?.disarm()
        }
    }

    /// Part `number` waits out `delay` for its next attempt: it gives up its slot meanwhile, and deletes `file`, its
    /// copy, which its next attempt makes again.
    mutating func backOff(_ number: Int, _ file: URL, for delay: TimeInterval, _ context: TransferMachineContext) -> [Action] {
        parts.set(.backingOff(until: context.now.adding(saturating: delay.nanoseconds)), of: number)
        disarmUnlessSending()
        return [.removeFile(file)]
    }

    /// The UploadPart `tag`'s attempt presigns.
    func partRequest(for tag: TaskTag) -> PartRequest? {
        guard let key, let uploadId else {
            return nil
        }
        return PartRequest(key: key, target: request.target, accelerate: request.accelerate, uploadId: uploadId, partNumber: tag.part)
    }
}
