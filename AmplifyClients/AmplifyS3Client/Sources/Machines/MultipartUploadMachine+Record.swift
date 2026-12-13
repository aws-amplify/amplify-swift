//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The records

extension MultipartUploadMachine {
    /// A write of the transfer's record as it stands now, once its key is known; nothing before. It holds what a
    /// single-part upload's does, its kind and the source's size, modification date and inode number included, and the
    /// part size, and S3's upload ID once it is created. A failed or cancelled upload's keeps that ID until its abort
    /// clears. Its parts' records are written apart, as S3 gets each part.
    ///
    /// - Parameters:
    ///   - state: The state to save in place of the snapshot's: an abort saves the outcome it decided.
    ///   - error: The error the upload ends with, for its terminal record.
    func persist(state: S3TransferState? = nil, error: S3Error? = nil) -> [Action] {
        guard let key else {
            return []
        }
        // The coordinator sets the revision and the dates.
        var record = TransferRecord(
            id: id,
            kind: kind,
            state: state ?? progress.state,
            revision: 0,
            key: key,
            createdAt: .distantPast,
            updatedAt: .distantPast
        )
        record.contentType = request.contentType
        record.metadata = request.metadata
        record.serverSideEncryption = request.serverSideEncryption
        record.useAccelerateEndpoint = request.accelerate
        record.source = local
        record.size = attributes.size
        record.sourceModificationDate = attributes.modificationDate
        record.sourceInode = attributes.inode
        record.uploadId = uploadId
        record.partSize = plan?.partSize
        record.eTag = item?.eTag
        record.versionID = item?.versionID
        record.lastError = error.map(StoredError.init)
        return [.persist(record)]
    }

    /// A write of part `number`'s record, with the ETag S3 gave it.
    func persistPart(_ number: Int, eTag: String) -> [Action] {
        guard let part = parts[number] else {
            return []
        }
        return [.persistPart(PartRecord(transferID: id, number: number, size: part.size, eTag: eTag))]
    }
}
