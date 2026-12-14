//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// How a store keeps its records once open.
enum TransferStoreMode: Sendable, Equatable {
    /// In the scope's file, which the store holds locked: the records outlive the process, and earlier launches'
    /// records are there.
    case persistent
    /// In memory only, because another holder has the scope's file locked, or its file system can't lock files. The
    /// records go with the store, and the file's transfers, if there are any, aren't this store's to drive, so the
    /// coordinator skips reattach and cleanup.
    case memoryOnly
}

/// One scope's transfer records.
///
/// - Every write of a transfer carries a revision, and is ignored unless it is newer than the newest the store holds
///   for that transfer, a tombstone's included. A delete leaves a tombstone at the revision after the newest the store
///   held, so the store refuses a later write at that revision or older. It takes a newer one, so callers keep their
///   writes in order: a write sent before a delete arrives before it.
/// - Failures are `S3Error.transfer`, and their texts name no key and no path. A transfer whose write fails can carry
///   on in memory.
protocol TransferStore: Actor {
    /// Opens the store, unless it is open, and says how it keeps its records. Opening checks that the store is this
    /// scope's. Every other call opens the store first.
    @discardableResult
    func open() throws -> TransferStoreMode

    /// The records a launch still has work for or a result to report, oldest first, each with its parts in order:
    /// those not terminal, terminal ones not yet delivered, and failed or cancelled ones still to be aborted. The SQLite
    /// store drops a row it can't read, logs its transfer and column, and loads the rest.
    func load() throws -> [StoredTransfer]

    /// Writes `record`, unless the store holds it, or a tombstone of it, at the same or a newer revision. A record with
    /// another `uploadId` than the stored one drops the stored parts, which belong to the other upload.
    ///
    /// - Returns: Whether it was written.
    @discardableResult
    func upsert(_ record: TransferRecord) throws -> Bool

    /// Writes `part` as revision `revision` of its transfer, which takes that revision and `updatedAt` as the date it
    /// was last written. Ignored unless the transfer is stored, not deleted, and at an older revision.
    ///
    /// - Returns: Whether it was written.
    @discardableResult
    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool

    /// Deletes the transfer and its parts, leaving a tombstone at the revision after the newest the store held for it.
    ///
    /// - Returns: The tombstone's revision.
    @discardableResult
    func delete(_ id: TransferID) throws -> Int64

    /// Forgets every tombstone, so a later write of those transfers is taken whatever its revision. Safe once no write
    /// from before the deletes can still arrive.
    ///
    /// - Returns: How many there were.
    @discardableResult
    func purgeTombstones() throws -> Int

    /// Closes the store and lets go of its file; after this, every call throws. Calling it again does nothing.
    func close()
}

/// The `S3Error`s a transfer store throws.
enum TransferStoreFailure {
    static let notSaved = "Transfers for this bucket still run, but are not saved until the store can be opened, so they may "
        + "not resume after the app restarts."

    static func directory(_ error: Error) -> S3Error {
        .transfer("The transfer store's directory could not be created.", notSaved, error)
    }

    static func lock(_ error: Error) -> S3Error {
        .transfer("The transfer store's lock file could not be opened or locked.", notSaved, error)
    }

    static func damaged(_ error: Error) -> S3Error {
        .transfer("The transfer store's file is damaged, or is not a transfer store.", notSaved, error)
    }

    static func open(_ error: Error) -> S3Error {
        .transfer("The transfer store could not be opened.", notSaved, error)
    }

    static let newerVersion = S3Error.transfer(
        "The transfer store was written by a newer version of AmplifyS3Client.",
        "Transfers for this bucket still run, but are not saved until the app uses that version again."
    )

    static let otherScope = S3Error.transfer("The transfer store belongs to another bucket, region or cacheIdentifier.", notSaved)

    static let closed = S3Error.transfer(
        "The transfer store is closed.",
        "The transfer continues, but is not saved, so it won't resume after the app restarts."
    )

    static func read(_ error: Error) -> S3Error {
        .transfer(
            "The transfer store's records could not be read.",
            "Transfers from earlier launches can't be resumed; new ones still run.",
            error
        )
    }

    static func save(_ error: Error) -> S3Error {
        .transfer(
            "The transfer store could not save the transfer.",
            "The transfer continues, but may not resume after the app restarts.",
            error
        )
    }

    static func delete(_ error: Error) -> S3Error {
        .transfer(
            "The transfer store could not delete the transfer.",
            "Its record stays in the store; the transfer itself is not affected.",
            error
        )
    }

    static func purge(_ error: Error) -> S3Error {
        .transfer(
            "The transfer store could not forget its deleted transfers.",
            "Their tombstones stay in the store; transfers are not affected.",
            error
        )
    }
}
