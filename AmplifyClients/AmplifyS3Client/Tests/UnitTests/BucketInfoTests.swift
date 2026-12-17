//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
@preconcurrency import SQLite
import XCTest

final class BucketInfoTests: XCTestCase {

    // MARK: - The store

    /// A store answers with the bucket and region of its `meta` row, and the lookup creates no file and changes no
    /// store data or attribute.
    ///
    /// - Given: a bucket's store, written and closed as a coordinator closes it, whose directory and files are not
    ///   excluded from backup, and no client or transfer of the bucket in the process
    /// - When:
    ///    - the bucket's session identifier is looked up
    /// - Then:
    ///    - it gives the bucket and region, and builds no coordinator; the directory holds the same files, with the same
    ///      attributes and, apart from the `-shm`, the same bytes; nothing is logged for the store
    ///
    func testAStoreAnswersWithItsBucketAndRegion() async throws {
        let sink = RecordingLogSink.shared
        let registry = CoordinatorRegistry()
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        _ = try await writeStore(scope, in: base)
        let urls = try [base] + FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        for var url in urls {
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try url.setResourceValues(values)
        }
        let before = try DirectorySnapshot(base)

        let info = await lookUp(scope.sessionIdentifier, in: base, registry: registry)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertEqual(registry.coordinatorCount, 0)
        XCTAssertEqual(try DirectorySnapshot(base), before)
        XCTAssertEqual(before.isExcludedFromBackup, false)
        XCTAssertTrue(before.entries.allSatisfy { $0.isExcludedFromBackup == false }, "\(before)")
        XCTAssertTrue(sink.recorded.filter { $0.contains(scope.hash16) }.isEmpty)
    }

    /// An identifier that isn't this client's prefix followed by exactly 16 lowercase hex characters answers `nil`,
    /// before any path is made from it.
    ///
    /// - Given: a base directory holding the store of `my-photos` in `us-east-1`, and a directory beside it holding the
    ///   same store, which `<base>/awss3transfer_x/../../outside/awss3transfer_<hash>.db` reaches
    /// - When:
    ///    - identifiers are looked up: V2's; another prefix, or the prefix without its dot, before the store's hash; the
    ///      prefix with a `-` for its last dot, or with a capital `S`, before the hash, each as long as the store's own
    ///      identifier; the hash a character short or long, in uppercase, with a letter past `f`, in fullwidth digits and
    ///      letters, with a combining mark, followed by `/` or a NUL; `../` in a 16-character hash, and the path that
    ///      reaches the store outside; the prefix alone; an empty identifier; and one with a space before the prefix
    /// - Then:
    ///    - each answers `nil` and logs nothing, and the base directory is unchanged; the store's own identifier answers
    ///
    func testForeignIdentifiersAnswerNilBeforeAnyPathIsMade() async throws {
        let sink = RecordingLogSink.shared
        let root = try makeTemporaryDirectory(for: self)
        let base = root.appendingPathComponent("base", isDirectory: true)
        _ = try await writeStore(.photos, in: base)
        _ = try await writeStore(.photos, in: root.appendingPathComponent("outside", isDirectory: true))
        try FileManager.default.createDirectory(at: base.appendingPathComponent("awss3transfer_x"), withIntermediateDirectories: false)
        let prefix = "com.amazonaws.amplify.storage."
        let hash = TransferScope.photos.hash16
        XCTAssertEqual(hash, "7854079d79d63ca3")
        // Each ASCII character's fullwidth form, which `Character.isHexDigit` accepts.
        let fullwidth = String(String.UnicodeScalarView(hash.unicodeScalars.compactMap { Unicode.Scalar($0.value + 0xfee0) }))
        // As long as the store's own identifier, so only the prefix comparison rejects them.
        let sameLength = ["com.amazonaws.amplify.storage-\(hash)", "com.amazonaws.amplify.Storage.\(hash)"]
        XCTAssertEqual(sameLength.map(\.utf8.count), [46, 46])
        XCTAssertEqual((prefix + hash).utf8.count, 46)
        let identifiers = sameLength + [
            "com.amazon.aws.default.identifier.my-photos",
            "com.example.app.uploads.\(hash)",
            "com.amazonaws.amplify.storage\(hash)",
            prefix + String(hash.dropLast()),
            prefix + hash + "0",
            prefix + hash.uppercased(),
            prefix + "7854079d79d63cag",
            prefix + fullwidth,
            prefix + hash + "\u{301}",
            prefix + hash + "/",
            prefix + hash + "\u{0}",
            prefix + "../" + hash.dropFirst(3),
            prefix + "x/../../outside/awss3transfer_\(hash)",
            prefix,
            "",
            " " + prefix + hash
        ]
        let before = try DirectorySnapshot(base)
        // The lookup's lines, and any that would echo an identifier or what it names.
        let watched = identifiers.filter { !$0.isEmpty } + ["of a background session", "my-photos", "outside"]
        func watchedLines() -> [String] {
            sink.recorded.filter { line in watched.contains { line.contains($0) } }
        }
        let linesBefore = watchedLines()

        for identifier in identifiers {
            let info = await lookUp(identifier, in: base)
            XCTAssertNil(info, identifier.debugDescription)
        }

        XCTAssertEqual(try DirectorySnapshot(base), before)
        XCTAssertEqual(watchedLines(), linesBefore)
        let own = await lookUp(prefix + hash, in: base)
        XCTAssertEqual(own, S3BucketInfo(bucketName: "my-photos", region: "us-east-1"))
    }

    /// A store that doesn't exist answers `nil`, and the lookup creates nothing, not even the base directory.
    ///
    /// - Given: an empty base directory, and one that doesn't exist
    /// - When:
    ///    - a bucket that has no client, transfer or store is looked up in each
    /// - Then:
    ///    - each answers `nil` and logs, at debug, that the store doesn't exist, naming only the hash; the empty
    ///      directory stays empty, and the other isn't created
    ///
    func testAMissingStoreAnswersNilAndCreatesNothing() async throws {
        let sink = RecordingLogSink.shared
        let empty = try makeTemporaryDirectory(for: self)
        let missing = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let scope = uniqueScope()

        let fromEmpty = await lookUp(scope.sessionIdentifier, in: empty)
        let fromMissing = await lookUp(scope.sessionIdentifier, in: missing)

        XCTAssertNil(fromEmpty)
        XCTAssertNil(fromMissing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        let line = "debug AmplifyS3Client: Transfer store \(scope.hash16) of a background session doesn't exist, and no client or "
            + "transfer in this process has its bucket."
        XCTAssertEqual(sink.recorded.filter { $0.contains(scope.hash16) }, [line, line])
    }

    /// A store that another store holds open, with its lock, its connection and its WAL, still answers, and stays its
    /// holder's.
    ///
    /// - Given: a store open in this process, which holds its lock file and has written a record in WAL mode
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - it answers; the store still holds its lock, and writes and loads its records afterwards
    ///
    func testAStoreAnotherHolderHasOpenStillAnswers() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("before"))
        let path = store.location.storeFile.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-shm"))

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertNil(try TransferStoreLock.acquire(at: store.location.lockFile))
        try await store.upsert(.make("after", created: 1))
        let loaded = try await store.load()
        XCTAssertEqual(loaded.map(\.record.id), [TransferID("before"), TransferID("after")])
        await store.close()
    }

    /// The lookup leaves the locks this process holds on a store's file as they were, though it reads the file's header
    /// through a descriptor of its own. Closing a descriptor of a file drops every classic POSIX lock the process holds
    /// on it, but the system SQLite's locks are not lost when another descriptor closes.
    ///
    /// - Given: a store open in this process, whose connection holds SQLite's shared lock on the store's file, as a
    ///   connection to a store in WAL mode does while it is open
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - it answers, and the shared lock is still held, as another process would see it, until the store closes
    ///
    func testTheLookupKeepsThisProcesssLocksOnTheStore() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("upload"))
        // Open until the store is closed, so its own close can't change what the test sees.
        let probe = open(store.location.storeFile.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(probe, 0)
        XCTAssertTrue(try isLockedForReading(probe))

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertTrue(try isLockedForReading(probe))
        await store.close()
        XCTAssertFalse(try isLockedForReading(probe))
        close(probe)
    }

    /// A lock file that another holder has locked doesn't stop the lookup, which never takes it.
    ///
    /// - Given: a closed store whose lock file another holder has locked with `flock`
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - it answers, and the other holder still has the lock
    ///
    func testALockFileAnotherHolderHasLockedDoesNotStopTheLookup() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let location = try await writeStore(scope, in: base)
        let lock = try XCTUnwrap(TransferStoreLock.acquire(at: location.lockFile))

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertNil(try TransferStoreLock.acquire(at: location.lockFile))
        lock.release()
    }

    /// A live writer's open write transaction doesn't stop the lookup, which reads what is committed.
    ///
    /// - Given: a store open in WAL mode, and another connection with a write transaction open that changes the
    ///   `meta` row's bucket
    /// - When:
    ///    - the bucket is looked up
    /// - Then:
    ///    - it answers with the committed bucket
    ///
    func testALiveWritersOpenTransactionDoesNotStopTheLookup() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("upload"))
        let writer = try rawConnection(store)
        try writer.execute("BEGIN IMMEDIATE")
        try writer.run("UPDATE meta SET bucket = ? WHERE id = 1", "another-\(scope.bucket)")

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        try writer.execute("ROLLBACK")
        await store.close()
    }

    /// The lookup reads a live writer's commits from its WAL, not only the file.
    ///
    /// - Given: a store open in WAL mode, whose `meta` row another connection then changes to another bucket, in a
    ///   commit that is still only in the WAL, as an immutable read of the file shows
    /// - When:
    ///    - the first bucket is looked up
    /// - Then:
    ///    - it answers `nil`, logging that the store is another bucket's, without either bucket or a path
    ///
    func testTheLookupReadsWhatALiveWriterCommittedToTheWAL() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("upload"))
        let other = "another-\(scope.bucket)"
        try rawConnection(store).run("UPDATE meta SET bucket = ? WHERE id = 1", other)
        let fileOnly = try Connection(.uri(URL(fileURLWithPath: store.location.storeFile.path).absoluteString + "?immutable=1"), readonly: true)
        XCTAssertEqual(try fileOnly.scalar("SELECT bucket FROM meta WHERE id = 1") as? String, scope.bucket)

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertNil(info)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [
                "warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: it is another bucket's, "
                    + "region's or cacheIdentifier's store."
            ]
        )
        XCTAssertFalse(sink.recorded.contains { $0.contains(other) })
        await store.close()
    }

    /// A store in WAL mode without both of its WAL files is read from its file alone, which creates neither.
    ///
    /// - Given: a closed store in WAL mode whose `-wal` and `-shm` were deleted, as an SQLite with persistent WAL off
    ///   leaves a store it closes cleanly (macOS 26's keeps an empty `-wal` and the `-shm`, so its closed stores are read
    ///   through the WAL); one with only an empty `-wal`; and one with only an empty `-shm`
    /// - When:
    ///    - each bucket is looked up
    /// - Then:
    ///    - each answers, and its directory is unchanged: no `-wal` or `-shm` is created
    ///
    func testAWALStoreWithoutBothWALFilesAnswersAndCreatesNeither() async throws {
        for kept in [[], ["-wal"], ["-shm"]] {
            let base = try makeTemporaryDirectory(for: self)
            let scope = uniqueScope()
            let path = try await writeStore(scope, in: base).storeFile.path
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: path + suffix)
            }
            for suffix in kept {
                XCTAssertTrue(FileManager.default.createFile(atPath: path + suffix, contents: Data()))
            }
            XCTAssertEqual(try readVersion(of: path), 2)
            let before = try DirectorySnapshot(base)

            let info = await lookUp(scope.sessionIdentifier, in: base)

            XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region), "\(kept)")
            XCTAssertEqual(try DirectorySnapshot(base), before, "\(kept)")
        }
    }

    /// A store not in WAL mode is read with SQLite's locks: locked against reading past the lookup's wait, it can't be
    /// read now, and answers once the lock is gone.
    ///
    /// - Given: a store migrated and given its `meta` row but not yet in WAL mode, as a coordinator's first open leaves
    ///   it until it turns WAL on, whose connection then opens an exclusive transaction
    /// - When:
    ///    - the bucket is looked up while the transaction is open, and again after it commits
    /// - Then:
    ///    - the first answers `nil`, logging SQLite's busy code; the second answers; neither creates a `-wal` or `-shm`
    ///
    func testAStoreNotInWALModeIsReadWithSQLitesLocks() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let path = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile.path
        let writer = try Connection(path)
        try TransferStoreSchema.migrate(writer)
        try TransferStoreSchema.checkMeta(writer, scope: scope, version: Int64(TransferStoreSchema.migrations.count))
        XCTAssertEqual(try readVersion(of: path), 1)
        try writer.execute("BEGIN EXCLUSIVE")

        let locked = await lookUp(scope.sessionIdentifier, in: base)
        try writer.execute("COMMIT")
        let unlocked = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertNil(locked)
        XCTAssertEqual(unlocked, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: SQLite error 5."]
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-shm"))
    }

    /// A store in WAL mode that a connection in exclusive locking mode holds is locked against reading: it can't be
    /// read now, and answers once that connection closes.
    ///
    /// - Given: a store in WAL mode with its `-wal` and `-shm`, as an app killed while the store was open leaves it,
    ///   which a connection in exclusive locking mode then reads, so that it keeps every other connection out
    /// - When:
    ///    - the bucket is looked up while that connection is open, and again after it closes
    /// - Then:
    ///    - the first answers `nil` after waiting out the lookup's tenth of a second, and well under a second, as the
    ///      public doc promises, logging SQLite's busy code; the second answers
    ///
    func testAWALStoreLockedAgainstReadingAnswersOnceTheLockIsGone() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let path = try await writeStoreLeftOpen(scope, in: base).storeFile.path
        XCTAssertEqual(try readVersion(of: path), 2)
        var holder: Connection? = try Connection(path)
        try holder?.execute("PRAGMA locking_mode = EXCLUSIVE")
        XCTAssertEqual(try holder?.scalar("SELECT count(*) FROM meta") as? Int64, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-shm"))

        let start = DispatchTime.now().uptimeNanoseconds
        let locked = await lookUp(scope.sessionIdentifier, in: base)
        let waited = DispatchTime.now().uptimeNanoseconds - start
        holder = nil
        let unlocked = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertNil(locked)
        XCTAssertGreaterThanOrEqual(waited, 100_000_000)
        // Far above 0.1 s, for a loaded machine, and below the store connection's 2 s.
        XCTAssertLessThan(waited, 1_000_000_000)
        XCTAssertEqual(unlocked, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: SQLite error 5."]
        )
    }

    /// A `handleBackgroundEvents(identifier:)` call's lookup waits out another connection's lock on the store for as
    /// long as a coordinator's store does, past `bucketInfo`'s tenth of a second, as a rebuild of a long WAL's index
    /// on a slow device may need.
    ///
    /// - Given: a store in WAL mode with its `-wal` and `-shm`, as an app killed while the store was open leaves it,
    ///   which a connection in exclusive locking mode, on a thread of its own, reads, so that it keeps every other
    ///   connection out, and closes 0.3 s later
    /// - When:
    ///    - the bucket is looked up as a `handleBackgroundEvents(identifier:)` call looks it up, while that connection
    ///      is open
    /// - Then:
    ///    - it answers with the scope once the connection has closed, after more than the tenth of a second, and
    ///      nothing is logged for the store
    ///
    func testABackgroundEventsLookupWaitsOutALockAsAStoreDoes() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let path = try await writeStoreLeftOpen(scope, in: base).storeFile.path
        let held = Locked(false)
        // A thread, not a task: under the test plan's strict pool, tasks would run one after another.
        Thread {
            guard let holder = try? Connection(path), (try? holder.execute("PRAGMA locking_mode = EXCLUSIVE")) != nil,
                  (try? holder.scalar("SELECT count(*) FROM meta")) != nil else {
                return
            }
            held.update { $0 = true }
            Thread.sleep(forTimeInterval: 0.3)
            withExtendedLifetime(holder) {}
        }.start()
        let holding = await waitUntil { held.value }
        XCTAssertTrue(holding)

        let start = DispatchTime.now().uptimeNanoseconds
        let found = await TransferStoreLookup.backgroundEventsScope(
            forBackgroundSessionIdentifier: scope.sessionIdentifier,
            dependencies: .test(baseDirectory: base)
        )
        let waited = DispatchTime.now().uptimeNanoseconds - start

        XCTAssertEqual(found, scope)
        XCTAssertGreaterThan(waited, 150_000_000)
        XCTAssertLessThan(waited, UInt64(TransferStoreLookup.backgroundEventsBusyTimeout * 1_000_000_000))
        XCTAssertEqual(sink.recorded.filter { $0.contains(scope.hash16) }, [])
    }

    /// A store that turns WAL on after the lookup chose to read it with SQLite's locks still answers. SQLite then reads
    /// it through WAL files it doesn't have yet, which fails, so the store is read once more, as it is then.
    ///
    /// - Given: a store migrated and given its `meta` row but not yet in WAL mode, as a coordinator's first open leaves
    ///   it until it turns WAL on
    /// - When:
    ///    - its scope is read, and once the lookup has chosen how to read it, the coordinator's connection turns WAL
    ///      on, which leaves the store with neither WAL file until that connection's next transaction
    /// - Then:
    ///    - it answers, and nothing is logged for the store
    ///
    func testAStoreThatTurnsWALOnAsItIsReadAnswers() throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let file = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile
        let writer = try Connection(file.path)
        try TransferStoreSchema.migrate(writer)
        try TransferStoreSchema.checkMeta(writer, scope: scope, version: Int64(TransferStoreSchema.migrations.count))
        XCTAssertEqual(try readVersion(of: file.path), 1)

        let read = TransferStoreLookup.readScope(of: file, hash16: scope.hash16) {
            do {
                try writer.execute("PRAGMA journal_mode = WAL")
            } catch {
                XCTFail("\(error)")
            }
        }

        XCTAssertEqual(read, scope)
        XCTAssertEqual(try readVersion(of: file.path), 2)
        XCTAssertTrue(sink.recorded.filter { $0.contains(scope.hash16) }.isEmpty)
    }

    /// A WAL store whose WAL files come back after the lookup chose to read its file alone still answers: once that
    /// read fails, the store is read once more, through the WAL, as a coordinator that opens it meanwhile leaves it.
    ///
    /// - Given: a store left by an app killed with commits still in the WAL, one of them to the store's first page,
    ///   whose first page is then overwritten after its header in the file, and whose WAL files are moved aside
    /// - When:
    ///    - its scope is read, and once the lookup has chosen to read the file alone, the WAL files are moved back
    /// - Then:
    ///    - it answers, from the WAL's copy of the first page, and nothing is logged for the store
    ///
    func testAWALStoreWhoseWALFilesComeBackAsItIsReadAnswers() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let source = try SQLiteTransferStore(scope: scope, baseDirectory: makeTemporaryDirectory(for: self), homeDirectory: testHome)
        try await source.upsert(.make("upload"))
        // A change to the first page, which stays in the WAL while the store is open.
        try rawConnection(source).execute("PRAGMA application_id = 1")
        let pageSize = try XCTUnwrap(rawConnection(source).scalar("PRAGMA page_size") as? Int64)
        let file = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(atPath: source.location.storeFile.path + suffix, toPath: file.path + suffix)
        }
        await source.close()
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: 100)
        try handle.write(contentsOf: Data(repeating: 0xa5, count: Int(pageSize) - 100))
        try handle.close()
        for suffix in ["-wal", "-shm"] {
            try FileManager.default.moveItem(atPath: file.path + suffix, toPath: file.path + suffix + ".aside")
        }

        let read = TransferStoreLookup.readScope(of: file, hash16: scope.hash16) {
            do {
                for suffix in ["-wal", "-shm"] {
                    try FileManager.default.moveItem(atPath: file.path + suffix + ".aside", toPath: file.path + suffix)
                }
            } catch {
                XCTFail("\(error)")
            }
        }

        XCTAssertEqual(read, scope)
        XCTAssertTrue(sink.recorded.filter { $0.contains(scope.hash16) }.isEmpty)
    }

    /// Reads that overlap on a store no connection has open all answer, though the first of them to open it rebuilds
    /// its WAL index meanwhile.
    ///
    /// - Given: a store in WAL mode with its `-wal` and `-shm`, as an app killed while the store was open leaves it,
    ///   which no connection has open
    /// - When:
    ///    - eight threads read the store's scope at once, from a start time they share, in each of 20 rounds
    /// - Then:
    ///    - every read answers with the store's scope
    ///
    func testOverlappingReadsOfAStoreNoConnectionHasOpenAllAnswer() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let file = try await writeStoreLeftOpen(scope, in: base).storeFile
        let hash16 = scope.hash16

        for round in 0 ..< 20 {
            let answered = Counter()
            let start = DispatchTime.now().uptimeNanoseconds + 200_000
            // Threads, not tasks: under the test plan's strict pool, tasks would run one after another.
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                while DispatchTime.now().uptimeNanoseconds < start {}
                if TransferStoreLookup.readScope(of: file, hash16: hash16) == scope {
                    answered.increment()
                }
            }
            XCTAssertEqual(answered.value, 8, "round \(round): \(sink.recorded.filter { $0.contains(hash16) })")
        }
    }

    /// A store whose file was renamed from another bucket's store answers `nil`, since its `meta` row names a scope with
    /// another hash.
    ///
    /// - Given: the store of a second bucket, closed, its files renamed to the names of the first bucket's store
    /// - When:
    ///    - the first bucket is looked up, and then the second
    /// - Then:
    ///    - both answer `nil`: the first logs that the store is another bucket's, the second that its store doesn't
    ///      exist; no line names either bucket
    ///
    func testARenamedStoreAnswersNil() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope("photos")
        let other = uniqueScope("videos")
        let otherFile = try await writeStore(other, in: base).storeFile.path
        let file = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile.path
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: otherFile + suffix) {
            try FileManager.default.moveItem(atPath: otherFile + suffix, toPath: file + suffix)
        }

        let info = await lookUp(scope.sessionIdentifier, in: base)
        let otherInfo = await lookUp(other.sessionIdentifier, in: base)

        XCTAssertNil(info)
        XCTAssertNil(otherInfo)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [
                "warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: it is another bucket's, "
                    + "region's or cacheIdentifier's store."
            ]
        )
        XCTAssertEqual(sink.recorded.count(where: { $0.contains(other.hash16) }), 1)
        XCTAssertFalse(sink.recorded.contains { $0.contains(scope.bucket) || $0.contains(other.bucket) })
    }

    /// A damaged file, or one that isn't a store of this version, answers `nil`, and logs why without a path.
    ///
    /// - Given: in turn, where a bucket's store goes: a file of text; a database at version 1 with no `meta` table; a
    ///   store set back to version 0; a store whose `meta` row's bucket isn't text; one whose region isn't; and a
    ///   closed store, without its WAL files, whose first page is overwritten after its header
    /// - When:
    ///    - the bucket is looked up
    /// - Then:
    ///    - each answers `nil`, and logs one warning: not a store for the first and the third, SQLite's error for the
    ///      second and the last, and the unreadable column for the fourth and the fifth
    ///
    func testADamagedOrForeignFileAnswersNil() async throws {
        let sink = RecordingLogSink.shared
        let notAStore = "its file is damaged, or is not a transfer store"
        let damages: [(name: String, reason: String, make: (TransferScope, URL) async throws -> Void)] = [
            ("text", notAStore, { scope, base in
                let file = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile
                try Data(String(repeating: "This is not a database. ", count: 200).utf8).write(to: file)
            }),
            ("no meta table", "SQLite error 1", { scope, base in
                let file = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile
                try Connection(file.path).execute("CREATE TABLE notes (text TEXT); PRAGMA user_version = 1;")
            }),
            ("version 0", notAStore, { scope, base in
                let file = try await self.writeStore(scope, in: base).storeFile
                try Connection(file.path).execute("PRAGMA user_version = 0")
            }),
            ("a bucket that isn't text", "an unreadable bucket value", { scope, base in
                let file = try await self.writeStore(scope, in: base).storeFile
                try Connection(file.path).execute("UPDATE meta SET bucket = X'00' WHERE id = 1")
            }),
            ("a region that isn't text", "an unreadable region value", { scope, base in
                let file = try await self.writeStore(scope, in: base).storeFile
                try Connection(file.path).execute("UPDATE meta SET region = X'00' WHERE id = 1")
            }),
            ("a damaged schema", "SQLite error 11", { scope, base in
                let file = try await self.writeStore(scope, in: base).storeFile
                let pageSize = try XCTUnwrap(Connection(file.path).scalar("PRAGMA page_size") as? Int64)
                for suffix in ["-wal", "-shm"] {
                    try? FileManager.default.removeItem(atPath: file.path + suffix)
                }
                let handle = try FileHandle(forWritingTo: file)
                try handle.seek(toOffset: 100)
                try handle.write(contentsOf: Data(repeating: 0xa5, count: Int(pageSize) - 100))
                try handle.close()
            })
        ]
        for damage in damages {
            let base = try makeTemporaryDirectory(for: self)
            let scope = uniqueScope()
            try await damage.make(scope, base)

            let info = await lookUp(scope.sessionIdentifier, in: base)

            XCTAssertNil(info, damage.name)
            let lines = sink.recorded.filter { $0.contains(scope.hash16) }
            XCTAssertEqual(
                lines,
                ["warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: \(damage.reason)."],
                damage.name
            )
            XCTAssertFalse(lines.joined().contains(base.lastPathComponent), damage.name)
        }
    }

    /// A store that a coordinator hasn't finished creating answers `nil`, logged at debug as not created yet rather
    /// than as damaged, since it holds no transfer.
    ///
    /// - Given: in turn, where a bucket's store goes: an empty file, as a coordinator's first open leaves it until the
    ///   store's migration commits; and a store migrated to version 1 whose `meta` table has no row, as it is until the
    ///   coordinator's first `meta` write commits, or after a crash between the two
    /// - When:
    ///    - the bucket is looked up
    /// - Then:
    ///    - each answers `nil`, and logs at debug that the store isn't created yet, naming only the hash
    ///
    func testAStoreThatIsNotCreatedYetAnswersNil() async throws {
        let sink = RecordingLogSink.shared
        let stores: [(name: String, make: (URL) throws -> Void)] = [
            ("empty", { file in try Data().write(to: file) }),
            ("no meta row", { file in try TransferStoreSchema.migrate(Connection(file.path)) })
        ]
        for store in stores {
            let base = try makeTemporaryDirectory(for: self)
            let scope = uniqueScope()
            try store.make(TransferStoreLocation(scope: scope, baseDirectory: base).storeFile)

            let info = await lookUp(scope.sessionIdentifier, in: base)

            XCTAssertNil(info, store.name)
            let line = "debug AmplifyS3Client: Transfer store \(scope.hash16) of a background session isn't created yet, and no "
                + "client or transfer in this process has its bucket."
            XCTAssertEqual(sink.recorded.filter { $0.contains(scope.hash16) }, [line], store.name)
        }
    }

    /// A store file the process may not open answers `nil`, and logs the system's error without a path, as a store
    /// that data protection keeps closed until the device's first unlock does.
    ///
    /// - Given: a closed store whose file no one may read, which stands in for data protection, since macOS and the
    ///   simulators don't apply it
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - it answers `nil`, and logs one warning with the error's domain and code only, which names neither the
    ///      bucket nor the base directory
    ///
    func testAStoreFileThatCantBeOpenedAnswersNil() async throws {
        try XCTSkipIf(getuid() == 0, "The superuser opens a file whatever its permissions.")
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let path = try await writeStore(scope, in: base).storeFile.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertNil(info)
        let lines = sink.recorded.filter { $0.contains(scope.hash16) }
        let start = "warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: NSCocoaErrorDomain "
        XCTAssertEqual(lines.count, 1, "\(lines)")
        let code = lines.first.flatMap { $0.hasPrefix(start) && $0.hasSuffix(".") ? Int($0.dropFirst(start.count).dropLast()) : nil }
        XCTAssertNotNil(code, "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(scope.bucket) || $0.contains(base.lastPathComponent) }, "\(lines)")
    }

    /// A store that a newer version wrote answers `nil`, though its `meta` row is still readable, and is left as it was.
    ///
    /// - Given: a closed store whose `user_version` is 2, one past this version's
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - it answers `nil`, and logs that a newer version wrote it; the store is still at version 2, and its `meta`
    ///      row still names the bucket
    ///
    func testAStoreANewerVersionWroteAnswersNil() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        let path = try await writeStore(scope, in: base).storeFile.path
        try Connection(path).execute("PRAGMA user_version = 2")

        let info = await lookUp(scope.sessionIdentifier, in: base)

        XCTAssertNil(info)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: a newer version of AmplifyS3Client wrote it."]
        )
        let connection = try Connection(path)
        XCTAssertEqual(try TransferStoreSchema.userVersion(of: connection), 2)
        XCTAssertEqual(try connection.scalar("SELECT bucket FROM meta WHERE id = 1") as? String, scope.bucket)
    }

    /// A base directory whose path has characters an SQLite URI escapes is read, through the WAL and from the file.
    ///
    /// - Given: a base directory named with a space, `?`, `#`, `%25` and a non-ASCII letter, holding a store open in
    ///   WAL mode and a closed one without its WAL files
    /// - When:
    ///    - both buckets are looked up
    /// - Then:
    ///    - both answer, and the directory holds the same files, with the same bytes apart from the `-shm`'s
    ///
    func testABaseDirectoryWhosePathNeedsEscapingIsRead() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("Application Support?#%25 \u{E9}", isDirectory: true)
        let open = uniqueScope("open")
        let closed = uniqueScope("closed")
        let store = SQLiteTransferStore(scope: open, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("upload"))
        let closedPath = try await writeStore(closed, in: base).storeFile.path
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: closedPath + suffix)
        }
        let before = try DirectorySnapshot(base)

        let openInfo = await lookUp(open.sessionIdentifier, in: base)
        let closedInfo = await lookUp(closed.sessionIdentifier, in: base)

        XCTAssertEqual(openInfo, S3BucketInfo(bucketName: open.bucket, region: open.region))
        XCTAssertEqual(closedInfo, S3BucketInfo(bucketName: closed.bucket, region: closed.region))
        XCTAssertEqual(try DirectorySnapshot(base), before)
        await store.close()
    }

    /// With no base directory, as the live dependencies have, the lookup reads the store where a coordinator keeps it.
    ///
    /// - Given: the live dependencies, which name no base directory, and a bucket of the test's own
    /// - When:
    ///    - the lookup makes the location of the bucket's store, and a coordinator's environment built from the same
    ///      dependencies makes the bucket's store and staging directory
    /// - Then:
    ///    - the lookup's location is the store's, in `TransferStoreLocation.defaultBaseDirectory`, which also holds the
    ///      staging directory; nothing is created there
    ///
    func testWithNoBaseDirectoryTheLookupReadsWhereACoordinatorKeepsTheStore() throws {
        let dependencies = ClientDependencies.live
        XCTAssertNil(dependencies.baseDirectory)
        let scope = uniqueScope()
        let environment = CoordinatorEnvironment(dependencies)
        let store = try XCTUnwrap(environment.makeStore(scope) as? SQLiteTransferStore)

        let location = TransferStoreLookup.storeLocation(of: TransferScope.Hash16(of: scope), dependencies: dependencies)

        XCTAssertEqual(location, store.location)
        XCTAssertEqual(location, TransferStoreLocation(scope: scope, baseDirectory: TransferStoreLocation.defaultBaseDirectory))
        XCTAssertEqual(environment.stagingDirectory(scope).url.deletingLastPathComponent().path, location.directory.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.storeFile.path))
    }

    // MARK: - The registry

    /// A scope with a coordinator in the process answers with no store, and the lookup takes no lease.
    ///
    /// - Given: a coordinator leased for a bucket that no client is registered for, and a base directory that doesn't
    ///   exist
    /// - When:
    ///    - the bucket is looked up
    /// - Then:
    ///    - it answers; the coordinator still has its one lease, at the generation it was built with, so no lease came
    ///      and went, and the base directory still doesn't exist
    ///
    func testALiveCoordinatorAnswersWithNoStore() async throws {
        let harness = CoordinatorHarness()
        let registry = harness.registry
        let scope = uniqueScope()
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let environment = harness.environment
        let lease = registry.lease(scope) { predecessor in
            TransferCoordinator(scope: scope, environment: environment, predecessor: predecessor, registry: registry)
        }
        XCTAssertTrue(registry.contexts(for: scope).isEmpty)

        let info = await lookUp(scope.sessionIdentifier, in: base, registry: registry)

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertEqual(registry.state(of: scope)?.leaseCount, 1)
        XCTAssertEqual(registry.state(of: scope)?.generation, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
        lease.release()
    }

    /// A client registered for a bucket answers for it with no store, before its store is read, and the lookup builds
    /// no coordinator.
    ///
    /// - Given: a client whose default bucket is one bucket and whose `buckets` name a second, which has never leased
    ///   either, and a damaged file where the first bucket's store goes
    /// - When:
    ///    - both buckets are looked up
    /// - Then:
    ///    - both answer, with nothing logged for either; the registry has no coordinator, and the damaged file is as it
    ///      was
    ///
    func testARegisteredClientAnswersWithNoStore() async throws {
        let sink = RecordingLogSink.shared
        let registry = CoordinatorRegistry()
        let base = try makeTemporaryDirectory(for: self)
        let photos = uniqueScope("photos")
        let videos = uniqueScope("videos", region: "eu-west-1")
        let configuration = AmplifyS3ClientConfiguration(
            region: photos.region,
            bucket: photos.bucket,
            buckets: ["videos": S3BucketInfo(bucketName: videos.bucket, region: videos.region)]
        )
        let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(registry: registry, baseDirectory: base))
        let damaged = Data("This is not a database.".utf8)
        try damaged.write(to: TransferStoreLocation(scope: photos, baseDirectory: base).storeFile)

        let photosInfo = await lookUp(photos.sessionIdentifier, in: base, registry: registry)
        let videosInfo = await lookUp(videos.sessionIdentifier, in: base, registry: registry)

        XCTAssertEqual(photosInfo, S3BucketInfo(bucketName: photos.bucket, region: photos.region))
        XCTAssertEqual(videosInfo, S3BucketInfo(bucketName: videos.bucket, region: videos.region))
        XCTAssertTrue(sink.recorded.filter { $0.contains(photos.hash16) || $0.contains(videos.hash16) }.isEmpty)
        XCTAssertEqual(registry.coordinatorCount, 0)
        XCTAssertEqual(try Data(contentsOf: TransferStoreLocation(scope: photos, baseDirectory: base).storeFile), damaged)
        withExtendedLifetime(client) {}
    }

    /// A client registered for a bucket while the lookup reads the bucket's store, which can't answer yet, answers:
    /// the registry is asked again before the lookup gives up.
    ///
    /// - Given: a bucket that no client or coordinator in the registry has, and an empty file where its store goes, as
    ///   a coordinator leaves it as it starts creating the store
    /// - When:
    ///    - the bucket is looked up, and a client's context is registered for it once the lookup has asked the registry
    ///      and is reading the file
    /// - Then:
    ///    - it answers with the bucket, and nothing is logged for it
    ///
    func testAClientRegisteredWhileTheStoreIsReadAnswers() async throws {
        let sink = RecordingLogSink.shared
        let registry = CoordinatorRegistry()
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        try Data().write(to: TransferStoreLocation(scope: scope, baseDirectory: base).storeFile)
        let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))

        let found = await TransferStoreLookup.scope(
            forBackgroundSessionIdentifier: scope.sessionIdentifier,
            dependencies: .test(registry: registry, baseDirectory: base)
        ) {
            registry.register(client.core.context, for: [scope])
        }

        XCTAssertEqual(found, scope)
        XCTAssertTrue(sink.recorded.filter { $0.contains(scope.hash16) }.isEmpty)
        withExtendedLifetime(client) {}
    }

    /// A released client's registration no longer answers, though the registry still holds it.
    ///
    /// - Given: a client of a bucket that has been released, whose registration the registry hasn't forgotten yet, and
    ///   no store
    /// - When:
    ///    - the bucket is looked up
    /// - Then:
    ///    - it answers `nil`
    ///
    func testAReleasedClientNoLongerAnswers() async throws {
        let registry = CoordinatorRegistry()
        let base = try makeTemporaryDirectory(for: self)
        let scope = uniqueScope()
        func makeAndRelease() throws {
            _ = try AmplifyS3Client.test(
                configuration: AmplifyS3ClientConfiguration(region: scope.region, bucket: scope.bucket),
                dependencies: .test(registry: registry, baseDirectory: base)
            )
        }
        try makeAndRelease()
        XCTAssertEqual(registry.contextEntryCount, 1)

        let info = await lookUp(scope.sessionIdentifier, in: base, registry: registry)

        XCTAssertNil(info)
    }

    /// Composed and decomposed spellings of a bucket have one identifier, which answers with the spelling the store or
    /// the client has.
    ///
    /// - Given: a store written for a bucket spelled with a decomposed é (NFD), and, in another registry, a client's
    ///   context registered for the same bucket spelled with a composed é (NFC); it is registered directly, since a
    ///   client configuration can't name a bucket with a letter outside ASCII
    /// - When:
    ///    - the composed spelling's identifier is looked up in the store's directory, and the decomposed spelling's in
    ///      the client's registry
    /// - Then:
    ///    - the two identifiers are one; the store answers with its decomposed bytes and the client with its composed
    ///      ones, which are equal as `String`s
    ///
    func testComposedAndDecomposedSpellingsHaveOneIdentifier() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let name = UUID().uuidString.lowercased()
        let composed = TransferScope(bucket: "caf\u{E9}-\(name)", region: "us-east-1")
        let decomposed = TransferScope(bucket: "cafe\u{301}-\(name)", region: "us-east-1")
        _ = try await writeStore(decomposed, in: base)
        let registry = CoordinatorRegistry()
        let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        registry.register(client.core.context, for: [composed])
        let empty = try makeTemporaryDirectory(for: self)

        let fromStore = await lookUp(composed.sessionIdentifier, in: base)
        let fromClient = await lookUp(decomposed.sessionIdentifier, in: empty, registry: registry)

        XCTAssertEqual(composed.sessionIdentifier, decomposed.sessionIdentifier)
        XCTAssertEqual(fromStore.map { Array($0.bucketName.utf8) }, Array(decomposed.bucket.utf8))
        XCTAssertEqual(fromClient.map { Array($0.bucketName.utf8) }, Array(composed.bucket.utf8))
        XCTAssertEqual(fromStore, fromClient)
        withExtendedLifetime(client) {}
    }

    /// A client with a cacheIdentifier has a session of its own in its bucket, which maps to the bucket from the store
    /// of that identifier or from such a client, and no other store or client answers for it.
    ///
    /// - Given: a bucket's store for one cacheIdentifier, closed, and no client in the process; then, in another
    ///   registry, a client of the bucket with that identifier, and no store; then the store's `meta` row changed to
    ///   name a second identifier
    /// - When:
    ///    - the identifier's session is looked up from the store, and from the client's registry, where the bucket's
    ///      session without an identifier is looked up too; then from the store again
    /// - Then:
    ///    - the store and the client answer with the bucket and region, the store with the identifier's scope, and the
    ///      session without one answers `nil`; once the row names the second identifier, the store answers `nil` and
    ///      logs that it is another bucket's, region's or cacheIdentifier's store, naming neither identifier nor the
    ///      bucket
    ///
    func testACacheIdentifiersSessionMapsToItsBucket() async throws {
        let sink = RecordingLogSink.shared
        let base = try makeTemporaryDirectory(for: self)
        let shared = uniqueScope()
        let userA = "user-a-\(UUID().uuidString.lowercased())"
        let userB = "user-b-\(UUID().uuidString.lowercased())"
        let scope = TransferScope(bucket: shared.bucket, region: shared.region, cacheIdentifier: userA)
        XCTAssertNotEqual(scope.sessionIdentifier, shared.sessionIdentifier)
        let location = try await writeStore(scope, in: base)
        let registry = CoordinatorRegistry()
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: scope.region, bucket: scope.bucket),
            options: AmplifyS3ClientOptions(cacheIdentifier: userA),
            dependencies: .test(registry: registry)
        )
        let noStores = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)

        let fromStore = await lookUp(scope.sessionIdentifier, in: base)
        let scopeFromStore = await TransferStoreLookup.scope(
            forBackgroundSessionIdentifier: scope.sessionIdentifier,
            dependencies: .test(baseDirectory: base)
        )
        let fromClient = await lookUp(scope.sessionIdentifier, in: noStores, registry: registry)
        let sharedFromClient = await lookUp(shared.sessionIdentifier, in: noStores, registry: registry)
        try Connection(location.storeFile.path).run("UPDATE meta SET cache_identifier = ? WHERE id = 1", TransferRows.blob(userB))
        let otherIdentifiers = await lookUp(scope.sessionIdentifier, in: base)

        let info = S3BucketInfo(bucketName: scope.bucket, region: scope.region)
        XCTAssertEqual(fromStore, info)
        XCTAssertEqual(scopeFromStore, scope)
        XCTAssertEqual(fromClient, info)
        XCTAssertNil(sharedFromClient)
        XCTAssertFalse(FileManager.default.fileExists(atPath: noStores.path))
        XCTAssertNil(otherIdentifiers)
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            [
                "warn AmplifyS3Client: Transfer store \(scope.hash16) of a background session could not be read: it is another bucket's, "
                    + "region's or cacheIdentifier's store."
            ]
        )
        XCTAssertFalse(sink.recorded.contains { $0.contains(userA) || $0.contains(userB) || $0.contains(scope.bucket) })
        withExtendedLifetime(client) {}
    }

    /// The public static uses the process's registry.
    ///
    /// - Given: a client's context registered in the process's registry for a bucket of its own
    /// - When:
    ///    - the public `bucketInfo(forBackgroundSessionIdentifier:)` looks up the bucket, and an identifier of another
    ///      app's session
    /// - Then:
    ///    - the first gives the bucket and region, and the second `nil`
    ///
    func testThePublicLookupUsesTheProcesssRegistry() async throws {
        let scope = uniqueScope()
        let client = try AmplifyS3Client.test(configuration: AmplifyS3ClientConfiguration(region: scope.region, bucket: scope.bucket))
        CoordinatorRegistry.shared.register(client.core.context, for: [scope])

        let info = await AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier: scope.sessionIdentifier)
        let foreign = await AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier: "com.example.app.uploads")

        XCTAssertEqual(info, S3BucketInfo(bucketName: scope.bucket, region: scope.region))
        XCTAssertNil(foreign)
        withExtendedLifetime(client) {}
    }

    /// The lookup can be passed as a `@Sendable` function, so the background-events static can take it as a parameter.
    ///
    /// - Given: the lookup, as a `@Sendable` function value
    /// - When:
    ///    - it is called with an identifier of another app's session
    /// - Then:
    ///    - it answers `nil`
    ///
    func testTheLookupIsASendableFunction() async {
        let lookup: @Sendable (String, ClientDependencies) async -> TransferScope? = TransferStoreLookup.scope
        let scope = await lookup("com.example.app.uploads", .test())
        XCTAssertNil(scope)
    }

    // MARK: - Support

    /// A bucket of the test's own, so the log lines it reads are its own.
    private func uniqueScope(_ name: String = "bucket", region: String = "us-east-1") -> TransferScope {
        TransferScope(bucket: "\(name)-\(UUID().uuidString.lowercased())", region: region)
    }

    /// Looks `identifier` up as the public static does, with stores in `base` and clients in `registry`.
    private func lookUp(_ identifier: String, in base: URL, registry: CoordinatorRegistry = CoordinatorRegistry()) async -> S3BucketInfo? {
        await AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier: identifier, dependencies: .test(registry: registry, baseDirectory: base))
    }

    /// Writes `scope`'s store in `base`, with one record, and closes it, as a coordinator leaves it.
    private func writeStore(_ scope: TransferScope, in base: URL) async throws -> TransferStoreLocation {
        let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
        try await store.upsert(.make("upload"))
        await store.close()
        return store.location
    }

    /// Writes `scope`'s store in `base` as an app killed while the store was open leaves it: a copy of an open store's
    /// file, `-wal` and `-shm`, with commits still in the WAL. Whether SQLite keeps a closed store's WAL files doesn't
    /// matter to it.
    private func writeStoreLeftOpen(_ scope: TransferScope, in base: URL) async throws -> TransferStoreLocation {
        let store = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
        for index in 0 ..< 20 {
            try await store.upsert(.make("upload-\(index)", created: TimeInterval(index)))
        }
        let location = TransferStoreLocation(scope: scope, baseDirectory: base)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(atPath: store.location.storeFile.path + suffix, toPath: location.storeFile.path + suffix)
        }
        await store.close()
        return location
    }

    /// Whether a connection holds SQLite's shared lock on the file `descriptor` is open on, as another process would
    /// see it: an open file description's lock conflicts with every process's POSIX locks, this one's included.
    private func isLockedForReading(_ descriptor: Int32) throws -> Bool {
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        // SQLite's shared byte range: 510 bytes from 2 past its pending byte, at 1 GiB.
        lock.l_start = 0x40000002
        lock.l_len = 510
        guard fcntl(descriptor, F_OFD_GETLK, &lock) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
        }
        return lock.l_type == Int16(F_RDLCK)
    }

    /// The read version in a database's header: 1 for a rollback journal, 2 for WAL.
    private func readVersion(of path: String) throws -> UInt8? {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        return try handle.read(upToCount: 100).flatMap { $0.count == 100 ? $0[$0.startIndex + 19] : nil }
    }
}

/// A directory's entries, each with its bytes and its backup and protection attributes, as a lookup must leave them.
/// A `-shm` file's bytes are left out: SQLite's readers share memory through it.
private struct DirectorySnapshot: Equatable {
    struct Entry: Equatable {
        let name: String
        let contents: Data?
        let isExcludedFromBackup: Bool?
        let fileProtection: URLFileProtection?
    }

    let isExcludedFromBackup: Bool?
    let entries: [Entry]

    init(_ directory: URL) throws {
        let keys: Set<URLResourceKey> = [.isExcludedFromBackupKey, .fileProtectionKey, .isDirectoryKey]
        var directory = directory
        directory.removeAllCachedResourceValues()
        self.isExcludedFromBackup = try directory.resourceValues(forKeys: keys).isExcludedFromBackup
        self.entries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted().map { name in
            var url = directory.appendingPathComponent(name, isDirectory: false)
            url.removeAllCachedResourceValues()
            let values = try url.resourceValues(forKeys: keys)
            let contents = values.isDirectory == true || name.hasSuffix("-shm") ? nil : try Data(contentsOf: url)
            return Entry(
                name: name,
                contents: contents,
                isExcludedFromBackup: values.isExcludedFromBackup,
                fileProtection: values.fileProtection
            )
        }
    }
}
