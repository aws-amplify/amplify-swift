//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// `listTransfers` (D17): the scope's persisted transfers, from this launch and earlier ones, each with an operation.
///
/// - A transfer that hasn't finished is listed with its live `S3Operation` while one lives, so two lists agree on one
///   instance; otherwise with a new one, around its live handle if a progress stream still holds that, which the
///   coordinator holds weakly, as it holds a submitted transfer's.
/// - A finished one no handle got is listed once, with a new operation whose `value` is its result at once; its record
///   then goes, or, for a failed or cancelled multipart upload still to be aborted, stays marked delivered for startup
///   cleanup, or until this coordinator's abort of it ends.
/// - A transfer is listed once its record is written, when its key is known. `downloadData`'s never are (D15).
/// - A finished transfer no handle got, one the coordinator ran or one it loaded, is kept in memory for a list only while
///   it keeps fewer than `undeliveredLimit` such results; otherwise its record waits in the store, for a later
///   coordinator of the scope.
extension TransferCoordinator {
    /// A finished transfer no handle got, which `listTransfers` returns once: one this coordinator ran, or one it found
    /// in the store.
    struct UndeliveredTransfer {
        /// Its latest record.
        let record: TransferRecord
        let outcome: TransferOutcome
        let final: S3TransferProgress
        /// The revision of its latest write, which the write that settles its record follows.
        let revision: Int64
        /// Its place in the coordinator's order of transfers.
        let sequence: UInt64
    }

    /// How many finished transfers no handle got the coordinator keeps in memory for `listTransfers`, those it loaded
    /// and those it ran together, so an app that never lists them doesn't fill its memory with them.
    static let undeliveredLimit = 1_000

    /// What `listTransfers` throws in an app extension, which runs no transfer: the transfer APIs' refusal, with its
    /// own suggestion, since the extension started no transfer.
    static let appExtensionList = S3Error.configuration(
        "This process is an app extension, and AmplifyS3Client does not support transfers from app extensions.",
        "List the bucket's transfers from the containing app."
    )

    /// The scope's persisted transfers, oldest first, once reattach is through.
    ///
    /// - Throws: `appExtensionList` in an app extension, which runs no transfer; `CancellationError` if the
    ///   calling task is cancelled before the transfers are listed, which then stay for the next call.
    nonisolated func listTransfers() async throws -> [S3Transfer] {
        guard !environment.bundle.isAppExtension else {
            throw Self.appExtensionList
        }
        await finishReattach()
        // A cancelled caller hands out no finished transfer, which only one list gets.
        try Task.checkCancellation()
        return await withCheckedContinuation { continuation in
            if case .terminated = inbox.yield(.list { continuation.resume(returning: $0) }) {
                continuation.resume(returning: [])
            }
        }
    }

    /// Lists the transfers, oldest first: by creation date, then in the order the coordinator took them in.
    func listedTransfers() -> [S3Transfer] {
        let bucket = S3BucketInfo(bucketName: scope.bucket, region: scope.region)
        var found: [(order: (Date, UInt64), transfer: S3Transfer)] = []
        for entry in transfers.values where entry.isPersisted && entry.deliveredToHandle != true {
            // Without a record its key isn't known yet.
            guard let record = entry.record else {
                continue
            }
            let kind: S3Transfer.Kind
            if entry.deliveredToHandle == nil {
                kind = record.kind == .downloadFile
                    ? .download(operation(of: entry.id, as: S3DownloadResult.self))
                    : .upload(operation(of: entry.id, as: S3UploadResult.self))
            } else if let finished = handOutWhileAborting(entry.id) {
                kind = record.kind == .downloadFile
                    ? .download(delivered(finished, as: S3DownloadResult.self))
                    : .upload(delivered(finished, as: S3UploadResult.self))
            } else {
                continue
            }
            found.append(((entry.createdAt, entry.sequence), S3Transfer(record, kind: kind, in: bucket)))
        }
        let finished = undelivered.values
        undelivered = [:]
        for transfer in finished {
            let record = transfer.record
            let kind: S3Transfer.Kind = record.kind == .downloadFile
                ? .download(delivered(transfer, as: S3DownloadResult.self))
                : .upload(delivered(transfer, as: S3UploadResult.self))
            settleDelivered(transfer)
            found.append(((record.createdAt, transfer.sequence), S3Transfer(record, kind: kind, in: bucket)))
        }
        return found.sorted { $0.order < $1.order }.map(\.transfer)
    }

    /// Transfer `id`'s live operation, or a new one around its live handle or a new handle, which the transfer then
    /// reports to.
    private func operation<Value: TransferResultValue>(of id: TransferID, as type: Value.Type) -> S3Operation<Value> {
        if let operation = transfers[id]?.operation as? S3Operation<Value> {
            return operation
        }
        let handle: TransferHandle<Value>
        if let live = transfers[id]?.handle as? TransferHandle<Value> {
            handle = live
        } else {
            let progress = transfers[id]?.machine.progress ?? S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .waiting)
            handle = TransferHandle(id: id, initial: progress, control: control)
            transfers[id]?.handle = handle
            transfers[id]?.reported = progress
        }
        let operation = S3Operation(handle: handle)
        transfers[id]?.operation = operation
        return operation
    }

    /// Transfer `id`'s result, which no handle got, for a new operation, while its multipart upload's abort is in flight:
    /// it is then delivered, so once the abort ends its record goes, or stays marked delivered if the abort failed, as
    /// `closeRecord(of:)` settles a delivered one's.
    private func handOutWhileAborting(_ id: TransferID) -> UndeliveredTransfer? {
        guard let entry = transfers[id], entry.deliveredToHandle == false, let record = entry.record, let outcome = entry.outcome else {
            return nil
        }
        transfers[id]?.deliveredToHandle = true
        rewriteRecord(of: id) { $0.delivered = true }
        return UndeliveredTransfer(
            record: record,
            outcome: outcome,
            final: entry.machine.progress,
            revision: entry.revision,
            sequence: entry.sequence
        )
    }

    /// A new operation holding `transfer`'s result.
    private func delivered<Value: TransferResultValue>(_ transfer: UndeliveredTransfer, as type: Value.Type) -> S3Operation<Value> {
        let handle = TransferHandle<Value>(id: transfer.record.id, initial: transfer.final, control: control)
        handle.deliver(transfer.outcome, final: transfer.final)
        return S3Operation(handle: handle)
    }

    /// Settles a finished transfer's record once a handle has its result, as `closeRecord(of:)` does for a delivered one:
    /// it goes, but a failed or cancelled multipart upload's still to be aborted, which is marked delivered.
    private func settleDelivered(_ transfer: UndeliveredTransfer) {
        let id = transfer.record.id
        guard transfer.record.hasPendingAbort else {
            _ = enqueue(.delete, of: id)
            return
        }
        var record = transfer.record
        record.delivered = true
        record.revision = transfer.revision + 1
        record.updatedAt = environment.clock.date()
        _ = enqueue(.upsert(record), of: id)
    }

    /// Fails `record`, an unfinished transfer found in the store that reattach can't go on from, such as one saved
    /// without what its machine needs, or a multipart upload whose part size this version would plan otherwise. It is
    /// saved failed and undelivered, at its next revision, with its upload ID, and kept for `listTransfers` as a
    /// finished record loaded from the store is, unless `undeliveredLimit` are kept; the list then settles it as any
    /// other.
    ///
    /// - Returns: The failed copy, which startup cleanup also acts on, and whether it is kept for a list.
    func failUnrebuilt(_ record: TransferRecord) -> (record: TransferRecord, isKept: Bool) {
        let error = Self.cannotResume(record)
        var failed = record
        failed.state = .failed
        failed.lastError = StoredError(error)
        failed.resumeData = nil
        failed.revision = record.revision + 1
        failed.updatedAt = environment.clock.date()
        _ = enqueue(.upsert(failed), of: record.id)
        guard undelivered.count < Self.undeliveredLimit else {
            return (failed, false)
        }
        lastSequence += 1
        // The error itself, not the stored one, which would drop the failure underneath.
        undelivered[record.id] = UndeliveredTransfer(
            record: failed,
            outcome: .failure(error),
            final: failed.finalProgress,
            revision: failed.revision,
            sequence: lastSequence
        )
        return (failed, true)
    }

    /// The failure of `record`'s transfer, which reattach can't go on from: with an upload ID, its multipart upload is
    /// to be aborted, which startup cleanup does.
    static func cannotResume(_ record: TransferRecord) -> S3Error {
        let kind = record.kind == .downloadFile ? "download" : "upload"
        guard record.uploadId != nil else {
            return .transfer("The \(kind) saved in the transfer store could not be resumed, so it was stopped.", "Start the \(kind) again.")
        }
        return .transfer(
            "The upload saved in the transfer store could not be resumed, so it was stopped, and its multipart upload is to be aborted.",
            "Start the upload again.",
            TransferFailure(reason: .multipartAborted)
        )
    }

    /// Keeps transfer `id`, which finished with no handle to take its result, for `listTransfers`: a persisted one whose
    /// record was written, unless `undeliveredLimit` are kept, when its undelivered record waits in the store alone.
    /// Any later write of the record must update or remove what is kept here, which `settleDelivered` writes past.
    func keepUndelivered(_ id: TransferID) {
        guard let entry = transfers[id], entry.isPersisted, let record = entry.record, let outcome = entry.outcome else {
            return
        }
        guard undelivered.count < Self.undeliveredLimit else {
            log("keeps transfer \(id.stringValue)'s result in its store only: it holds \(Self.undeliveredLimit) no list has had.")
            return
        }
        undelivered[id] = UndeliveredTransfer(
            record: record,
            outcome: outcome,
            final: entry.machine.progress,
            revision: entry.revision,
            sequence: entry.sequence
        )
    }
}

extension TransferCoordinator.UndeliveredTransfer {
    /// A finished record an earlier launch saved, which no handle got, with the result it holds; `nil` for one that
    /// doesn't hold one, as a completed download without its local file.
    init?(loaded record: TransferRecord, sequence: UInt64) {
        guard let outcome = record.outcome else {
            return nil
        }
        self.init(record: record, outcome: outcome, final: record.finalProgress, revision: record.revision, sequence: sequence)
    }
}

extension S3Transfer {
    /// `record`'s transfer in `bucket`: its key, its local file, `uploadData`'s none, and its creation date.
    init(_ record: TransferRecord, kind: Kind, in bucket: S3BucketInfo) {
        let localURL: URL? = switch record.kind {
        case .uploadFile: record.source
        case .uploadData: nil
        case .downloadFile: record.destination
        }
        self.init(kind: kind, path: record.key, bucket: bucket, localURL: localURL, createdAt: record.createdAt)
    }
}

extension TransferRecord {
    /// The result a finished record holds: the object as the upload made it or the download got it, or the error it
    /// ended with; `nil` for one that isn't finished, or a completed download without its local file.
    var outcome: TransferOutcome? {
        switch state {
        case .completed:
            let item = S3Item(
                path: key,
                size: size,
                lastModified: lastModified,
                eTag: eTag,
                contentType: contentType,
                metadata: metadata,
                versionID: versionID
            )
            guard kind == .downloadFile else {
                return .success(.upload(S3UploadResult(item: item)))
            }
            return destination.map { .success(.download(S3DownloadResult(item: item, localURL: $0))) }
        case .failed:
            return .failure(lastError?.error ?? Self.failedInEarlierLaunch)
        case .cancelled:
            return .failure(lastError?.error ?? (kind == .downloadFile ? DownloadMachine.cancelled : UploadMachine.cancelled))
        case .waiting, .inProgress, .paused:
            return nil
        }
    }

    /// The final snapshot of a finished record: every byte of a completed one, for a download's range those the object
    /// had, which S3 sent, as the download counted them, and none of one that failed or was cancelled, whose count
    /// isn't saved. `size` is the whole object's, `Content-Range`'s complete length for a range.
    var finalProgress: S3TransferProgress {
        let total: Int64? = switch (bytesRange, size) {
        case (.closed(let range)?, let size?) where range.lowerBound >= 0 && size >= 0:
            // No overflow: each value is at least 0, and `min` at most `size - 1`.
            max(0, min(range.upperBound, size - 1) - range.lowerBound + 1)
        case (.from(let offset)?, let size?) where offset >= 0 && size >= 0:
            max(0, size - offset)
        case (let range?, _):
            // No size saved, or a record no download writes.
            range.size
        case (nil, let size):
            size
        }
        return S3TransferProgress(transferredBytes: state == .completed ? total ?? 0 : 0, totalBytes: total, state: state)
    }

    private static let failedInEarlierLaunch = S3Error.unknown(
        "The transfer failed in an earlier launch of the app.",
        "Start the transfer again."
    )
}
