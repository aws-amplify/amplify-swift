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

/// A row `SQLiteTransferFile.load` dropped: its transfer, if it could read the ID, and the column it could not read.
struct DroppedRow: Equatable {
    /// Whether it was a part of the transfer, not the transfer.
    let isPart: Bool
    let transferID: String?
    let column: String
}

/// An open store file: its connection, and the lock held while it is open. Only its `SQLiteTransferStore` uses it, and
/// tests.
///
/// A file SQLite reports as damaged, at the open or in a later statement, is replaced with an empty store while the
/// lock is still held, so no other store can have it open. A store this client refuses, from a newer version, of
/// another scope or with a clashing table, is left as it was.
///
/// Each statement runs synchronously on the calling thread: SQLite.swift's `queue.sync` blocks it while SQLite reads,
/// writes and syncs the file. The busy timeout bounds a wait for another connection, which only a process that ignores
/// the lock would open; that wait blocks the thread too, for up to 2 s.
final class SQLiteTransferFile {
    /// `nil` once closed, and while a damaged file is being replaced.
    private var connection: Connection?
    private let lock: TransferStoreLock
    private let location: TransferStoreLocation
    private let scope: TransferScope
    private let home: URL
    private let migrations: [TransferStoreSchema.Migration]

    private init(
        lock: TransferStoreLock,
        location: TransferStoreLocation,
        scope: TransferScope,
        home: URL,
        migrations: [TransferStoreSchema.Migration]
    ) {
        self.lock = lock
        self.location = location
        self.scope = scope
        self.home = home
        self.migrations = migrations
    }

    deinit {
        close()
    }

    /// Creates the store's directory, takes its lock, then opens and migrates the store and checks its `meta` row.
    ///
    /// - Parameters:
    ///   - migrations: The store's migrations; tests add one.
    ///   - onReplace: Called with the error of a damaged file before it is replaced.
    /// - Returns: `nil` if another holder has the lock; the file is not touched then. A file SQLite reports as damaged
    ///   (`SQLITE_CORRUPT` or `SQLITE_NOTADB`), or with a negative version, is replaced with an empty store once.
    /// - Throws: `S3Error.transfer`, with the lock released: for a store from a newer version, of another scope or that
    ///   fails to open, which is left as it was, and for a file still damaged after its replacement.
    static func open(
        _ location: TransferStoreLocation,
        scope: TransferScope,
        home: URL,
        migrations: [TransferStoreSchema.Migration] = TransferStoreSchema.migrations,
        onReplace: (Error) -> Void = { _ in }
    ) throws -> SQLiteTransferFile? {
        try TransferStoreFiles.createDirectory(location.directory)
        guard let lock = try TransferStoreLock.acquire(at: location.lockFile) else {
            return nil
        }
        let file = SQLiteTransferFile(lock: lock, location: location, scope: scope, home: home, migrations: migrations)
        do {
            do {
                try file.connect()
            } catch let error where isDamaged(error) || error is UnreadableValue {
                onReplace(error)
                try file.replaceDamagedFile()
            }
            return file
        } catch let error as S3Error {
            file.close()
            throw error
        } catch {
            file.close()
            throw isDamaged(error) || error is UnreadableValue ? TransferStoreFailure.damaged(error) : TransferStoreFailure.open(error)
        }
    }

    /// Replaces a damaged store with an empty one, under the lock this file holds: closes the connection, removes the
    /// store's file and SQLite's files beside it, never the lock file, and opens the new store.
    ///
    /// - Throws: What opening the new store throws; the file then has no connection.
    func replaceDamagedFile() throws {
        // The failing call has returned, so no statement holds the connection, and this closes it.
        connection = nil
        TransferStoreFiles.removeStore(location.storeFile)
        try connect()
    }

    /// Closes the connection, then releases the lock. Calling it again does nothing.
    func close() {
        connection = nil
        lock.release()
    }

    /// The records `TransferStore.load()` returns. A row it can't read is skipped and then deleted, a transfer's with its
    /// parts, and `onDrop` gets its transfer and the column it could not read. A column missing from `transfers`, or an
    /// SQLite error, fails the load instead, so a fault in the schema can't drop every row.
    func load(onDrop: (DroppedRow) -> Void = { _ in }) throws -> [StoredTransfer] {
        let connection = try openConnection()
        let rows = try readRows(connection, onDrop: onDrop)
        if !rows.droppedParts.isEmpty || !rows.droppedTransfers.isEmpty {
            try connection.immediateTransaction {
                for rowID in rows.droppedParts {
                    try connection.run("DELETE FROM parts WHERE rowid = ?", rowID)
                }
                // Each transfer's parts go with it, through `ON DELETE CASCADE`.
                for rowID in rows.droppedTransfers {
                    try connection.run("DELETE FROM transfers WHERE rowid = ?", rowID)
                }
            }
        }
        return rows.transfers
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        let connection = try openConnection()
        let columns = try TransferRows.columns(of: record, home: home)
        var written = false
        try connection.immediateTransaction {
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

    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        let connection = try openConnection()
        let id = part.transferID.stringValue
        var written = false
        try connection.immediateTransaction {
            guard let stored = try storedTransfer(part.transferID, in: connection), revision > stored.revision else {
                return
            }
            try connection.run(
                "UPDATE transfers SET revision = ?, updated_at = ? WHERE id = ?",
                revision,
                updatedAt.timeIntervalSinceReferenceDate,
                id
            )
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
        try connection.immediateTransaction {
            let newest = try storedTransfer(id, in: connection)?.revision ?? tombstoneRevision(id, in: connection) ?? 0
            // Only damage from outside gives `Int64.max`, and its tombstone would overflow.
            guard newest < Int64.max else {
                throw UnreadableValue(column: "revision")
            }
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

    /// `PRAGMA <name>` on the store's own connection, for tests: some settings belong to the connection, not the file.
    func pragma(_ name: String) throws -> Binding? {
        try openConnection().scalar("PRAGMA \(name)")
    }

    private func openConnection() throws -> Connection {
        guard let connection else {
            throw TransferStoreFailure.closed
        }
        return connection
    }

    /// Opens the file, migrates it, checks its `meta` row and sets the connection up. The connection is kept only once
    /// every step has succeeded, so a failed attempt's connection is closed when this returns.
    private func connect() throws {
        let connection = try Connection(location.storeFile.path)
        connection.usesExtendedErrorCodes = true
        connection.busyTimeout = 2
        // Before WAL, which changes the file: a store this client refuses is left as it was.
        try TransferStoreSchema.migrate(connection, migrations: migrations)
        try TransferStoreSchema.checkMeta(connection, scope: scope, version: Int64(migrations.count))
        // Foreign keys only now: inside the migrations' transaction, one that rebuilds a table couldn't turn them off.
        try connection.execute("PRAGMA foreign_keys = ON")
        try Self.configureJournal(connection, store: scope.hash16)
        // The directory's exclusion covers a WAL file SQLite makes later; flagging the files is a backstop.
        for suffix in ["", "-wal", "-shm"] {
            TransferStoreFiles.protect(URL(fileURLWithPath: location.storeFile.path + suffix, isDirectory: false))
        }
        self.connection = connection
    }

    private struct LoadedRows {
        var transfers: [StoredTransfer] = []
        var droppedParts: [Int64] = []
        var droppedTransfers: [Int64] = []
    }

    /// Reads every row, and returns the rowids of those it could not.
    private func readRows(_ connection: Connection, onDrop: (DroppedRow) -> Void) throws -> LoadedRows {
        var loaded = LoadedRows()
        var parts: [TransferID: [PartRecord]] = [:]
        let partRows = try connection.prepare("SELECT rowid, transfer_id, number, size, etag FROM parts ORDER BY transfer_id, number")
        while let row = try partRows.failableNext() {
            do {
                let part = try TransferRows.part(from: Array(row.dropFirst()))
                parts[part.transferID, default: []].append(part)
            } catch let unreadable as UnreadableValue {
                try loaded.droppedParts.append(Self.rowID(of: row))
                onDrop(DroppedRow(isPart: true, transferID: (row.dropFirst().first ?? nil) as? String, column: unreadable.column))
            }
        }
        // By creation date, then by the ID's bytes, as `TransferTable` sorts.
        let rows = try connection.prepare("SELECT rowid, * FROM transfers ORDER BY created_at, id")
        let columns = rows.columnNames
        while let row = try rows.failableNext() {
            let reader = RowReader(columns: columns, row: row)
            do {
                let record = try TransferRows.record(from: reader, home: home)
                if !record.isSettled {
                    loaded.transfers.append(StoredTransfer(record: record, parts: parts[record.id] ?? []))
                }
            } catch let unreadable as UnreadableValue {
                try loaded.droppedTransfers.append(Self.rowID(of: row))
                let id = try? reader.value("id", as: String.self)
                onDrop(DroppedRow(isPart: false, transferID: id, column: unreadable.column))
            }
        }
        return loaded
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

extension SQLiteTransferFile {
    /// Whether `error` is SQLite's report of a damaged file, `SQLITE_CORRUPT` or `SQLITE_NOTADB`.
    static func isDamaged(_ error: Error) -> Bool {
        let code = resultCode(of: error).map { $0 & 0xff }
        return code == SQLITE_CORRUPT || code == SQLITE_NOTADB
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
        // NORMAL suits WAL: an app crash loses no commit, a power loss or OS crash those since the last checkpoint.
        try connection.execute("PRAGMA synchronous = NORMAL")
    }

    /// SQLite's result code for `error`, extended where SQLite gives one; `nil` for other errors.
    static func resultCode(of error: Error) -> Int32? {
        switch error as? SQLite.Result {
        case .error(_, let code, _): code
        case .extendedError(_, let code, _): code
        case nil: nil
        }
    }

    /// The rowid a row's query selected first.
    private static func rowID(of row: [Binding?]) throws -> Int64 {
        guard let rowID = (row.first ?? nil) as? Int64 else {
            throw MissingColumn(column: "rowid")
        }
        return rowID
    }
}
