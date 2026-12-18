//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Startup cleanup's file work, on the coordinator's blocking-I/O queue.
enum CleanupEffect: Sendable {
    /// Checks each loaded upload's local file against its record.
    case checkSources([CheckedSource])
    /// Lists the scope's staging directory, then checks its lock.
    case listStaging(StagingDirectory, StagingLock)

    /// What a refused one finds: nothing.
    var nothingFound: CleanupOutcome {
        switch self {
        case .checkSources:
            .sourcesChecked([])
        case .listStaging:
            .stagingListed([], isShared: false)
        }
    }
}

/// What startup cleanup's file work found.
enum CleanupOutcome: Sendable {
    /// The uploads whose local file failed its check, in the order they were checked.
    case sourcesChecked([SourceFailure])
    /// The names of the staging directory's entries, and whether another coordinator held its lock once they were
    /// listed, or it couldn't be taken; then none is deleted.
    case stagingListed([String], isShared: Bool)
}

/// A loaded upload's local file, `uploadData`'s staged copy for one, with the attributes its record saved.
struct CheckedSource: Sendable {
    let transfer: TransferID
    let kind: TransferKind
    let file: URL
    let attributes: UploadSource.Attributes
    /// Whether a missing file is left to the upload's `resume()`: a paused `uploadFile` upload's, as one on a drive not
    /// connected now or one iCloud evicted, may come back.
    let waitsForResume: Bool

    /// The upload's `S3Error.localFile` if its file is missing, but for one that `waitsForResume`, is no regular file,
    /// or has other attributes than the record's, with the texts the upload's own check gives; `nil` if it has them, or
    /// can't be reached now, which the upload's own check then meets as it reads the file. Run it on the blocking-I/O
    /// queue. On a network volume that stops answering, its `stat(2)` holds that queue, and so the bucket's other file
    /// work, until the volume gives up.
    func check() -> SourceFailure? {
        let failure: UploadSource.Failure
        do {
            guard try UploadSource.attributes(of: file) != attributes else {
                return nil
            }
            failure = .changed
        } catch let found as UploadSource.Failure {
            if found == .missing, waitsForResume {
                return nil
            }
            failure = found
        } catch {
            return nil
        }
        return SourceFailure(transfer: transfer, error: UploadSource.failure(failure, of: kind))
    }
}

/// An upload whose local file failed startup cleanup's check, with the error it fails with.
struct SourceFailure: Sendable {
    let transfer: TransferID
    let error: S3Error
}
