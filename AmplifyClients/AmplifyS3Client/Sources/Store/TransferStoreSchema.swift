//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
@preconcurrency import SQLite
import SQLite3

/// The transfer store's schema, its migrations and its `meta` row. `PRAGMA user_version` is the store's version.
enum TransferStoreSchema {
    typealias Migration = @Sendable (Connection) throws -> Void

    /// One migration per version, in order: the one at index `n` takes a store from version `n` to `n + 1`. A new
    /// version is one more migration. They run with foreign keys off, so one can rebuild a table as SQLite documents.
    /// A version that adds a kind or a state must be a new version, so an older one refuses its store rather than
    /// dropping the rows it can't read.
    static let migrations: [Migration] = [createVersion1]

    /// Brings the store to the version `migrations` ends at, in one transaction.
    ///
    /// - Throws: `S3Error.transfer` for a store from a newer version, which it leaves as it is, and `UnreadableValue`
    ///   for a negative version, which no store has, so that the open can tell damage from a refusal.
    static func migrate(_ connection: Connection, migrations: [Migration] = TransferStoreSchema.migrations) throws {
        let target = Int64(migrations.count)
        let version = try userVersion(of: connection)
        guard version <= target else {
            throw TransferStoreFailure.newerVersion
        }
        guard version >= 0 else {
            throw UnreadableValue(column: "user_version")
        }
        guard version < target else {
            return
        }
        try connection.immediateTransaction {
            for migration in migrations[Int(version)...] {
                try migration(connection)
            }
            try connection.execute("PRAGMA user_version = \(target)")
        }
    }

    /// Read directly, since SQLite.swift's `userVersion` hides failures.
    static func userVersion(of connection: Connection) throws -> Int64 {
        try connection.scalar("PRAGMA user_version") as? Int64 ?? 0
    }

    /// Writes the scope into a new store's `meta` row, or checks that the existing row names it, and records `version`
    /// as the schema version.
    ///
    /// - Throws: `S3Error.transfer` for a store of another bucket, region or cacheIdentifier, a store with one against
    ///   a scope without one included.
    static func checkMeta(_ connection: Connection, scope: TransferScope, version: Int64) throws {
        try connection.immediateTransaction {
            let row = try connection.prepare("SELECT bucket, region, cache_identifier FROM meta WHERE id = 1").failableNext()
            guard let row else {
                try connection.run(
                    "INSERT INTO meta (id, schema_version, bucket, region, cache_identifier) VALUES (1, ?, ?, ?, ?)",
                    version,
                    scope.bucket,
                    scope.region,
                    scope.cacheIdentifier.map(TransferRows.blob)
                )
                return
            }
            let cacheIdentifier = (row[2] as? Blob).map { String(decoding: $0.bytes, as: UTF8.self) }
            // `==` on `String` ignores the normalization form, as `hash16` does.
            guard row[0] as? String == scope.bucket, row[1] as? String == scope.region, cacheIdentifier == scope.cacheIdentifier else {
                throw TransferStoreFailure.otherScope
            }
            try connection.run("UPDATE meta SET schema_version = ? WHERE id = 1", version)
        }
    }

    // The key, the content type, the KMS key ID and the cacheIdentifier are BLOBs of their UTF-8: SQLite.swift reads and
    // writes TEXT only up to a NUL, which they may hold. Dates are seconds since 2001, which convert to and from `Date`
    // exactly.
    // `range_upper` is NULL for a range from `range_lower` to the object's end. An inode number is stored as the signed
    // INTEGER of its 64 bits.
    private static func createVersion1(_ connection: Connection) throws {
        try connection.execute("""
        CREATE TABLE meta (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            schema_version INTEGER NOT NULL,
            bucket TEXT NOT NULL,
            region TEXT NOT NULL,
            cache_identifier BLOB
        );
        CREATE TABLE transfers (
            id TEXT PRIMARY KEY NOT NULL,
            revision INTEGER NOT NULL,
            kind TEXT NOT NULL,
            status TEXT NOT NULL,
            delivered INTEGER NOT NULL,
            object_key BLOB NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            content_type BLOB,
            metadata TEXT NOT NULL,
            sse_algorithm TEXT,
            sse_kms_key_id BLOB,
            accelerate INTEGER NOT NULL,
            source TEXT,
            destination TEXT,
            size INTEGER,
            source_modified_at REAL,
            source_inode INTEGER,
            range_lower INTEGER,
            range_upper INTEGER,
            upload_id TEXT,
            part_size INTEGER,
            etag TEXT,
            version_id TEXT,
            last_modified REAL,
            resume_data BLOB,
            last_error TEXT
        );
        CREATE TABLE parts (
            transfer_id TEXT NOT NULL REFERENCES transfers (id) ON DELETE CASCADE,
            number INTEGER NOT NULL,
            size INTEGER NOT NULL,
            etag TEXT,
            PRIMARY KEY (transfer_id, number)
        );
        CREATE TABLE tombstones (
            id TEXT PRIMARY KEY NOT NULL,
            revision INTEGER NOT NULL
        );
        """)
    }
}

extension Connection {
    /// Runs `body` in a `BEGIN IMMEDIATE` transaction, and commits it. A failure throws SQLite's own error: unlike
    /// SQLite.swift's `transaction`, it rolls back only a transaction SQLite hasn't already rolled back itself, as it
    /// does after some errors, such as a full disk, so a failed `ROLLBACK` can't take the error's place.
    func immediateTransaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE TRANSACTION")
        do {
            try body()
            try run("COMMIT TRANSACTION")
        } catch {
            if sqlite3_get_autocommit(handle) == 0 {
                try? run("ROLLBACK TRANSACTION")
            }
            throw error
        }
    }
}

/// A stored value of the wrong type, or missing; the store can't read the row it is in.
struct UnreadableValue: Error, Equatable {
    let column: String
}

/// A column a query's rows don't have: a fault in the schema, not in a row.
struct MissingColumn: Error, Equatable {
    let column: String
}
