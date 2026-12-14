//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The rules every `TransferStore` keeps. Each test that takes `makeStores` runs on an `SQLiteTransferStore` that holds
/// its file, one that keeps its records in memory, and an `InMemoryTransferStore`.
final class TransferStoreContractTests: XCTestCase {

    /// Every field of a record comes back as it was written.
    ///
    /// - Given: each store, a record with every field set, one with only the required fields, one of each other kind,
    ///   one of them with empty resume data and a one-byte range and one with a decomposed key, and a download of the
    ///   bytes from an offset on
    /// - When:
    ///    - they are written and loaded
    /// - Then:
    ///    - each loads exactly as it was written, its key, content type and KMS key ID byte for byte, with no parts
    ///
    func testEveryFieldOfARecordRoundTrips() async throws {
        for (name, store) in try await makeStores(for: self) {
            var download = TransferRecord.make("download", kind: .downloadFile, state: .waiting, created: 20, key: "")
            download.resumeData = Data()
            download.bytesRange = .closed(5 ... 5)
            download.serverSideEncryption = .aes256
            var fromOffset = TransferRecord.make("from-offset", kind: .downloadFile, state: .paused, created: 25)
            fromOffset.bytesRange = .from(5)
            // In creation order, the order `load` returns.
            let written = [
                TransferRecord.make("required-only", created: 10),
                download,
                fromOffset,
                .make("data", kind: .uploadData, state: .inProgress, created: 30, key: "public/cafe\u{301}.jpg"),
                .everyField()
            ]
            for record in written.reversed() {
                let stored = try await store.upsert(record)
                XCTAssertTrue(stored, name)
            }

            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record), written, name)
            XCTAssertTrue(loaded.allSatisfy(\.parts.isEmpty), name)
            // `==` on `String` ignores the normalization form, so these compare the bytes S3 would be sent.
            XCTAssertEqual(loaded.map { Array($0.record.key.utf8) }, written.map { Array($0.key.utf8) }, name)
            XCTAssertEqual(loaded.map { $0.record.contentType.map { Array($0.utf8) } }, written.map { $0.contentType.map { Array($0.utf8) } }, name)
            XCTAssertEqual(
                loaded.map { $0.record.serverSideEncryption?.keyID.map { Array($0.utf8) } },
                written.map { $0.serverSideEncryption?.keyID.map { Array($0.utf8) } },
                name
            )
        }
    }

    /// Every field of a part comes back as it was written, in part-number order.
    ///
    /// - Given: each store and a stored transfer
    /// - When:
    ///    - parts 3, 1 and 2 are written, part 2 without an ETag, then part 1 again with another ETag
    /// - Then:
    ///    - the transfer loads with parts 1, 2 and 3, part 1 with its latest ETag
    ///
    func testEveryFieldOfAPartRoundTrips() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload"))
            try await store.upsert(.make("upload", 3, eTag: "\"etag-3\""), revision: 2, updatedAt: partWritten)
            try await store.upsert(.make("upload", 1, eTag: "\"etag-1\""), revision: 3, updatedAt: partWritten)
            try await store.upsert(.make("upload", 2), revision: 4, updatedAt: partWritten)
            try await store.upsert(.make("upload", 1, eTag: "\"etag-1b\""), revision: 5, updatedAt: partWritten)

            let loaded = try await store.load()
            XCTAssertEqual(
                loaded.first?.parts,
                [.make("upload", 1, eTag: "\"etag-1b\""), .make("upload", 2), .make("upload", 3, eTag: "\"etag-3\"")],
                name
            )
        }
    }

    /// An upsert at the stored revision, or an older one, changes nothing.
    ///
    /// - Given: each store, holding a transfer at revision 2
    /// - When:
    ///    - it is written again at revision 2 and at revision 1, each with another key
    /// - Then:
    ///    - both writes are ignored, and the transfer loads as it was
    ///
    func testAnUpsertAtTheStoredRevisionOrOlderIsIgnored() async throws {
        for (name, store) in try await makeStores(for: self) {
            let stored = TransferRecord.make("upload", revision: 2)
            try await store.upsert(stored)

            let equal = try await store.upsert(.make("upload", revision: 2, key: "public/equal.jpg"))
            let older = try await store.upsert(.make("upload", revision: 1, key: "public/older.jpg"))

            XCTAssertFalse(equal, name)
            XCTAssertFalse(older, name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record), [stored], name)
        }
    }

    /// A deleted transfer can't come back at the tombstone's revision or older.
    ///
    /// - Given: each store, holding a transfer at revision 2, which is then deleted
    /// - When:
    ///    - it is written at revision 2, the last one stored, and at revision 3, the tombstone's
    /// - Then:
    ///    - the delete returns revision 3, both writes are ignored, and nothing loads
    ///
    func testADeletedTransferDoesNotComeBackAtAStaleRevision() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload", revision: 1))
            try await store.upsert(.make("upload", revision: 2))
            let tombstone = try await store.delete(TransferID("upload"))

            let older = try await store.upsert(.make("upload", revision: 2))
            let equal = try await store.upsert(.make("upload", revision: 3))

            XCTAssertEqual(tombstone, 3, name)
            XCTAssertFalse(older, name)
            XCTAssertFalse(equal, name)
            let loaded = try await store.load()
            XCTAssertTrue(loaded.isEmpty, name)
        }
    }

    /// A write newer than a tombstone is taken, and the tombstone goes.
    ///
    /// - Given: each store, with a transfer deleted at revision 2
    /// - When:
    ///    - it is written at revision 3, the tombstones are purged, and it is written at revision 2
    /// - Then:
    ///    - the first write is taken and leaves no tombstone to purge, and the second is ignored, so the transfer loads
    ///      at revision 3
    ///
    func testANewerUpsertReplacesATombstone() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload", revision: 1))
            try await store.delete(TransferID("upload"))

            let newer = try await store.upsert(.make("upload", revision: 3))
            let purged = try await store.purgeTombstones()
            let older = try await store.upsert(.make("upload", revision: 2))

            XCTAssertTrue(newer, name)
            XCTAssertEqual(purged, 0, name)
            XCTAssertFalse(older, name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.revision), [3], name)
        }
    }

    /// After a purge, the store has forgotten its deleted transfers, so it takes a write of them at any revision.
    ///
    /// - Given: each store, with two transfers deleted at revision 6
    /// - When:
    ///    - the tombstones are purged, then one transfer is written at revision 7 and the other at revision 1
    /// - Then:
    ///    - the purge reports 2, both writes are taken, and a second purge reports 0
    ///
    func testAfterAPurgeAWriteAtAnyRevisionIsTaken() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("newer", revision: 5))
            try await store.upsert(.make("older", revision: 5, created: 1))
            try await store.delete(TransferID("newer"))
            try await store.delete(TransferID("older"))

            let purged = try await store.purgeTombstones()
            let newer = try await store.upsert(.make("newer", revision: 7))
            let older = try await store.upsert(.make("older", revision: 1, created: 1))
            let purgedAgain = try await store.purgeTombstones()

            XCTAssertEqual(purged, 2, name)
            XCTAssertTrue(newer, name)
            XCTAssertTrue(older, name)
            XCTAssertEqual(purgedAgain, 0, name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.revision), [7, 1], name)
        }
    }

    /// A delete leaves its tombstone at the revision after the newest the store held.
    ///
    /// - Given: each store, holding a transfer at revision 4
    /// - When:
    ///    - it is deleted twice, and a transfer the store never held is deleted
    /// - Then:
    ///    - the deletes return 5, then 6, and 1 for the unknown transfer, which then refuses a write at revision 1
    ///
    func testADeleteLeavesItsTombstoneAtTheNextRevision() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload", revision: 4))

            let first = try await store.delete(TransferID("upload"))
            let second = try await store.delete(TransferID("upload"))
            let unknown = try await store.delete(TransferID("never-stored"))
            let stale = try await store.upsert(.make("never-stored", revision: 1))

            XCTAssertEqual([first, second, unknown], [5, 6, 1], name)
            XCTAssertFalse(stale, name)
        }
    }

    /// A delete removes the transfer's parts with it.
    ///
    /// - Given: each store, holding a transfer with two parts
    /// - When:
    ///    - the transfer is deleted, then written again at a newer revision
    /// - Then:
    ///    - it loads with no parts
    ///
    func testADeleteRemovesTheTransfersParts() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload"))
            try await store.upsert(.make("upload", 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)
            try await store.upsert(.make("upload", 2, eTag: "\"etag-2\""), revision: 3, updatedAt: partWritten)

            try await store.delete(TransferID("upload"))
            try await store.upsert(.make("upload", revision: 5))

            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.parts), [[]], name)
        }
    }

    /// A part is written only for a stored transfer, and only at a newer revision than the transfer's.
    ///
    /// - Given: each store, holding a transfer at revision 3, and a deleted transfer
    /// - When:
    ///    - parts are written for the transfer at revisions 3 and 2, for the deleted transfer at a newer revision, and
    ///      for a transfer the store never held, each at a later date than the transfer's
    /// - Then:
    ///    - every one is ignored, and the stored transfer has no parts, and the date it was written at
    ///
    func testAPartIsWrittenOnlyForAStoredTransferAtANewerRevision() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload", revision: 3))
            try await store.upsert(.make("deleted", revision: 1, created: 1))
            try await store.delete(TransferID("deleted"))

            let written = try await [
                store.upsert(.make("upload", 1), revision: 3, updatedAt: partWritten),
                store.upsert(.make("upload", 1), revision: 2, updatedAt: partWritten),
                store.upsert(.make("deleted", 1), revision: 9, updatedAt: partWritten),
                store.upsert(.make("never-stored", 1), revision: 1, updatedAt: partWritten)
            ]

            XCTAssertEqual(written, [false, false, false, false], name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.id), [TransferID("upload")], name)
            XCTAssertEqual(loaded.map(\.parts), [[]], name)
            XCTAssertEqual(loaded.map(\.record.updatedAt), [TransferRecord.make("upload").updatedAt], name)
        }
    }

    /// A part's write is a write of its transfer: the transfer takes the part's revision, and its date, which startup
    /// cleanup reads the transfer's age from.
    ///
    /// - Given: each store, holding a transfer at revision 1
    /// - When:
    ///    - a part is written at revision 2, at a later date, then the transfer at revisions 2 and 3
    /// - Then:
    ///    - the part loads, the transfer loads at revision 2 and the part's date until the write at 3, and the write at 2
    ///      is ignored
    ///
    func testAPartWriteGivesTheTransferItsRevision() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload", revision: 1))

            let part = try await store.upsert(.make("upload", 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)
            let afterPart = try await store.load()
            let equal = try await store.upsert(.make("upload", revision: 2, state: .paused))
            let newer = try await store.upsert(.make("upload", revision: 3, state: .paused))

            XCTAssertTrue(part, name)
            XCTAssertEqual(afterPart.map(\.record.revision), [2], name)
            XCTAssertEqual(afterPart.map(\.record.updatedAt), [partWritten], name)
            XCTAssertFalse(equal, name)
            XCTAssertTrue(newer, name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.state), [.paused], name)
            XCTAssertEqual(loaded.map(\.parts), [[.make("upload", 1, eTag: "\"etag-1\"")]], name)
        }
    }

    /// A record with another upload ID drops the stored parts; one with the same keeps them.
    ///
    /// - Given: each store, holding a multipart upload `upload-1` with a part
    /// - When:
    ///    - it is written with the same upload ID, then with `upload-2`
    /// - Then:
    ///    - the part stays after the first write, and is gone after the second
    ///
    func testAnotherUploadIdDropsTheStoredParts() async throws {
        for (name, store) in try await makeStores(for: self) {
            var record = TransferRecord.make("upload")
            record.uploadId = "upload-1"
            try await store.upsert(record)
            try await store.upsert(.make("upload", 1, eTag: "\"etag-1\""), revision: 2, updatedAt: partWritten)

            record.revision = 3
            try await store.upsert(record)
            let sameUpload = try await store.load()
            record.revision = 4
            record.uploadId = "upload-2"
            try await store.upsert(record)
            let otherUpload = try await store.load()

            XCTAssertEqual(sameUpload.map(\.parts.count), [1], name)
            XCTAssertEqual(otherUpload.map(\.parts.count), [0], name)
            XCTAssertEqual(otherUpload.map(\.record.uploadId), ["upload-2"], name)
        }
    }

    /// `load` returns what a launch still has work for or a result to report, oldest first.
    ///
    /// - Given: each store, holding a record in each state, delivered or not, with and without an upload to abort, and
    ///   two records created at the same time whose IDs sort one way by their UTF-8 and the other way as `String`s
    /// - When:
    ///    - the store is loaded
    /// - Then:
    ///    - it returns the records that are not terminal, the terminal ones not delivered, and the delivered failed or
    ///      cancelled ones with an upload to abort, by creation date, then by the IDs' UTF-8
    ///
    func testLoadReturnsWhatALaunchStillNeeds() async throws {
        func record(_ id: String, _ state: S3TransferState, delivered: Bool, uploadId: String? = nil) -> TransferRecord {
            var record = TransferRecord.make(id, state: state, created: 100)
            record.delivered = delivered
            record.uploadId = uploadId
            return record
        }
        let records = [
            record("waiting", .waiting, delivered: false),
            record("in-progress", .inProgress, delivered: true),
            record("paused", .paused, delivered: false),
            record("completed", .completed, delivered: false),
            record("completed-delivered", .completed, delivered: true, uploadId: "upload-1"),
            record("failed-to-abort", .failed, delivered: true, uploadId: "upload-2"),
            record("failed-delivered", .failed, delivered: true),
            record("cancelled", .cancelled, delivered: false),
            record("cancelled-to-abort", .cancelled, delivered: true, uploadId: "upload-3"),
            record("cancelled-delivered", .cancelled, delivered: true)
        ]
        let decomposed = TransferRecord.make("e\u{301}-decomposed", created: 50)
        let latin = TransferRecord.make("f-latin", created: 50)

        for (name, store) in try await makeStores(for: self) {
            for stored in records.shuffled() + [latin, decomposed] {
                try await store.upsert(stored)
            }

            let loaded = try await store.load()

            // "e" + U+0301 sorts before "f" by UTF-8, and after it as a `String` ("é" > "f").
            XCTAssertEqual(
                loaded.map(\.record.id.stringValue),
                [
                    "e\u{301}-decomposed",
                    "f-latin",
                    "cancelled",
                    "cancelled-to-abort",
                    "completed",
                    "failed-to-abort",
                    "in-progress",
                    "paused",
                    "waiting"
                ],
                name
            )
        }
    }

    /// Many writers at once lose nothing.
    ///
    /// - Given: each store
    /// - When:
    ///    - 32 tasks at once each write a transfer, four of its parts and then the transfer again, paused
    /// - Then:
    ///    - every transfer loads paused at revision 6, with its four parts, and the file of the SQLite store that holds
    ///      one passes SQLite's integrity check
    ///
    func testConcurrentWritersLoseNothing() async throws {
        for (name, store) in try await makeStores(for: self) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0 ..< 32 {
                    group.addTask {
                        let id = "transfer-\(index)"
                        try await store.upsert(.make(id, revision: 1, created: Double(index)))
                        for number in 1 ... 4 {
                            try await store.upsert(.make(id, number, eTag: "\"etag-\(number)\""), revision: Int64(1 + number), updatedAt: partWritten)
                        }
                        try await store.upsert(.make(id, revision: 6, state: .paused, created: Double(index)))
                    }
                }
                try await group.waitForAll()
            }

            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.id.stringValue), (0 ..< 32).map { "transfer-\($0)" }, name)
            XCTAssertTrue(loaded.allSatisfy { $0.record.revision == 6 && $0.record.state == .paused }, name)
            XCTAssertTrue(loaded.allSatisfy { $0.parts.map(\.number) == [1, 2, 3, 4] }, name)
            if let sqliteStore = store as? SQLiteTransferStore, try await sqliteStore.open() == .persistent {
                XCTAssertEqual(try rawConnection(sqliteStore).scalar("PRAGMA integrity_check") as? String, "ok", name)
            }
        }
    }

    /// Racing writes of one transfer leave its newest revision.
    ///
    /// - Given: each store
    /// - When:
    ///    - 64 tasks at once write one transfer, each at its own revision, in a shuffled order
    /// - Then:
    ///    - the transfer loads at revision 64, with that write's key, and at least that write was taken
    ///
    func testRacingWritesOfOneTransferKeepTheNewest() async throws {
        for (name, store) in try await makeStores(for: self) {
            let taken = try await withThrowingTaskGroup(of: Int64?.self) { group in
                for revision in Array(Int64(1) ... 64).shuffled() {
                    group.addTask {
                        let written = try await store.upsert(.make("raced", revision: revision, key: "public/\(revision).jpg"))
                        return written ? revision : nil
                    }
                }
                var taken: [Int64] = []
                for try await revision in group {
                    if let revision {
                        taken.append(revision)
                    }
                }
                return taken
            }

            XCTAssertTrue(taken.contains(64), name)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.map(\.record.revision), [64], name)
            XCTAssertEqual(loaded.map(\.record.key), ["public/64.jpg"], name)
        }
    }

    /// A closed store refuses every call, and closing it again does nothing.
    ///
    /// - Given: each store, holding a transfer, closed twice
    /// - When:
    ///    - each call is made
    /// - Then:
    ///    - each throws `S3Error.transfer`, saying the store is closed
    ///
    func testAClosedStoreRefusesEveryCall() async throws {
        let description = "The transfer store is closed."
        let suggestion = "The transfer continues, but is not saved, so it won't resume after the app restarts."
        for (_, store) in try await makeStores(for: self) {
            try await store.upsert(.make("upload"))
            await store.close()
            await store.close()

            await assertStoreFailure(description, suggestion) { try await store.open() }
            await assertStoreFailure(description, suggestion) { _ = try await store.load() }
            await assertStoreFailure(description, suggestion) { try await store.upsert(.make("upload", revision: 2)) }
            await assertStoreFailure(description, suggestion) { try await store.upsert(.make("upload", 1), revision: 3, updatedAt: partWritten) }
            await assertStoreFailure(description, suggestion) { try await store.delete(TransferID("upload")) }
            await assertStoreFailure(description, suggestion) { try await store.purgeTombstones() }
        }
    }

    /// An in-memory store reports the mode it was made with.
    ///
    /// - Given: an in-memory store made with no mode, and one made with `.persistent`
    /// - When:
    ///    - each is opened
    /// - Then:
    ///    - the first reports `.memoryOnly` and the second `.persistent`
    ///
    func testAnInMemoryStoreReportsItsMode() async throws {
        let memoryOnly = try await InMemoryTransferStore().open()
        let persistent = try await InMemoryTransferStore(mode: .persistent).open()
        XCTAssertEqual(memoryOnly, .memoryOnly)
        XCTAssertEqual(persistent, .persistent)
    }
}
