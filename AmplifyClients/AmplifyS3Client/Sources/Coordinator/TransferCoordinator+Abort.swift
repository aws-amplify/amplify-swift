//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The abort of a failed or cancelled multipart upload (T4). At most one AbortMultipartUpload is in flight per upload
/// ID. A failed or cancelled upload's record keeps its upload ID until its abort clears, or S3 refuses it.
extension TransferCoordinator {
    /// Sends the abort of `request`'s upload unless one is in flight (T4). When it is transfer `id`'s own upload, the
    /// transfer's record waits for it; see `closeRecord(of:)`. A transfer found in the store with no client's context
    /// yet sends it once it has one, even after it has finished.
    func requestAbort(_ request: MultipartUploadMachine.AbortRequest, for id: TransferID) {
        if transfers[id]?.record?.uploadId == request.uploadId {
            transfers[id]?.abort = .pending(uploadId: request.uploadId)
        }
        guard !abortsInFlight.contains(request.uploadId), transfers[id] != nil else {
            return
        }
        abortsInFlight.insert(request.uploadId)
        launch(for: id, outlivesTransfer: true) { .multipart(.abort(request, $0)) }
    }

    /// S3 answered the abort of `uploadId` with `answer`. A record that waits for it is settled once its transfer's
    /// result is delivered too, and a finished one startup cleanup aborted at once; a refused abort settles them as a
    /// cleared one does, since a later try would be refused too.
    func abortEnded(_ uploadId: String, _ answer: AbortAnswer) {
        abortsInFlight.remove(uploadId)
        // The upload ID, which is neither a key nor a path, so that the upload can be found.
        switch answer {
        case .cleared:
            break
        case .refused:
            warn("was refused the abort of multipart upload \(uploadId) (AccessDenied): the credentials need "
                + "s3:AbortMultipartUpload. No record keeps the upload; its parts stay until the bucket's lifecycle rule removes them.")
        case .failed:
            warn("could not abort multipart upload \(uploadId), whose parts S3 keeps until a later launch aborts it, if its "
                + "record was saved, for at most \(Self.staleDays) days, or the bucket's lifecycle rule removes them.")
        }
        let waiting = transfers.values.filter { $0.abort == .pending(uploadId: uploadId) }.map(\.id)
        for id in waiting {
            transfers[id]?.abort = answer == .failed ? .failed : .cleared
            closeRecord(of: id)
        }
        cleanupAbortEnded(uploadId, answer)
    }

    /// Settles a delivered transfer's record, then forgets the transfer. A record a handle got goes, and one none got
    /// stays, undelivered, for `listTransfers`, which this coordinator also keeps it for, in memory. A failed or
    /// cancelled multipart upload's record waits for its abort: until then it keeps the upload's ID, and is marked
    /// delivered if a handle got it, so a relaunch meanwhile aborts the upload and doesn't report it again. Once the
    /// abort clears, or S3 refuses it, a delivered record goes and an undelivered one loses the upload's ID; if it
    /// fails otherwise, the record keeps the ID for a later launch's cleanup.
    func closeRecord(of id: TransferID) {
        guard let entry = transfers[id], let delivered = entry.deliveredToHandle else {
            return
        }
        switch entry.abort {
        case .pending:
            if delivered {
                rewriteRecord(of: id) { $0.delivered = true }
            }
            // Kept until the abort ends.
            return
        case .failed:
            if delivered {
                rewriteRecord(of: id) { $0.delivered = true }
            }
        case .cleared where !delivered:
            rewriteRecord(of: id) { $0.uploadId = nil }
        case nil, .cleared:
            // A revision means a record was written. The writer skips this if the transfer's store failed.
            if delivered, entry.revision > 0 {
                _ = enqueue(.delete, of: id)
            }
        }
        if !delivered {
            keepUndelivered(id)
        }
        transfers[id] = nil
    }

    /// Writes transfer `id`'s last record again, with `change`, unless that changes nothing.
    func rewriteRecord(of id: TransferID, _ change: (inout TransferRecord) -> Void) {
        guard let record = transfers[id]?.record else {
            return
        }
        var changed = record
        change(&changed)
        if changed != record {
            persist(changed, for: id, date: environment.clock.date())
        }
    }
}
