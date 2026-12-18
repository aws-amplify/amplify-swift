//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
@preconcurrency import SQLite
import SQLite3
import XCTest

final class TransferStoreMigrationTests: XCTestCase {

    private let notSaved = "Transfers for this bucket still run, but are not saved until the store can be opened, so they may not resume after the app restarts."

    /// An empty file is a new store, which the store migrates to the current version.
    ///
    /// - Given: an empty file where the scope's store goes
    /// - When:
    ///    - a store opens it
    /// - Then:
    ///    - it opens persistent, at version 1, and takes a record
    ///
    func testAnEmptyFileMigratesToTheCurrentVersion() async throws {
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.location.directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: store.location.storeFile.path, contents: Data()))

        let mode = try await store.open()
        let written = try await store.upsert(.make("upload"))

        XCTAssertEqual(mode, .persistent)
        XCTAssertTrue(written)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: rawConnection(store)), 1)
    }

    /// A version 0 database migrates to the current version, keeping what was in it.
    ///
    /// - Given: a database at version 0 that holds a table of its own
    /// - When:
    ///    - a store opens it
    /// - Then:
    ///    - it opens at version 1 with the store's tables, and the other table keeps its row
    ///
    func testAVersion0DatabaseMigrates() async throws {
        let store = try makeStore()
        try makeDatabase(for: store, "CREATE TABLE notes (text TEXT); INSERT INTO notes VALUES ('kept');")

        try await store.open()

        let connection = try rawConnection(store)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 1)
        XCTAssertEqual(try connection.scalar("SELECT text FROM notes") as? String, "kept")
        XCTAssertEqual(try connection.scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'transfers'") as? Int64, 1)
    }

    /// A version 0 database whose tables clash with the store's is refused and left as it was.
    ///
    /// - Given: a database at version 0 with a `transfers` table of another shape
    /// - When:
    ///    - a store opens it
    /// - Then:
    ///    - the open throws `S3Error.transfer`, and the database is still at version 0, with no `meta` table
    ///
    func testAVersion0DatabaseWithAClashingTableIsRefused() async throws {
        let store = try makeStore()
        try makeDatabase(for: store, "CREATE TABLE transfers (value INTEGER);")

        await assertStoreFailure("The transfer store could not be opened.", notSaved, hiding: [store.location.directory.path]) {
            try await store.open()
        }

        let connection = try rawConnection(store)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 0)
        XCTAssertEqual(try connection.scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'meta'") as? Int64, 0)
    }

    /// A store from a newer version is refused and left as it was, and the failed open lets go of the lock.
    ///
    /// - Given: a database at version 2
    /// - When:
    ///    - a store opens it, and then another store of the scope does
    /// - Then:
    ///    - both opens throw `S3Error.transfer` saying a newer version wrote it, rather than the second running
    ///      memory-only, and the database is still at version 2, in its journal mode, with no `meta` table
    ///
    func testAStoreFromANewerVersionIsRefused() async throws {
        let store = try makeStore()
        try makeDatabase(for: store, "PRAGMA user_version = 2;")
        let other = SQLiteTransferStore(scope: store.scope, baseDirectory: store.location.directory)
        let description = "The transfer store was written by a newer version of AmplifyS3Client."
        let suggestion = "Transfers for this bucket still run, but are not saved until the app uses that version again."

        await assertStoreFailure(description, suggestion) { try await store.open() }
        await assertStoreFailure(description, suggestion) { try await other.open() }

        let connection = try rawConnection(store)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 2)
        XCTAssertEqual(try connection.scalar("PRAGMA journal_mode") as? String, "delete")
        XCTAssertEqual(try connection.scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'meta'") as? Int64, 0)
    }

    /// A failed open leaves the store unopened, so its next call tries again.
    ///
    /// - Given: a store whose file a newer version wrote
    /// - When:
    ///    - it opens; the file is then removed, and the same store opens again, writes and loads
    /// - Then:
    ///    - the first open throws `S3Error.transfer`; the second opens the store persistent, which takes the record and
    ///      loads it
    ///
    func testAFailedOpenIsTriedAgainOnTheNextCall() async throws {
        let store = try makeStore()
        try makeDatabase(for: store, "PRAGMA user_version = 2;")
        await assertStoreFailure(
            "The transfer store was written by a newer version of AmplifyS3Client.",
            "Transfers for this bucket still run, but are not saved until the app uses that version again."
        ) {
            try await store.open()
        }

        try FileManager.default.removeItem(at: store.location.storeFile)
        let mode = try await store.open()
        let written = try await store.upsert(.make("upload"))
        let loaded = try await store.load()

        XCTAssertEqual(mode, .persistent)
        XCTAssertTrue(written)
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("upload")])
    }

    /// Migrations run in order, from the stored version on, each once.
    ///
    /// - Given: a new database and two migrations that record when they run
    /// - When:
    ///    - it is migrated with the first, then with both, then with both again, and then with the first alone
    /// - Then:
    ///    - the first runs once and takes it to version 1, the second runs once and takes it to version 2, the third
    ///      call runs nothing, and the fourth throws `S3Error.transfer`, since version 2 is newer
    ///
    func testMigrationsRunInOrderFromTheStoredVersion() throws {
        let connection = try Connection(makeTemporaryDirectory(for: self).appendingPathComponent("runner.db").path)
        let runs = MigrationRuns()
        let first: TransferStoreSchema.Migration = { connection in
            runs.append("first")
            try connection.execute("CREATE TABLE first (value INTEGER)")
        }
        let second: TransferStoreSchema.Migration = { connection in
            runs.append("second")
            try connection.execute("CREATE TABLE second (value INTEGER)")
        }

        try TransferStoreSchema.migrate(connection, migrations: [first])
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 1)
        try TransferStoreSchema.migrate(connection, migrations: [first, second])
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 2)
        try TransferStoreSchema.migrate(connection, migrations: [first, second])

        XCTAssertEqual(runs.names, ["first", "second"])
        XCTAssertThrowsError(try TransferStoreSchema.migrate(connection, migrations: [first])) { error in
            assertS3Error(
                error,
                ExpectedS3Error(
                    caseName: "transfer",
                    description: "The transfer store was written by a newer version of AmplifyS3Client.",
                    suggestion: "Transfers for this bucket still run, but are not saved until the app uses that version again."
                )
            )
        }
    }

    /// Every pending migration runs in one call, in order.
    ///
    /// - Given: a new database, and two migrations, the second of which alters the table the first creates
    /// - When:
    ///    - it is migrated with both at once
    /// - Then:
    ///    - both run, the first one first, and the database is at version 2 with the altered table
    ///
    func testPendingMigrationsRunTogetherInOrder() throws {
        let connection = try Connection(makeTemporaryDirectory(for: self).appendingPathComponent("runner.db").path)
        let runs = MigrationRuns()
        let creates: TransferStoreSchema.Migration = { connection in
            runs.append("creates")
            try connection.execute("CREATE TABLE first (value INTEGER)")
        }
        let alters: TransferStoreSchema.Migration = { connection in
            runs.append("alters")
            try connection.execute("ALTER TABLE first ADD COLUMN added TEXT")
        }

        try TransferStoreSchema.migrate(connection, migrations: [creates, alters])

        XCTAssertEqual(runs.names, ["creates", "alters"])
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 2)
        let columns = try allRows(connection, "SELECT name FROM pragma_table_info('first')")
        XCTAssertEqual(columns.map { $0[0] as? String }, ["value", "added"])
    }

    /// A migration that rebuilds `transfers` the way SQLite documents keeps every part, since the store turns foreign
    /// keys on only after its migrations.
    ///
    /// - Given: a store's file holding a multipart upload with two parts, and a migration that copies `transfers` to a
    ///   new table, drops it and renames the copy
    /// - When:
    ///    - the file is opened with the store's migrations and that one
    /// - Then:
    ///    - the upload loads with both parts, SQLite's foreign key check finds nothing wrong, foreign keys are on, and
    ///      the store and its `meta` row are at version 2
    ///
    func testAMigrationThatRebuildsTransfersKeepsTheParts() async throws {
        let store = try makeStore()
        var record = TransferRecord.make("upload")
        record.uploadId = "upload-1"
        try await store.upsert(record)
        try await store.upsert(.make("upload", 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)
        try await store.upsert(.make("upload", 2, eTag: "\"etag-2\""), revision: 3, updatedAt: partWritten)
        await store.close()
        let rebuild: TransferStoreSchema.Migration = { connection in
            guard let create = try connection.scalar("SELECT sql FROM sqlite_schema WHERE name = 'transfers'") as? String else {
                throw FixtureError()
            }
            try connection.execute(create.replacingOccurrences(of: "CREATE TABLE transfers", with: "CREATE TABLE transfers_new"))
            try connection.execute("""
            INSERT INTO transfers_new SELECT * FROM transfers;
            DROP TABLE transfers;
            ALTER TABLE transfers_new RENAME TO transfers;
            """)
        }

        let file = try XCTUnwrap(
            SQLiteTransferFile.open(store.location, scope: store.scope, home: testHome, migrations: TransferStoreSchema.migrations + [rebuild])
        )
        defer { file.close() }
        let loaded = try file.load()

        XCTAssertEqual(loaded.map(\.parts.count), [2])
        let connection = try rawConnection(store)
        XCTAssertEqual(try allRows(connection, "PRAGMA foreign_key_check").count, 0)
        XCTAssertEqual(try file.pragma("foreign_keys") as? Int64, 1)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 2)
        XCTAssertEqual(try connection.scalar("SELECT schema_version FROM meta") as? Int64, 2)
    }

    /// A migration that fails changes nothing.
    ///
    /// - Given: a new database, and a migration that creates a table followed by one that fails
    /// - When:
    ///    - it is migrated with both
    /// - Then:
    ///    - the migration throws the failure, and the database is still at version 0, without the table
    ///
    func testAFailedMigrationChangesNothing() throws {
        let connection = try Connection(makeTemporaryDirectory(for: self).appendingPathComponent("runner.db").path)
        let creates: TransferStoreSchema.Migration = { try $0.execute("CREATE TABLE first (value INTEGER)") }
        let fails: TransferStoreSchema.Migration = { _ in throw FixtureError() }

        XCTAssertThrowsError(try TransferStoreSchema.migrate(connection, migrations: [creates, fails])) { error in
            XCTAssertTrue(error is FixtureError, "\(error)")
        }

        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 0)
        XCTAssertEqual(try connection.scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'first'") as? Int64, 0)
    }

    /// A file that is not a database is replaced with an empty store, and the replacement is logged without the path.
    ///
    /// - Given: a file of text where the scope's store goes
    /// - When:
    ///    - a store opens it, writes a record and loads
    /// - Then:
    ///    - it opens persistent, at version 1 with the scope's `meta` row, and takes the record and loads it; one
    ///      warning gives the store's hash and SQLite's code 26, `SQLITE_NOTADB`, but no path; the lock file is kept,
    ///      so another store of the scope still goes memory-only
    ///
    func testADamagedFileIsReplaced() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "damaged-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let base = try makeTemporaryDirectory(for: self)
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base)
        try Data(String(repeating: "This is not a database. ", count: 200).utf8).write(to: store.location.storeFile)

        let mode = try await store.open()
        let written = try await store.upsert(.make("upload"))
        let loaded = try await store.load()
        let lines = sink.recorded.filter { $0.contains(scope.hash16) }
        let otherMode = try await SQLiteTransferStore(scope: scope, baseDirectory: base).open()

        XCTAssertEqual(mode, .persistent)
        XCTAssertTrue(written)
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("upload")])
        let connection = try rawConnection(store)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 1)
        let meta = try allRows(connection, "SELECT bucket, region FROM meta")
        XCTAssertEqual(meta.map { $0.map { $0 as? String } }, [[scope.bucket, scope.region]])
        XCTAssertEqual(lines, [replacementLine(of: scope, "SQLite error 26")])
        XCTAssertFalse(lines.joined().contains(store.location.directory.path))
        XCTAssertEqual(otherMode, .memoryOnly)
    }

    /// A store whose schema is damaged is replaced with an empty one.
    ///
    /// - Given: a closed store's file holding a record, whose first page, which holds the schema, is overwritten after
    ///   the file's header
    /// - When:
    ///    - a store opens it and loads
    /// - Then:
    ///    - it opens persistent, without the record, and one warning gives the store's hash and SQLite's code 11,
    ///      `SQLITE_CORRUPT`
    ///
    func testAStoreWithADamagedSchemaIsReplaced() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "damaged-schema-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let base = try makeTemporaryDirectory(for: self)
        let written = SQLiteTransferStore(scope: scope, baseDirectory: base)
        try await written.upsert(.make("upload"))
        let pageSize = try XCTUnwrap(rawConnection(written).scalar("PRAGMA page_size") as? Int64)
        await written.close()
        try overwriteStorePage(1, of: written.location, pageSize: pageSize)

        let store = SQLiteTransferStore(scope: scope, baseDirectory: base)
        let mode = try await store.open()
        let loaded = try await store.load()

        XCTAssertEqual(mode, .persistent)
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(sink.recorded.filter { $0.contains(scope.hash16) }, [replacementLine(of: scope, "SQLite error 11")])
    }

    /// A store with a negative version, which no store has, is replaced as damaged.
    ///
    /// - Given: a database at version -1 that holds a table of its own
    /// - When:
    ///    - a store opens it
    /// - Then:
    ///    - it opens persistent, at version 1 without the other table, and one warning says the version was unreadable
    ///
    func testAStoreWithANegativeVersionIsReplaced() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "negative-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self))
        try makeDatabase(for: store, "CREATE TABLE notes (text TEXT); PRAGMA user_version = -1;")

        let mode = try await store.open()

        XCTAssertEqual(mode, .persistent)
        let connection = try rawConnection(store)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 1)
        XCTAssertEqual(try connection.scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'notes'") as? Int64, 0)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [replacementLine(of: scope, "an unreadable user_version value")]
        )
    }

    /// A file still damaged after one replacement is refused, and the failed open lets go of the lock.
    ///
    /// - Given: a store's location, and a migration that always fails as SQLite does on a damaged file
    /// - When:
    ///    - the file is opened with that migration, and then with the store's own migrations
    /// - Then:
    ///    - the first open throws `S3Error.transfer` saying the file is damaged, with `SQLITE_CORRUPT` underneath, after
    ///      the migration ran twice, before the replacement and after it; the second open returns the file
    ///
    func testAFileStillDamagedAfterOneReplacementIsRefused() async throws {
        let location = TransferStoreLocation(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let runs = MigrationRuns()
        let damaged: TransferStoreSchema.Migration = { _ in
            runs.append("damaged")
            throw SQLite.Result.error(message: "database disk image is malformed", code: SQLITE_CORRUPT, statement: nil)
        }

        await assertStoreFailure(
            "The transfer store's file is damaged, or is not a transfer store.",
            notSaved,
            sqliteCode: SQLITE_CORRUPT
        ) {
            _ = try SQLiteTransferFile.open(location, scope: .photos, home: testHome, migrations: [damaged])
        }

        XCTAssertEqual(runs.names, ["damaged", "damaged"])
        let file = try XCTUnwrap(SQLiteTransferFile.open(location, scope: .photos, home: testHome))
        file.close()
    }

    /// A store that another scope's `meta` row names is refused, whether its bucket, its region or its cacheIdentifier
    /// differs, one with an identifier against one without included.
    ///
    /// - Given: the stores of `my-videos` in `us-east-1`, of `my-photos` in `us-west-2`, and of `my-photos` in
    ///   `us-east-1` for "user-a", each renamed to the file name of `my-photos` in `us-east-1`; and that store renamed
    ///   to the file name of "user-a"'s
    /// - When:
    ///    - a store of the file name's scope opens each
    /// - Then:
    ///    - each open throws `S3Error.transfer`, saying the store belongs to another bucket, region or cacheIdentifier,
    ///      and the `meta` row still names the other scope
    ///
    func testAStoreOfAnotherScopeIsRefused() async throws {
        let userA = TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "user-a")
        let cases: [(written: TransferScope, opened: TransferScope)] = [
            (.videos, .photos),
            (TransferScope(bucket: "my-photos", region: "us-west-2"), .photos),
            (userA, .photos),
            (.photos, userA)
        ]
        for (written, opened) in cases {
            let base = try makeTemporaryDirectory(for: self)
            let writtenStore = SQLiteTransferStore(scope: written, baseDirectory: base)
            try await writtenStore.upsert(.make("other"))
            await writtenStore.close()
            let store = SQLiteTransferStore(scope: opened, baseDirectory: base)
            try FileManager.default.moveItem(at: writtenStore.location.storeFile, to: store.location.storeFile)

            await assertStoreFailure("The transfer store belongs to another bucket, region or cacheIdentifier.", notSaved) {
                try await store.open()
            }

            let meta = try allRows(rawConnection(store), "SELECT bucket, region, cache_identifier FROM meta")
            XCTAssertEqual(meta.map { $0[0] as? String }, [written.bucket], "\(written)")
            XCTAssertEqual(meta.map { $0[1] as? String }, [written.region], "\(written)")
            XCTAssertEqual(meta.map { ($0[2] as? Blob).map { String(decoding: $0.bytes, as: UTF8.self) } }, [written.cacheIdentifier], "\(written)")
        }
    }

    /// A scope spelled in another normalization form opens the same store.
    ///
    /// - Given: a store written for a bucket spelled with a composed é, then closed
    /// - When:
    ///    - a store for the bucket spelled with a decomposed é opens the same base directory
    /// - Then:
    ///    - it opens the same file, persistent, and loads the record
    ///
    func testAScopeSpelledInAnotherNormalizationFormOpensTheSameStore() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let composed = SQLiteTransferStore(scope: TransferScope(bucket: "caf\u{E9}", region: "us-east-1"), baseDirectory: base)
        try await composed.upsert(.make("upload"))
        await composed.close()

        let decomposed = SQLiteTransferStore(scope: TransferScope(bucket: "cafe\u{301}", region: "us-east-1"), baseDirectory: base)
        let mode = try await decomposed.open()
        let loaded = try await decomposed.load()

        XCTAssertEqual(decomposed.location, composed.location)
        XCTAssertEqual(mode, .persistent)
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("upload")])
    }

    private func makeStore() throws -> SQLiteTransferStore {
        SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
    }

    /// Creates the store's file as a database that `sql` sets up.
    private func makeDatabase(for store: SQLiteTransferStore, _ sql: String) throws {
        try FileManager.default.createDirectory(at: store.location.directory, withIntermediateDirectories: true)
        try Connection(store.location.storeFile.path).execute(sql)
    }
}

/// The names of the migrations that ran, in order.
///
/// - Note: `@unchecked Sendable`: `runs` is only touched while holding `lock`.
private final class MigrationRuns: @unchecked Sendable {
    private let lock = NSLock()
    private var runs: [String] = []

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return runs
    }

    func append(_ name: String) {
        lock.lock()
        runs.append(name)
        lock.unlock()
    }
}
