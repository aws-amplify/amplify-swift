//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation
@preconcurrency import SQLite
import SQLite3

/// An open store file: its connection, and the lock held while it is open. Only its `SQLiteTransferStore` uses it, and
/// tests.
///
/// Each statement runs on SQLite.swift's serial queue, briefly. The busy timeout bounds a wait for another connection,
/// which only a process that ignores the lock would open.
final class SQLiteTransferFile {
    /// `nil` once closed.
    private var connection: Connection?
    private let lock: TransferStoreLock
    private let home: URL

    private init(connection: Connection, lock: TransferStoreLock, home: URL) {
        self.connection = connection
        self.lock = lock
        self.home = home
    }

    deinit {
        close()
    }

    /// Creates the store's directory, takes its lock, then opens and migrates the store and checks its `meta` row.
    ///
    /// - Parameter migrations: The store's migrations; tests add one.
    /// - Returns: `nil` if another holder has the lock; the file is not touched then.
    /// - Throws: `S3Error.transfer`, with the lock released.
    static func open(
        _ location: TransferStoreLocation,
        scope: TransferScope,
        home: URL,
        migrations: [TransferStoreSchema.Migration] = TransferStoreSchema.migrations
    ) throws -> SQLiteTransferFile? {
        try TransferStoreFiles.createDirectory(location.directory)
        guard let lock = try TransferStoreLock.acquire(at: location.lockFile) else {
            return nil
        }
        do {
            let connection = try Connection(location.storeFile.path)
            connection.usesExtendedErrorCodes = true
            connection.busyTimeout = 2
            // Before WAL, which changes the file: a store this client refuses is left as it was.
            try TransferStoreSchema.migrate(connection, migrations: migrations)
            try TransferStoreSchema.checkMeta(connection, scope: scope, version: Int64(migrations.count))
            // Foreign keys only now: inside the migrations' transaction, one that rebuilds a table couldn't turn them off.
            try connection.execute("PRAGMA foreign_keys = ON")
            try configureJournal(connection, store: scope.hash16)
            // The directory's exclusion covers a WAL file SQLite makes later; flagging the files is a backstop.
            for suffix in ["", "-wal", "-shm"] {
                TransferStoreFiles.protect(URL(fileURLWithPath: location.storeFile.path + suffix, isDirectory: false))
            }
            return SQLiteTransferFile(connection: connection, lock: lock, home: home)
        } catch let error as S3Error {
            lock.release()
            throw error
        } catch {
            lock.release()
            let code = resultCode(of: error).map { $0 & 0xff }
            throw code == SQLITE_CORRUPT || code == SQLITE_NOTADB ? TransferStoreFailure.damaged(error) : TransferStoreFailure.open(error)
        }
    }

    /// Closes the connection, then releases the lock. Calling it again does nothing.
    func close() {
        connection = nil
        lock.release()
    }

    func load() throws -> [StoredTransfer] {
        let connection = try openConnection()
        var parts: [TransferID: [PartRecord]] = [:]
        let partRows = try connection.prepare("SELECT transfer_id, number, size, etag FROM parts ORDER BY transfer_id, number")
        while let row = try partRows.failableNext() {
            let part = try TransferRows.part(from: row)
            parts[part.transferID, default: []].append(part)
        }
        var transfers: [StoredTransfer] = []
        // By creation date, then by the ID's bytes, as `TransferTable` sorts.
        let rows = try connection.prepare("SELECT * FROM transfers ORDER BY created_at, id")
        let columns = rows.columnNames
        while let row = try rows.failableNext() {
            let record = try TransferRows.record(from: RowReader(columns: columns, row: row), home: home)
            if !record.isSettled {
                transfers.append(StoredTransfer(record: record, parts: parts[record.id] ?? []))
            }
        }
        return transfers
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        let connection = try openConnection()
        let columns = try TransferRows.columns(of: record, home: home)
        var written = false
        try connection.transaction(.immediate) {
            if let stored = try storedTransfer(record.id, in: connection) {
                guard record.revision > stored.revision else {
                    return
                }
                let assignments = columns.dropFirst().map { "\($0.name) = ?" }.joined(separator: ", ")
                try connection.run(
                    "UPDATE transfers SET \(assignments) WHERE id = ?",
                    columns.dropFirst().map(\.value) + [record.id.stringValue as Binding?]
                )
                if stored.uploadId != record.uploadId {
                    try connection.run("DELETE FROM parts WHERE transfer_id = ?", record.id.stringValue)
                }
            } else {
                if let tombstone = try tombstoneRevision(record.id, in: connection), record.revision <= tombstone {
                    return
                }
                try connection.run("DELETE FROM tombstones WHERE id = ?", record.id.stringValue)
                let names = columns.map(\.name).joined(separator: ", ")
                let placeholders = columns.map { _ in "?" }.joined(separator: ", ")
                try connection.run("INSERT INTO transfers (\(names)) VALUES (\(placeholders))", columns.map(\.value))
            }
            written = true
        }
        return written
    }

    func upsert(_ part: PartRecord, revision: Int64) throws -> Bool {
        let connection = try openConnection()
        let id = part.transferID.stringValue
        var written = false
        try connection.transaction(.immediate) {
            guard let stored = try storedTransfer(part.transferID, in: connection), revision > stored.revision else {
                return
            }
            try connection.run("UPDATE transfers SET revision = ? WHERE id = ?", revision, id)
            try connection.run(
                "INSERT OR REPLACE INTO parts (transfer_id, number, size, etag) VALUES (?, ?, ?, ?)",
                id,
                part.number,
                part.size,
                part.eTag
            )
            written = true
        }
        return written
    }

    func delete(_ id: TransferID) throws -> Int64 {
        let connection = try openConnection()
        var revision: Int64 = 0
        try connection.transaction(.immediate) {
            let newest = try storedTransfer(id, in: connection)?.revision ?? tombstoneRevision(id, in: connection) ?? 0
            revision = newest + 1
            try connection.run("DELETE FROM parts WHERE transfer_id = ?", id.stringValue)
            try connection.run("DELETE FROM transfers WHERE id = ?", id.stringValue)
            try connection.run("INSERT OR REPLACE INTO tombstones (id, revision) VALUES (?, ?)", id.stringValue, revision)
        }
        return revision
    }

    func purgeTombstones() throws -> Int {
        let connection = try openConnection()
        try connection.run("DELETE FROM tombstones")
        return connection.changes
    }

    /// Puts the store in WAL mode with `synchronous = NORMAL`. Where the file system can't use WAL, the store keeps the
    /// journal SQLite gives it, with `synchronous = FULL`, and logs that, with the store's hash and no path.
    static func configureJournal(_ connection: Connection, store hash16: String) throws {
        let mode = try connection.scalar("PRAGMA journal_mode = WAL") as? String
        guard mode?.lowercased() == "wal" else {
            // A rollback journal needs FULL to survive a power loss.
            try connection.execute("PRAGMA synchronous = FULL")
            AmplifyLogging.logger(for: "AmplifyS3Client").warn(
                "Transfer store \(hash16) can't use WAL, so it keeps its \(mode ?? "unknown") journal with synchronous = FULL."
            )
            return
        }
        // NORMAL, WAL's recommended level: an app crash loses no commit; a power loss, those since the last checkpoint.
        try connection.execute("PRAGMA synchronous = NORMAL")
    }

    /// `PRAGMA <name>` on the store's own connection, for tests: some settings belong to the connection, not the file.
    func pragma(_ name: String) throws -> Binding? {
        try openConnection().scalar("PRAGMA \(name)")
    }

    /// SQLite's result code for `error`, extended where SQLite gives one; `nil` for other errors.
    static func resultCode(of error: Error) -> Int32? {
        switch error as? SQLite.Result {
        case .error(_, let code, _): code
        case .extendedError(_, let code, _): code
        case nil: nil
        }
    }

    private func openConnection() throws -> Connection {
        guard let connection else {
            throw TransferStoreFailure.closed
        }
        return connection
    }

    private struct StoredRevision {
        let revision: Int64
        let uploadId: String?
    }

    private func storedTransfer(_ id: TransferID, in connection: Connection) throws -> StoredRevision? {
        let row = try connection.prepare("SELECT revision, upload_id FROM transfers WHERE id = ?", id.stringValue).failableNext()
        guard let row else {
            return nil
        }
        guard let revision = row[0] as? Int64 else {
            throw UnreadableValue(column: "revision")
        }
        return StoredRevision(revision: revision, uploadId: row[1] as? String)
    }

    private func tombstoneRevision(_ id: TransferID, in connection: Connection) throws -> Int64? {
        guard let row = try connection.prepare("SELECT revision FROM tombstones WHERE id = ?", id.stringValue).failableNext() else {
            return nil
        }
        guard let revision = row[0] as? Int64 else {
            throw UnreadableValue(column: "revision")
        }
        return revision
    }
}
