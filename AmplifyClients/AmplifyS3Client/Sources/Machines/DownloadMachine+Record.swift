//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The record

extension DownloadMachine {
    /// Whether its records are written: only a download to a local file's are (D15).
    var isPersisted: Bool {
        destination != .memory
    }

    /// Starts the next attempt, the first, one after a pause, or one after the object changed, and saves the record with
    /// the state it starts in.
    mutating func beginAttemptAndPersist() -> [TransferAction] {
        let attempt = beginAttempt()
        return persist() + attempt
    }

    /// A write of the transfer's record as it stands now, for a download to a local file whose key is known; nothing for
    /// any other, as only those are persisted (D15). It holds what a relaunch needs to go on or to report the result:
    /// the key, the local file, the range, acceleration, the pinned `ETag`, the resume data while paused, the object
    /// once it has arrived, and the error a failed or cancelled download ended with.
    ///
    /// - Parameter error: The error the download ended with, for its terminal record.
    func persist(error: S3Error? = nil) -> [TransferAction] {
        guard case .file(let local) = destination, let key else {
            return []
        }
        let state = progress.state
        // The coordinator sets the revision and the dates.
        var record = TransferRecord(
            id: id,
            kind: .downloadFile,
            state: state,
            revision: 0,
            key: key,
            createdAt: .distantPast,
            updatedAt: .distantPast
        )
        record.useAccelerateEndpoint = accelerate
        record.destination = local
        record.bytesRange = range
        record.eTag = item?.eTag ?? eTag
        // A task made from resume data takes it over, so only a paused download's is worth keeping.
        record.resumeData = state == .paused ? resumeData : nil
        if let item {
            record.size = item.size
            record.contentType = item.contentType
            record.metadata = item.metadata
            record.versionID = item.versionID
            record.lastModified = item.lastModified
        }
        record.lastError = error.map(StoredError.init)
        return [.persist(record)]
    }
}
