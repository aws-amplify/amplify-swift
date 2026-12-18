//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The record

extension UploadMachine {
    /// A write of the transfer's record as it stands now, once its key is known; nothing before. It holds what a
    /// relaunch needs to go on or to report the result: its kind, the key, the local file, `uploadData`'s staged one,
    /// with the size, modification date and inode number it had when it was inspected, to tell if it changed or another
    /// file took its place, the content type, the metadata, acceleration, the uploaded object's `ETag` and version ID,
    /// and the error a failed or cancelled upload ended with. It has no part size: one PUT uploads the file.
    ///
    /// - Parameter error: The error the upload ended with, for its terminal record.
    func persist(error: S3Error? = nil) -> [TransferAction] {
        guard let key else {
            return []
        }
        // The coordinator sets the revision and the dates.
        var record = TransferRecord(
            id: id,
            kind: kind,
            state: progress.state,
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
        record.size = attributes?.size
        record.sourceModificationDate = attributes?.modificationDate
        record.sourceInode = attributes?.inode
        record.eTag = item?.eTag
        record.versionID = item?.versionID
        record.lastError = error.map(StoredError.init)
        return [.persist(record)]
    }
}
