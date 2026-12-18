//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension ClientCore {
    /// Starts an upload of the file at `local` on its bucket's coordinator, and returns its operation at once: the
    /// transfer behind `uploadFile`, with one PUT or as a multipart upload. A bucket that is not valid, then a stall
    /// timeout that is not, fails the operation before it returns, with no coordinator; the upload checks everything
    /// else itself. It is persisted (D15).
    func upload(_ path: S3Path, from local: URL, options: S3UploadFileOptions) -> S3Operation<S3UploadResult> {
        let target: BucketTarget
        do {
            target = try context.target(for: options.bucket)
        } catch {
            return S3Operation(failedWith: UploadMachine.map(error))
        }
        if let invalid = options.progressStallTimeout?.validationError(suggestion: S3StallTimeout.uploadSuggestion) {
            return S3Operation(failedWith: invalid)
        }
        let settings = context.settings
        let machine = UploadMachine(
            path: path,
            local: local,
            request: UploadMachine.Request(
                target: target,
                contentType: options.contentType ?? UploadMachine.defaultContentType,
                metadata: options.metadata,
                accelerate: options.useAccelerateEndpoint ?? settings.useAccelerateEndpoint,
                serverSideEncryption: options.serverSideEncryption
            ),
            multipartUploadThreshold: settings.multipartUploadThreshold,
            multipartUploadPartSize: settings.multipartUploadPartSize,
            watchdog: StallWatchdog(clientTimeout: settings.progressStallTimeout, uploadTimeout: options.progressStallTimeout)
        )
        return submit(machine, id: machine.id, to: target, isPersisted: true)
    }
}

private extension S3StallTimeout {
    /// The suggestion for an upload's `progressStallTimeout` that isn't valid.
    static let uploadSuggestion = "Pass .seconds(_:) with a positive number of seconds, .disabled to turn the stall "
        + "timeout off for this upload, or nil to use the client's."
}
