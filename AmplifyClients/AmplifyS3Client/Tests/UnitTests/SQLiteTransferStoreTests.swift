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

final class SQLiteTransferStoreTests: XCTestCase {

    private let notSaved = "Transfers for this bucket still run, but are not saved until the store can be opened, so they may not resume after the app restarts."

    /// A store creates nothing until its first call, which creates its directory, file and lock file.
    ///
    /// - Given: a store whose base directory does not exist
    /// - When:
    ///    - its location is read, and then it is loaded
    /// - Then:
    ///    - nothing exists before the load; after it, the base directory holds the scope's store and lock file, and
    ///      at most SQLite's WAL files
    ///
    func testNothingIsCreatedBeforeTheFirstCall() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        XCTAssertEqual(store.location.storeFile, base.appendingPathComponent("awss3transfer_7854079d79d63ca3.db"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))

        let loaded = try await store.load()

        XCTAssertTrue(loaded.isEmpty)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: base.path))
        let file = "awss3transfer_7854079d79d63ca3.db"
        XCTAssertTrue(names.isSuperset(of: [file, "\(file).lock"]), "\(names)")
        XCTAssertTrue(names.isSubset(of: [file, "\(file).lock", "\(file)-wal", "\(file)-shm"]), "\(names)")
    }

    /// The store's directory, and so everything in it, is excluded from backup.
    ///
    /// - Given: an opened store
    /// - When:
    ///    - the attributes of its directory, its file and its lock file are read
    /// - Then:
    ///    - each is excluded from backup; SQLite's WAL and shared-memory files may be made after open, as on the iOS,
    ///      tvOS and watchOS simulators, so they are covered by the directory's exclusion, not a flag of their own
    ///
    func testTheStoreIsExcludedFromBackup() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        try await store.open()

        let file = store.location.storeFile.path
        for path in [base.path, file, store.location.lockFile.path] {
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, path)
        }
    }

    #if !os(macOS)
    /// The store's directory, file and lock file can be read from the device's first unlock on, whatever the app's
    /// default protection class.
    ///
    /// - Given: a base directory whose protection class is `complete`, as an app's default can be, where the file
    ///   system keeps classes
    /// - When:
    ///    - a store opens in it
    /// - Then:
    ///    - the directory, the store file and the lock file are `completeUntilFirstUserAuthentication`
    ///
    func testTheStoreIsReadableFromTheFirstUnlockOn() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try? (base as NSURL).setResourceValue(URLFileProtection.complete, forKey: .fileProtectionKey)
        guard try fileProtection(of: base) == .complete else {
            throw XCTSkip("The file system doesn't keep protection classes.")
        }
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)

        try await store.open()

        for url in [base, store.location.storeFile, store.location.lockFile] {
            XCTAssertEqual(try fileProtection(of: url), .completeUntilFirstUserAuthentication, url.lastPathComponent)
        }
    }

    private func fileProtection(of url: URL) throws -> URLFileProtection? {
        try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
    }
    #endif

    /// A new store has the schema, the settings and the scope's `meta` row.
    ///
    /// - Given: an opened store, and an opened store of the same bucket and region for the cacheIdentifier "user-a"
    /// - When:
    ///    - their files are read through other connections
    /// - Then:
    ///    - the first is in WAL mode at version 1, with the `meta`, `parts`, `tombstones` and `transfers` tables, and a
    ///      `meta` row of version 1 with the scope's bucket and region and no identifier; the second's `meta` row holds
    ///      the identifier's UTF-8
    ///
    func testANewStoreHasTheSchemaAndTheScope() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: base)
        try await store.open()
        let userA = SQLiteTransferStore(
            scope: TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "user-a"),
            baseDirectory: base
        )
        try await userA.open()

        let userAMeta = try allRows(rawConnection(userA), "SELECT cache_identifier FROM meta")
        XCTAssertEqual(userAMeta.map { ($0[0] as? Blob)?.bytes }, [Array("user-a".utf8)])
        let identifier = try allRows(rawConnection(store), "SELECT cache_identifier FROM meta")
        XCTAssertEqual(identifier.count, 1)
        XCTAssertNil(identifier.first?[0] ?? nil)
        let connection = try rawConnection(store)
        XCTAssertEqual(try connection.scalar("PRAGMA journal_mode") as? String, "wal")
        XCTAssertEqual(try connection.scalar("PRAGMA user_version") as? Int64, 1)
        let tables = try allRows(connection, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")
        XCTAssertEqual(tables.map { $0[0] as? String }, ["meta", "parts", "tombstones", "transfers"])
        let meta = try allRows(connection, "SELECT id, schema_version, bucket, region FROM meta")
        XCTAssertEqual(meta.count, 1)
        XCTAssertEqual(meta.first?[0] as? Int64, 1)
        XCTAssertEqual(meta.first?[1] as? Int64, 1)
        XCTAssertEqual(meta.first?[2] as? String, "my-photos")
        XCTAssertEqual(meta.first?[3] as? String, "us-east-1")
    }

    /// The row format is pinned, so a later version can migrate it.
    ///
    /// - Given: a store holding a record with every field set, and one of its parts, written later
    /// - When:
    ///    - the rows are read through another connection
    /// - Then:
    ///    - each column holds the value the schema documents: texts, flags as 0 and 1, the key, content type and KMS
    ///      key ID as UTF-8 BLOBs, dates as seconds since 2001, the part's write dating the transfer, JSON with sorted
    ///      keys, and paths in the home directory relative; a range from an offset to the object's end has no
    ///      `range_upper`
    ///
    func testTheRowFormatIsPinned() async throws {
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
        let record = TransferRecord.everyField()
        try await store.upsert(record)
        try await store.upsert(.make("every-field", 2, eTag: "\"etag-2\""), revision: 8, updatedAt: Date(timeIntervalSinceReferenceDate: 786_000_200.5))

        let connection = try rawConnection(store)
        let row = try XCTUnwrap(connection.prepare("SELECT * FROM transfers").failableNext())
        let columns = try connection.prepare("SELECT * FROM transfers").columnNames
        let values = Dictionary(uniqueKeysWithValues: zip(columns, row))
        XCTAssertEqual(values["id"] as? String, "every-field")
        XCTAssertEqual(values["revision"] as? Int64, 8)
        XCTAssertEqual(values["kind"] as? String, "uploadFile")
        XCTAssertEqual(values["status"] as? String, "paused")
        XCTAssertEqual(values["delivered"] as? Int64, 1)
        XCTAssertEqual((values["object_key"] as? Blob)?.bytes, Array(record.key.utf8))
        XCTAssertEqual(values["created_at"] as? Double, 786_000_000.123_456_7)
        // The part's write dates its transfer.
        XCTAssertEqual(values["updated_at"] as? Double, 786_000_200.5)
        XCTAssertEqual((values["content_type"] as? Blob)?.bytes, Array("image/jpeg; name=\"caf\u{E9}\"".utf8))
        XCTAssertEqual(values["metadata"] as? String, "{\"Author\":\"Zo\u{EB}\",\"empty\":\"\",\"note\":\"a \\\"quoted\\\"\\u0000 value\"}")
        XCTAssertEqual(values["sse_algorithm"] as? String, "aws:kms")
        XCTAssertEqual((values["sse_kms_key_id"] as? Blob)?.bytes, Array("alias/transfers\u{0}key".utf8))
        XCTAssertEqual(values["accelerate"] as? Int64, 1)
        XCTAssertEqual(values["source"] as? String, "~/Documents/photo one.jpg")
        XCTAssertEqual(values["destination"] as? String, "/Volumes/External/photo one.jpg")
        XCTAssertEqual(values["size"] as? Int64, Int64.max)
        XCTAssertEqual(values["source_modified_at"] as? Double, 785_999_000.5)
        XCTAssertEqual(values["source_inode"] as? Int64, -1)
        XCTAssertEqual(values["range_lower"] as? Int64, 100)
        XCTAssertEqual(values["range_upper"] as? Int64, 199)
        XCTAssertEqual(values["upload_id"] as? String, "upload-1")
        XCTAssertEqual(values["part_size"] as? Int64, 5_242_880)
        XCTAssertEqual(values["etag"] as? String, "\"etag-1\"")
        XCTAssertEqual(values["version_id"] as? String, "version-1")
        XCTAssertEqual(values["last_modified"] as? Double, 785_000_000.25)
        XCTAssertEqual((values["resume_data"] as? Blob)?.bytes, [0, 1, 2, 255])
        XCTAssertEqual(
            values["last_error"] as? String,
            "{\"case\":\"service\",\"code\":\"SlowDown\",\"description\":\"S3 is busy. S3 returned HTTP 503 SlowDown.\","
                + "\"status\":503,\"suggestion\":\"Retry later.\"}"
        )
        XCTAssertEqual(values.count, 27)

        let part = try XCTUnwrap(connection.prepare("SELECT transfer_id, number, size, etag FROM parts").failableNext())
        XCTAssertEqual(part[0] as? String, "every-field")
        XCTAssertEqual(part[1] as? Int64, 2)
        XCTAssertEqual(part[2] as? Int64, 20)
        XCTAssertEqual(part[3] as? String, "\"etag-2\"")

        var fromOffset = TransferRecord.make("from-offset", kind: .downloadFile, created: 1)
        fromOffset.bytesRange = .from(100)
        try await store.upsert(fromOffset)
        let range = try allRows(connection, "SELECT range_lower, range_upper FROM transfers WHERE id = 'from-offset'")
        XCTAssertEqual(range.first?[0] as? Int64, 100)
        XCTAssertEqual(range.first?.count, 2)
        XCTAssertNil(range.first?[1] ?? nil)
    }

    /// Records, parts and tombstones outlive the store that wrote them.
    ///
    /// - Given: a store holding a record with every field set and a part, and a deleted transfer, which is closed
    /// - When:
    ///    - a new store opens the same file
    /// - Then:
    ///    - it loads the record, dated by its part's write, and its part, and refuses a stale write of the deleted
    ///      transfer
    ///
    func testRecordsOutliveTheStore() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let first = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        var record = TransferRecord.everyField()
        try await first.upsert(record)
        try await first.upsert(.make("every-field", 1, eTag: "\"etag-1\""), revision: 8, updatedAt: partWritten)
        try await first.upsert(.make("deleted", revision: 2))
        try await first.delete(TransferID("deleted"))
        await first.close()

        let second = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        let mode = try await second.open()
        let loaded = try await second.load()
        let stale = try await second.upsert(.make("deleted", revision: 3))

        XCTAssertEqual(mode, .persistent)
        record.revision = 8
        record.updatedAt = partWritten
        XCTAssertEqual(loaded, [StoredTransfer(record: record, parts: [.make("every-field", 1, eTag: "\"etag-1\"")])])
        XCTAssertFalse(stale)
    }

    /// A store whose file another store has locked keeps its records in memory, says so, and never touches the file.
    ///
    /// - Given: a store that holds the scope's file, with a record in it
    /// - When:
    ///    - a second store of the scope opens, writes and loads; the first then closes, and a third store opens
    /// - Then:
    ///    - the second reports `.memoryOnly`, sees only its own record, and still does after the first closes, and it
    ///      logs why, once; neither store sees the other's record; the third opens the file and loads the first's record
    ///
    func testASecondOpenerOfALockedStoreGoesMemoryOnly() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = TransferScope(bucket: "locked-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let first = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        let second = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        let firstMode = try await first.open()
        try await first.upsert(.make("in-the-file"))

        let secondMode = try await second.open()
        try await second.upsert(.make("in-memory"))
        let secondLoaded = try await second.load()
        let firstLoaded = try await first.load()
        await first.close()
        let secondModeLater = try await second.open()
        let secondLoadedLater = try await second.load()
        let third = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        let thirdMode = try await third.open()
        let thirdLoaded = try await third.load()

        XCTAssertEqual([firstMode, secondMode, secondModeLater, thirdMode], [.persistent, .memoryOnly, .memoryOnly, .persistent])
        XCTAssertEqual(secondLoaded.map(\.record.id), [TransferID("in-memory")])
        XCTAssertEqual(secondLoadedLater.map(\.record.id), [TransferID("in-memory")])
        XCTAssertEqual(firstLoaded.map(\.record.id), [TransferID("in-the-file")])
        XCTAssertEqual(thirdLoaded.map(\.record.id), [TransferID("in-the-file")])
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: Another holder has transfer store \(scope.hash16) locked, so this one keeps its transfers in memory."]
        )
    }

    /// Local files in the home directory are stored relative to it, so they follow the app's container when it moves.
    ///
    /// - Given: a store holding a record whose source is in the home directory and whose destination is outside it,
    ///   and one whose source is reached through `..`
    /// - When:
    ///    - the rows are read, and a store with another home directory opens the file
    /// - Then:
    ///    - the first source is stored as `~/…` and the others as absolute paths; the new store finds the first source
    ///      in its home directory, and the other paths where they were
    ///
    func testFilesInTheHomeDirectoryFollowIt() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        var inHome = TransferRecord.make("in-home", created: 1)
        inHome.source = testHome.appendingPathComponent("Library/Caches/clip.mov", isDirectory: false)
        inHome.destination = URL(fileURLWithPath: "/private/var/tmp/clip.mov", isDirectory: false)
        var dotted = TransferRecord.make("dotted", created: 2)
        dotted.source = URL(fileURLWithPath: "/Users/tester/../other/clip.mov", isDirectory: false)
        try await store.upsert(inHome)
        try await store.upsert(dotted)

        let rows = try allRows(rawConnection(store), "SELECT source, destination FROM transfers ORDER BY created_at")
        await store.close()
        let movedHome = URL(fileURLWithPath: "/Users/moved", isDirectory: true)
        let moved = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: movedHome)
        let loaded = try await moved.load()

        XCTAssertEqual(rows.map { $0[0] as? String }, ["~/Library/Caches/clip.mov", "/Users/tester/../other/clip.mov"])
        XCTAssertEqual(rows.first?[1] as? String, "/private/var/tmp/clip.mov")
        XCTAssertEqual(loaded.first?.record.source, movedHome.appendingPathComponent("Library/Caches/clip.mov", isDirectory: false))
        XCTAssertEqual(loaded.first?.record.destination, inHome.destination)
        XCTAssertEqual(loaded.last?.record.source, dotted.source)
    }

    /// Files in the home directory follow it whether the file's URL, or the home directory, spells `/var` as
    /// `/private/var`, as Foundation does for some of a container's URLs on a device.
    ///
    /// - Given: a store whose home directory is spelled `/var/…`, holding records whose sources are in it, spelled
    ///   `/private/var/…` and `/var/…`, and one in `/private/var/tmp`, outside it
    /// - When:
    ///    - the rows are read; a store whose moved home directory is spelled `/private/var/…` loads the file, and writes
    ///      a record whose source is in that directory, spelled `/var/…`
    /// - Then:
    ///    - the sources in the home directories are stored as `~/…` and load from the moved one; the other is stored,
    ///      and loads, by its absolute path
    ///
    func testFilesInTheHomeDirectoryFollowItInEitherSpellingOfVar() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let containers = "mobile/Containers/Data/Application"
        let store = SQLiteTransferStore(
            scope: .photos,
            baseDirectory: base,
            homeDirectory: URL(fileURLWithPath: "/var/\(containers)/OLD", isDirectory: true)
        )
        let sources = ["/private/var/\(containers)/OLD/tmp/trim.mov", "/var/\(containers)/OLD/Documents/photo.jpg", "/private/var/tmp/outside.mov"]
        for (index, path) in sources.enumerated() {
            var record = TransferRecord.make("source-\(index)", created: Double(index))
            record.source = URL(fileURLWithPath: path, isDirectory: false)
            try await store.upsert(record)
        }
        let rows = try allRows(rawConnection(store), "SELECT source FROM transfers ORDER BY created_at")
        await store.close()

        let moved = SQLiteTransferStore(
            scope: .photos,
            baseDirectory: base,
            homeDirectory: URL(fileURLWithPath: "/private/var/\(containers)/NEW", isDirectory: true)
        )
        let loaded = try await moved.load()
        var inMovedHome = TransferRecord.make("in-moved-home", created: 3)
        inMovedHome.source = URL(fileURLWithPath: "/var/\(containers)/NEW/tmp/clip.mov", isDirectory: false)
        try await moved.upsert(inMovedHome)
        let movedRows = try allRows(rawConnection(moved), "SELECT source FROM transfers WHERE id = 'in-moved-home'")

        XCTAssertEqual(rows.map { $0[0] as? String }, ["~/tmp/trim.mov", "~/Documents/photo.jpg", "/private/var/tmp/outside.mov"])
        XCTAssertEqual(
            loaded.map { $0.record.source?.path },
            ["/private/var/\(containers)/NEW/tmp/trim.mov", "/private/var/\(containers)/NEW/Documents/photo.jpg", "/private/var/tmp/outside.mov"]
        )
        XCTAssertEqual(movedRows.map { $0[0] as? String }, ["~/tmp/clip.mov"])
    }

    /// A local file's URL the store could not read back is refused, so it never reaches the file.
    ///
    /// - Given: an opened store holding a transfer
    /// - When:
    ///    - transfers are written whose destination is a relative file URL, whose source is a relative URL, and whose
    ///      source is not a file URL
    /// - Then:
    ///    - each write throws `S3Error.transfer` with the save text, and logs the transfer's ID and why, with no path;
    ///      the store then loads only the first transfer
    ///
    func testAURLTheStoreCouldNotReadBackIsRefused() async throws {
        _ = RecordingLogSink.shared
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
        try await store.upsert(.make("stored"))
        var relativeFile = TransferRecord.make(UUID().uuidString, kind: .downloadFile, created: 1)
        relativeFile.destination = URL(string: "file:./out.bin")
        var relative = TransferRecord.make(UUID().uuidString, created: 2)
        relative.source = URL(string: "Documents/photo.jpg")
        var remote = TransferRecord.make(UUID().uuidString, created: 3)
        remote.source = URL(string: "https://example.com/photo.jpg")

        for record in [relativeFile, relative, remote] {
            await assertStoreFailure(
                "The transfer store could not save the transfer.",
                "The transfer continues, but may not resume after the app restarts.",
                hiding: ["out.bin", "photo.jpg"]
            ) {
                try await store.upsert(record)
            }
            let id = record.id.stringValue
            XCTAssertEqual(
                loggedLines(containing: id),
                ["warn AmplifyS3Client: Transfer store 7854079d79d63ca3 could not save transfer \(id): a URL that is not an absolute file URL."]
            )
        }

        let loaded = try await store.load()
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("stored")])
    }

    /// A write that fails after the store opened is logged and thrown, rolls back, and the store goes on working.
    ///
    /// - Given: an opened store holding a transfer, whose `parts` table another connection drops
    /// - When:
    ///    - a part of the transfer is written, then the transfer with an upload ID, which drops its parts, then another
    ///      transfer
    /// - Then:
    ///    - the first two writes throw `S3Error.transfer`, with SQLite's error underneath, and log the transfer's ID and
    ///      SQLite's code, but not the key; neither changed the transfer's row, which is still at revision 1 with no
    ///      upload ID; the other write is taken
    ///
    func testAWriteFailureIsLoggedAndThrown() async throws {
        _ = RecordingLogSink.shared
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let id = UUID().uuidString
        try await store.upsert(.make(id, key: "public/secret-key.jpg"))
        try rawConnection(store).execute("DROP TABLE parts")
        var withUpload = TransferRecord.make(id, revision: 3, key: "public/secret-key.jpg")
        withUpload.uploadId = "upload-1"

        for write in [{ try await store.upsert(.make(id, 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten) }, { try await store.upsert(withUpload) }] {
            await assertStoreFailure(
                "The transfer store could not save the transfer.",
                "The transfer continues, but may not resume after the app restarts.",
                sqliteCode: SQLITE_ERROR
            ) {
                _ = try await write()
            }
        }
        let other = try await store.upsert(.make("other", created: 1))

        XCTAssertTrue(other)
        let row = try allRows(rawConnection(store), "SELECT revision, upload_id FROM transfers WHERE id = '\(id)'")
        XCTAssertEqual(row.first?[0] as? Int64, 1)
        XCTAssertEqual(row.first?.count, 2)
        XCTAssertNil(row.first?[1] ?? nil)
        XCTAssertEqual(
            loggedLines(containing: id),
            [
                "warn AmplifyS3Client: Transfer store 7854079d79d63ca3 could not save a part of transfer \(id): SQLite error 1.",
                "warn AmplifyS3Client: Transfer store 7854079d79d63ca3 could not save transfer \(id): SQLite error 1."
            ]
        )
    }

    /// A write that SQLite rolls back itself fails with SQLite's own error, not that of the rollback that then fails.
    ///
    /// - Given: an opened store holding a transfer, and a trigger another connection adds that rolls back every part
    ///   write's transaction, as SQLite does itself after some failures, such as a full disk
    /// - When:
    ///    - a part of the transfer is written, then another transfer
    /// - Then:
    ///    - the part's write throws `S3Error.transfer` with the save text and the trigger's `SQLITE_CONSTRAINT_TRIGGER`
    ///      underneath, which the log gives; the transfer is still at its revision, and the other write is taken
    ///
    func testAWriteSQLiteRollsBackKeepsSQLitesError() async throws {
        _ = RecordingLogSink.shared
        // SQLITE_CONSTRAINT_TRIGGER, which Swift doesn't import.
        let constraintTrigger = SQLITE_CONSTRAINT | (7 << 8)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let id = UUID().uuidString
        try await store.upsert(.make(id))
        try rawConnection(store).execute("CREATE TRIGGER refuse_parts BEFORE INSERT ON parts BEGIN SELECT RAISE(ROLLBACK, 'refused'); END;")

        await assertStoreFailure(
            "The transfer store could not save the transfer.",
            "The transfer continues, but may not resume after the app restarts.",
            sqliteCode: constraintTrigger
        ) {
            try await store.upsert(.make(id, 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)
        }
        let other = try await store.upsert(.make("other", created: 1))

        XCTAssertTrue(other)
        XCTAssertEqual(try rawConnection(store).scalar("SELECT revision FROM transfers WHERE id = ?", id) as? Int64, 1)
        XCTAssertEqual(
            loggedLines(containing: id),
            ["warn AmplifyS3Client: Transfer store 7854079d79d63ca3 could not save a part of transfer \(id): SQLite error \(constraintTrigger)."]
        )
    }

    /// Each kind of write that fails throws its own text, and writes that don't need the failing table still work.
    ///
    /// - Given: an opened store holding a transfer, whose `tombstones` table another connection drops
    /// - When:
    ///    - a new transfer is written, the stored one is deleted, the tombstones are purged, and the stored one is
    ///      written at a newer revision
    /// - Then:
    ///    - the first three throw `S3Error.transfer` with the save, delete and purge texts, with SQLite's error
    ///      underneath, and the last is taken
    ///
    func testEachFailedWriteSaysWhatFailed() async throws {
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try await store.upsert(.make("stored"))
        try rawConnection(store).execute("DROP TABLE tombstones")

        await assertStoreFailure(
            "The transfer store could not save the transfer.",
            "The transfer continues, but may not resume after the app restarts.",
            sqliteCode: SQLITE_ERROR
        ) {
            try await store.upsert(.make("new", created: 1))
        }
        await assertStoreFailure(
            "The transfer store could not delete the transfer.",
            "Its record stays in the store; the transfer itself is not affected.",
            sqliteCode: SQLITE_ERROR
        ) {
            try await store.delete(TransferID("stored"))
        }
        await assertStoreFailure(
            "The transfer store could not forget its deleted transfers.",
            "Their tombstones stay in the store; transfers are not affected.",
            sqliteCode: SQLITE_ERROR
        ) {
            try await store.purgeTombstones()
        }
        let updated = try await store.upsert(.make("stored", revision: 2, state: .paused))

        XCTAssertTrue(updated)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.map(\.record.state), [.paused])
    }

    /// A row the store can't read is dropped, a transfer's with its parts, and the rest load.
    ///
    /// - Given: a store holding two transfers with two parts each, of which another connection damages one row in one
    ///   of seven ways: a `kind` this version doesn't know, a byte range that ends before it starts, one with an end but
    ///   no start, a relative source or destination path, or a part whose size or number is not a number
    /// - When:
    ///    - the store is loaded twice
    /// - Then:
    ///    - the first load returns the other transfer with its parts, or, for the part, both transfers without it; the
    ///      damaged row, and a dropped transfer's parts, are gone from the file; one warning names the transfer and the
    ///      column, and the second load returns the same and logs nothing more
    ///
    func testAnUnreadableRowIsDroppedAndTheRestLoad() async throws {
        let sink = RecordingLogSink.shared
        let damages: [(sql: String, column: String, dropsTheTransfer: Bool)] = [
            ("UPDATE transfers SET kind = 'copy' WHERE id = 'damaged'", "kind", true),
            ("UPDATE transfers SET range_lower = 10, range_upper = 5 WHERE id = 'damaged'", "range_lower", true),
            ("UPDATE transfers SET range_lower = NULL, range_upper = 5 WHERE id = 'damaged'", "range_lower", true),
            ("UPDATE transfers SET source = 'Documents/photo.jpg' WHERE id = 'damaged'", "source", true),
            ("UPDATE transfers SET destination = 'Downloads/photo.jpg' WHERE id = 'damaged'", "destination", true),
            ("UPDATE parts SET size = 'big' WHERE transfer_id = 'damaged' AND number = 2", "size", false),
            ("UPDATE parts SET number = 'two' WHERE transfer_id = 'damaged' AND number = 2", "number", false)
        ]
        for damage in damages {
            let scope = TransferScope(bucket: "unreadable-\(UUID().uuidString.lowercased())", region: "us-east-1")
            let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
            for (index, id) in ["damaged", "kept"].enumerated() {
                try await store.upsert(.make(id, created: Double(index)))
                try await store.upsert(.make(id, 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)
                try await store.upsert(.make(id, 2, eTag: "\"etag-2\""), revision: 3, updatedAt: partWritten)
            }
            try rawConnection(store).execute(damage.sql)

            let loaded = try await store.load()
            let loadedAgain = try await store.load()

            let ids = damage.dropsTheTransfer ? ["kept"] : ["damaged", "kept"]
            XCTAssertEqual(loaded.map(\.record.id.stringValue), ids, damage.sql)
            XCTAssertEqual(loaded.map { $0.parts.map(\.number) }, damage.dropsTheTransfer ? [[1, 2]] : [[1], [1, 2]], damage.sql)
            XCTAssertEqual(loadedAgain, loaded, damage.sql)
            let connection = try rawConnection(store)
            XCTAssertEqual(try allRows(connection, "SELECT id FROM transfers ORDER BY id").map { $0[0] as? String }, ids, damage.sql)
            let damagedParts = try allRows(connection, "SELECT number FROM parts WHERE transfer_id = 'damaged' ORDER BY number")
            XCTAssertEqual(damagedParts.map { $0[0] as? Int64 }, damage.dropsTheTransfer ? [] : [1], damage.sql)
            let dropped = damage.dropsTheTransfer ? "transfer damaged" : "a part of transfer damaged"
            XCTAssertEqual(
                sink.recorded.filter { $0.contains(scope.hash16) },
                ["warn AmplifyS3Client: Transfer store \(scope.hash16) dropped \(dropped), which it could not read: an unreadable \(damage.column) value."],
                damage.sql
            )
        }
    }

    /// A column missing from `transfers` fails the load rather than dropping every row.
    ///
    /// - Given: a store holding a transfer, whose `last_error` column another connection drops
    /// - When:
    ///    - the store is loaded
    /// - Then:
    ///    - the load throws `S3Error.transfer` with the read text and logs the missing column, and the row is still in
    ///      the file
    ///
    func testAMissingColumnFailsTheLoadAndDropsNothing() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "missing-column-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self))
        try await store.upsert(.make("upload"))
        try rawConnection(store).execute("ALTER TABLE transfers DROP COLUMN last_error")

        await assertStoreFailure(
            "The transfer store's records could not be read.",
            "Transfers from earlier launches can't be resumed; new ones still run."
        ) {
            _ = try await store.load()
        }

        XCTAssertEqual(try rawConnection(store).scalar("SELECT count(*) FROM transfers") as? Int64, 1)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: Transfer store \(scope.hash16) could not read its records: no last_error column."]
        )
    }

    /// Damage that a statement finds after the open replaces the file: that call fails, and the next one writes to an
    /// empty store.
    ///
    /// - Given: a closed store's file holding a record, whose `transfers` table's root page is overwritten, so that the
    ///   store still opens
    /// - When:
    ///    - a store opens it and loads, or writes a new record; then it writes another record and loads
    /// - Then:
    ///    - the open is persistent; the load or the write throws `S3Error.transfer` with its own text and
    ///      `SQLITE_CORRUPT` underneath; the next write is taken and loads back, without the old record; the file passes
    ///      SQLite's integrity check; the warnings are the failure, then the replacement; and another store of the scope
    ///      still goes memory-only, since the lock file was kept
    ///
    func testDamageFoundAfterTheOpenReplacesTheFile() async throws {
        let sink = RecordingLogSink.shared
        for findsIt in ["load", "upsert"] {
            let scope = TransferScope(bucket: "damaged-later-\(UUID().uuidString.lowercased())", region: "us-east-1")
            let base = try makeTemporaryDirectory(for: self)
            let written = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
            try await written.upsert(.make("old"))
            let (pageSize, rootPage) = try { () throws -> (Int64?, Int64?) in
                let connection = try rawConnection(written)
                return (
                    try connection.scalar("PRAGMA page_size") as? Int64,
                    try connection.scalar("SELECT rootpage FROM sqlite_schema WHERE name = 'transfers'") as? Int64
                )
            }()
            await written.close()
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: written.location.storeFile.path + suffix)
            }
            try overwriteStorePage(XCTUnwrap(rootPage), of: written.location, pageSize: XCTUnwrap(pageSize))

            let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
            let mode = try await store.open()
            if findsIt == "load" {
                await assertStoreFailure(
                    "The transfer store's records could not be read.",
                    "Transfers from earlier launches can't be resumed; new ones still run.",
                    sqliteCode: SQLITE_CORRUPT
                ) {
                    _ = try await store.load()
                }
            } else {
                await assertStoreFailure(
                    "The transfer store could not save the transfer.",
                    "The transfer continues, but may not resume after the app restarts.",
                    sqliteCode: SQLITE_CORRUPT
                ) {
                    try await store.upsert(.make("new", created: 1))
                }
            }
            let taken = try await store.upsert(.make("after", created: 2))
            let loaded = try await store.load()
            let lines = sink.recorded.filter { $0.contains(scope.hash16) }
            let otherMode = try await SQLiteTransferStore(scope: scope, baseDirectory: base).open()

            XCTAssertEqual(mode, .persistent, findsIt)
            XCTAssertTrue(taken, findsIt)
            XCTAssertEqual(loaded.map(\.record.id), [TransferID("after")], findsIt)
            XCTAssertEqual(try rawConnection(store).scalar("PRAGMA integrity_check") as? String, "ok", findsIt)
            let failure = findsIt == "load" ? "could not read its records" : "could not save transfer new"
            XCTAssertEqual(
                lines,
                [
                    "warn AmplifyS3Client: Transfer store \(scope.hash16) \(failure): SQLite error 11.",
                    replacementLine(of: scope, "SQLite error 11")
                ],
                findsIt
            )
            XCTAssertEqual(otherMode, .memoryOnly, findsIt)
        }
    }

    /// A stored revision no write can follow, `Int64.max`, is unreadable: the load drops its row, and a delete fails
    /// rather than overflow.
    ///
    /// - Given: a store holding two transfers and a tombstone, of which another connection sets one transfer's
    ///   revision and the tombstone's to `Int64.max`
    /// - When:
    ///    - the store is loaded, and the tombstone's transfer is deleted again
    /// - Then:
    ///    - the load returns the other transfer and logs the unreadable revision; the delete throws `S3Error.transfer`
    ///      with the delete text, logs the revision, and leaves the tombstone as it was
    ///
    func testARevisionNoWriteCanFollowIsUnreadable() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "last-revision-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self))
        try await store.upsert(.make("last"))
        try await store.upsert(.make("kept", created: 1))
        try await store.upsert(.make("deleted", created: 2))
        try await store.delete(TransferID("deleted"))
        try rawConnection(store).execute("""
        UPDATE transfers SET revision = 9223372036854775807 WHERE id = 'last';
        UPDATE tombstones SET revision = 9223372036854775807 WHERE id = 'deleted';
        """)

        let loaded = try await store.load()
        await assertStoreFailure(
            "The transfer store could not delete the transfer.",
            "Its record stays in the store; the transfer itself is not affected."
        ) {
            try await store.delete(TransferID("deleted"))
        }

        XCTAssertEqual(loaded.map(\.record.id), [TransferID("kept")])
        XCTAssertEqual(try rawConnection(store).scalar("SELECT revision FROM tombstones WHERE id = 'deleted'") as? Int64, Int64.max)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [
                "warn AmplifyS3Client: Transfer store \(scope.hash16) dropped transfer last, which it could not read: an unreadable revision value.",
                "warn AmplifyS3Client: Transfer store \(scope.hash16) could not delete transfer deleted: an unreadable revision value."
            ]
        )
    }

    /// Every kind and state is stored as its own text, which never changes, and loads back as it was.
    ///
    /// - Given: a store holding an undelivered record of each kind in each state, the test's kinds and states being
    ///   every case the store knows, as the compiler checks them
    /// - When:
    ///    - the rows are read through another connection, and the store is loaded
    /// - Then:
    ///    - each row's `kind` and `status` are the texts the schema documents, and each record loads as it was written
    ///
    func testEveryKindAndStateIsStoredByItsName() async throws {
        let kinds: [(TransferKind, String)] = [(.uploadFile, "uploadFile"), (.uploadData, "uploadData"), (.downloadFile, "downloadFile")]
        let states: [(S3TransferState, String)] = [
            (.waiting, "waiting"),
            (.inProgress, "inProgress"),
            (.paused, "paused"),
            (.completed, "completed"),
            (.failed, "failed"),
            (.cancelled, "cancelled")
        ]
        XCTAssertEqual(kinds.map { $0.0 }, TransferKind.allCases)
        XCTAssertEqual(states.map { $0.0 }, StoredState.allCases.map(\.state))
        XCTAssertEqual(StoredState.allCases.map { StoredState($0.state) }, StoredState.allCases)
        let store = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
        var written: [TransferRecord] = []
        var texts: [[String?]] = []
        for (kind, kindText) in kinds {
            for (state, stateText) in states {
                let record = TransferRecord.make("\(kindText)-\(stateText)", kind: kind, state: state, created: Double(written.count))
                try await store.upsert(record)
                written.append(record)
                texts.append([kindText, stateText])
            }
        }

        let rows = try allRows(rawConnection(store), "SELECT kind, status FROM transfers ORDER BY created_at")
        let loaded = try await store.load()

        XCTAssertEqual(rows.map { $0.map { $0 as? String } }, texts)
        XCTAssertEqual(loaded.map(\.record), written)
    }

    /// A base directory that can't be created fails the open, and the log names no path.
    ///
    /// - Given: a store whose base directory's path is taken by a file
    /// - When:
    ///    - it opens
    /// - Then:
    ///    - the open throws `S3Error.transfer` saying the directory could not be created, and logs the store's hash and
    ///      Cocoa's error code, but no part of the path
    ///
    func testABaseDirectoryThatCantBeCreatedFailsTheOpen() async throws {
        let sink = RecordingLogSink.shared
        let parent = try makeTemporaryDirectory(for: self)
        let base = parent.appendingPathComponent("amplify-s3", isDirectory: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: base.path, contents: Data()))
        let scope = TransferScope(bucket: "no-directory-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base)

        await assertStoreFailure("The transfer store's directory could not be created.", notSaved, hiding: [parent.lastPathComponent]) {
            try await store.open()
        }

        let lines = sink.recorded.filter { $0.contains(scope.hash16) }
        XCTAssertEqual(
            lines,
            ["warn AmplifyS3Client: The transfer store's directory could not be created. Store \(scope.hash16), NSCocoaErrorDomain 516."]
        )
        XCTAssertFalse(lines.joined().contains(parent.lastPathComponent))
    }

    /// A lock file that can't be opened fails the open, before the store's file is made.
    ///
    /// - Given: a store whose lock file's path is taken by a directory
    /// - When:
    ///    - it opens
    /// - Then:
    ///    - the open throws `S3Error.transfer` saying the lock file could not be opened or locked, logs the store's hash
    ///      and the POSIX error's code, and creates no store file
    ///
    func testALockFileThatCantBeOpenedFailsTheOpen() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "no-lock-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self))
        try FileManager.default.createDirectory(at: store.location.lockFile, withIntermediateDirectories: false)

        await assertStoreFailure("The transfer store's lock file could not be opened or locked.", notSaved) {
            try await store.open()
        }

        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: The transfer store's lock file could not be opened or locked. Store \(scope.hash16), NSPOSIXErrorDomain 21."]
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.location.storeFile.path))
    }

    /// A store whose file system can't lock its lock file keeps its records in memory, says so once, and never makes
    /// the store's file.
    ///
    /// - Given: a store whose lock file is a named pipe, which `flock` refuses with `ENOTSUP`, as a volume without
    ///   locks refuses every file
    /// - When:
    ///    - it opens, writes and loads, and opens again
    /// - Then:
    ///    - both opens report `.memoryOnly`, the load returns the record, one warning gives the store's hash and the
    ///      POSIX code, and there is no store file
    ///
    func testAStoreThatCantBeLockedKeepsItsRecordsInMemory() async throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "no-flock-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self))
        XCTAssertEqual(mkfifo(store.location.lockFile.path, 0o600), 0)

        let mode = try await store.open()
        try await store.upsert(.make("upload"))
        let loaded = try await store.load()
        let modeLater = try await store.open()

        XCTAssertEqual([mode, modeLater], [.memoryOnly, .memoryOnly])
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("upload")])
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [
                "warn AmplifyS3Client: Transfer store \(scope.hash16) can't be locked on its file system (NSPOSIXErrorDomain 45), so it "
                    + "keeps its transfers in memory."
            ]
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.location.storeFile.path))
    }

    /// The store's own connection has the settings the store relies on, which another connection can't see.
    ///
    /// - Given: a store's file, opened
    /// - When:
    ///    - its connection's settings are read
    /// - Then:
    ///    - it is in WAL mode, with `synchronous = NORMAL`, foreign keys on and a 2 s busy timeout
    ///
    func testTheStoresConnectionHasItsSettings() throws {
        let location = TransferStoreLocation(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let file = try XCTUnwrap(SQLiteTransferFile.open(location, scope: .photos, home: testHome))
        defer { file.close() }

        XCTAssertEqual(try file.pragma("journal_mode") as? String, "wal")
        XCTAssertEqual(try file.pragma("synchronous") as? Int64, 1)
        XCTAssertEqual(try file.pragma("foreign_keys") as? Int64, 1)
        XCTAssertEqual(try file.pragma("busy_timeout") as? Int64, 2_000)
    }

    /// A store whose file system can't use WAL keeps the journal it has, syncs in full, and says so.
    ///
    /// - Given: a connection whose journal can't be WAL, as an in-memory database's can't
    /// - When:
    ///    - the store's journal is set up on it
    /// - Then:
    ///    - it keeps its `memory` journal with `synchronous = FULL`, and one warning gives the store's hash and the
    ///      journal it kept
    ///
    func testAStoreThatCantUseWALSyncsInFull() throws {
        _ = RecordingLogSink.shared
        let scope = TransferScope(bucket: "no-wal-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let connection = try Connection(.inMemory)

        try SQLiteTransferFile.configureJournal(connection, store: scope.hash16)

        XCTAssertEqual(try connection.scalar("PRAGMA journal_mode") as? String, "memory")
        XCTAssertEqual(try connection.scalar("PRAGMA synchronous") as? Int64, 2)
        XCTAssertEqual(
            loggedLines(containing: scope.hash16),
            ["warn AmplifyS3Client: Transfer store \(scope.hash16) can't use WAL, so it keeps its memory journal with synchronous = FULL."]
        )
    }
}
