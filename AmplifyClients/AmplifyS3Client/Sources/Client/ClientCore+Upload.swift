//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension ClientCore {
    /// Starts an upload of the file at `local` on its bucket's coordinator, and returns its operation at once: the
    /// transfer behind `uploadFile`, with one PUT or as a multipart upload. A closed client, then a bucket that is not
    /// valid, then a stall timeout that is not, fails the operation before it returns, with no coordinator; the upload
    /// checks everything else itself. It is persisted (D15).
    func upload(_ path: S3Path, from local: URL, options: S3UploadFileOptions) -> S3Operation<S3UploadResult> {
        upload(path, .file(local), options: options)
    }

    /// Starts an upload of `data` as `upload(_:from:options:)` starts one of a file, and returns its operation at once:
    /// the transfer behind `uploadData`. Its coordinator resolves the key, then writes the bytes to a file of the
    /// transfer's own in the bucket's staging directory; the upload then sends that file to that key, names it in its
    /// records, and deletes it once its result is delivered (D15). After the bucket and the stall timeout, a key that
    /// needs no identity ID to check and is not valid fails the operation before it returns, with no coordinator, so
    /// nothing is written.
    func upload(_ path: S3Path, data: Data, options: S3UploadDataOptions) -> S3Operation<S3UploadResult> {
        upload(path, .data(data), options: S3UploadFileOptions(options))
    }

    /// What an upload sends: the app's file, or bytes the coordinator stages first.
    private enum Payload {
        case file(URL)
        case data(Data)

        /// The upload's total from its first snapshot: the bytes' count; a file's size is known once it is inspected.
        var totalBytes: Int64? {
            if case .data(let data) = self {
                return Int64(data.count)
            }
            return nil
        }
    }

    private func upload(_ path: S3Path, _ payload: Payload, options: S3UploadFileOptions) -> S3Operation<S3UploadResult> {
        let closed = { S3Operation<S3UploadResult>(failedWith: ClientLifecycle.closedClient, totalBytes: payload.totalBytes) }
        guard !lifecycle.isClosed else {
            return closed()
        }
        let target: BucketTarget
        do {
            target = try context.target(for: options.bucket)
        } catch {
            return S3Operation(failedWith: UploadMachine.map(error), totalBytes: payload.totalBytes)
        }
        if let invalid = options.progressStallTimeout?.validationError(suggestion: S3StallTimeout.uploadSuggestion) {
            return S3Operation(failedWith: invalid, totalBytes: payload.totalBytes)
        }
        // Before uploadData writes anything; uploadFile checks its file first, which writes nothing.
        if case .data = payload, let invalid = context.pathResolver().keyFailure(of: path) {
            return S3Operation(failedWith: invalid, totalBytes: payload.totalBytes)
        }
        let settings = context.settings
        let request = UploadMachine.Request(
            target: target,
            contentType: options.contentType ?? UploadMachine.defaultContentType,
            metadata: options.metadata,
            accelerate: options.useAccelerateEndpoint ?? settings.useAccelerateEndpoint,
            serverSideEncryption: options.serverSideEncryption
        )
        let watchdog = StallWatchdog(clientTimeout: settings.progressStallTimeout, uploadTimeout: options.progressStallTimeout)
        let id = TransferID.new()
        let machine: any TransferMachine = switch payload {
        case .file(let local):
            UploadMachine(
                id: id,
                path: path,
                local: local,
                request: request,
                multipartUploadThreshold: settings.multipartUploadThreshold,
                multipartUploadPartSize: settings.multipartUploadPartSize,
                watchdog: watchdog
            )
        case .data(let data):
            UploadDataMachine(
                id: id,
                path: path,
                data: data,
                request: request,
                multipartUploadThreshold: settings.multipartUploadThreshold,
                multipartUploadPartSize: settings.multipartUploadPartSize,
                watchdog: watchdog
            )
        }
        // `nil` if `close()` came after the check above.
        return submit(machine, id: id, to: target, isPersisted: true) ?? closed()
    }
}

private extension S3UploadFileOptions {
    /// `uploadData`'s options, which have the same fields.
    init(_ options: S3UploadDataOptions) {
        self.init(
            metadata: options.metadata,
            bucket: options.bucket,
            contentType: options.contentType,
            useAccelerateEndpoint: options.useAccelerateEndpoint,
            serverSideEncryption: options.serverSideEncryption,
            progressStallTimeout: options.progressStallTimeout
        )
    }
}

private extension S3StallTimeout {
    /// The suggestion for an upload's `progressStallTimeout` that isn't valid.
    static let uploadSuggestion = "Pass .seconds(_:) with a positive number of seconds, .disabled to turn the stall "
        + "timeout off for this upload, or nil to use the client's."
}
