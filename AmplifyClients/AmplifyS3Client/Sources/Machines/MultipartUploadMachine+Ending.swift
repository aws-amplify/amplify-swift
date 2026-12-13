//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Ending

extension MultipartUploadMachine {
    /// Sends CompleteMultipartUpload, naming every part by its number, in number order.
    mutating func complete() -> [Action] {
        guard let key, let uploadId else {
            return []
        }
        watchdog?.disarm()
        phase = .completing(cancelRequested: false)
        let request = CompleteRequest(key: key, target: request.target, uploadId: uploadId, parts: parts.uploadedParts)
        return [.completeUpload(request)]
    }

    /// Ends the upload with the object: its ETag and version ID from CompleteMultipartUpload's output, the rest from
    /// the request.
    mutating func uploadCompleted(eTag: String?, versionID: String?) -> [Action] {
        guard case .completing = phase, let key else {
            return []
        }
        transferred = max(transferred, attributes.size)
        let item = S3Item(
            path: key,
            size: attributes.size,
            eTag: eTag,
            contentType: request.contentType,
            metadata: request.metadata,
            versionID: versionID
        )
        self.item = item
        return finish(.success(.upload(S3UploadResult(item: item))))
    }

    /// S3's `NoSuchUpload` leaves HeadObject to tell whether the upload completed, with its answer lost. A failure
    /// that may pass sends the Complete again after a backoff, unless a cancel came meanwhile; any other, or the last,
    /// ends the upload with it, or cancels it.
    mutating func completeFailed(_ error: Error, context: TransferMachineContext) -> [Action] {
        guard case .completing(let cancelRequested) = phase, let key else {
            return []
        }
        if (error as? S3Error)?.s3ErrorCode == "NoSuchUpload" {
            // S3 has no upload to abort; `ending` is the error if it has no object the upload made either.
            ending = UploadMachine.map(error)
            phase = .confirming(paused: false, cancelRequested: cancelRequested)
            return [.headObject(HeadRequest(key: key, target: request.target))]
        }
        if !cancelRequested, case .retry(let delay) = context.retryPolicy.completeDecision(after: error, budget: &completeBudget) {
            phase = .completingBackoff(until: context.now.adding(saturating: delay.nanoseconds))
            return []
        }
        return finish(.failure(cancelRequested ? Self.cancelled : UploadMachine.map(error)))
    }

    /// Ends the upload with `error`. It takes the stopped tasks whose time is up as ended, and stops the running parts'
    /// tasks; once each has reported its end, or run out of time, the upload is aborted (T6). The record is saved with
    /// the outcome at once, so that a relaunch meanwhile aborts the upload instead of resuming it.
    mutating func end(with error: S3Error, _ context: TransferMachineContext) -> [Action] {
        watchdog?.disarm()
        ending = error
        // So that the abort waits for no bound that has passed, even after a `.due`.
        let expired = expireStops(context)
        let stops = stopParts(context)
        guard parts.isStopping else {
            return expired + stops + finish(.failure(error))
        }
        phase = .aborting(awaitingCreate: false)
        let state: S3TransferState = if case .cancelled = error { .cancelled } else { .failed }
        return expired + persist(state: state, error: error) + stops
    }

    /// Ends the upload, after saving its terminal record, so its handle gets the outcome only once that is saved (T3).
    /// The staged files still held go, and an upload S3 made that ends without the object is aborted: its record keeps
    /// the upload's ID until the abort clears.
    mutating func finish(_ outcome: TransferOutcome) -> [Action] {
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
        let files = releaseFiles()
        phase = .finished(state)
        var actions = files + persist(error: error)
        if error != nil, let key, let uploadId {
            actions.append(.abortUpload(AbortRequest(key: key, target: request.target, uploadId: uploadId)))
        }
        return actions + [.finish(outcome)]
    }
}

// MARK: - Errors

extension MultipartUploadMachine {
    static let cancelled = UploadMachine.cancelled

    static let tooLarge = S3Error.validation(
        "The file is too large to upload: a multipart upload holds at most 10,000 parts of 5 GiB.",
        "Upload a file of at most 53,687,091,200,000 bytes."
    )

    static let missingETag = S3Error.unknown(
        "S3 took a part of the upload without returning its ETag.",
        "Start the upload again."
    )

    /// The error a part's task ends the upload with: as `UploadMachine.map` has it for `kind`, but a local file error,
    /// which a part's task gets only for its staged copy, since the copy checked the file, names the staging directory.
    static func partFailure(_ error: Error, of kind: TransferKind) -> S3Error {
        let mapped = UploadMachine.map(error, of: kind)
        guard case .localFile(_, _, let underlying) = mapped else {
            return mapped
        }
        return .localFile(
            kind == .uploadData
                ? "A part of the data to upload could not be read from the transfer's staging directory."
                : "A part of the file to upload could not be read from the transfer's staging directory.",
            "Start the upload again.",
            underlying
        )
    }
}
