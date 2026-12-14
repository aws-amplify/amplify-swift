//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class StoreWriterTests: XCTestCase {

    /// Writes apply in the order they were enqueued, so no write enqueued before a delete brings the record back.
    ///
    /// - Given: a writer over an in-memory store
    /// - When:
    ///    - 100 transfers each enqueue an upsert at revision 1, one at revision 2 and a delete, all at once (probe C9's
    ///      shape: applied out of order, an upsert after its delete would bring the record back)
    /// - Then:
    ///    - every write is acknowledged, in enqueue order, and the store holds no record
    ///
    func testWritesApplyInTheOrderTheyWereEnqueued() async throws {
        let store = InMemoryTransferStore(mode: .persistent)
        let acknowledged = TokenLog()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { acknowledged.append($0) })
        var number: UInt64 = 0
        for index in 0 ..< 100 {
            let id = TransferID("transfer-\(index)")
            let writes: [StoreWriter.Write] = [
                .upsert(.make(id.stringValue, revision: 1)),
                .upsert(.make(id.stringValue, revision: 2)),
                .delete
            ]
            for write in writes {
                number += 1
                XCTAssertTrue(writer.enqueue(write, token: StoreToken(transfer: id, write: number)))
            }
        }
        await writer.flush()

        XCTAssertEqual(acknowledged.tokens.map(\.write), Array(1 ... 300))
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// The writer builds its store only for its first write, and only once its predecessor's store is closed.
    ///
    /// - Given: a writer whose predecessor hasn't resolved its signal
    /// - When:
    ///    - it is flushed with no write, then a write is enqueued, and then the predecessor resolves
    /// - Then:
    ///    - no store is built until the write; then the writer waits for the predecessor, and while it waits no store is
    ///      built and nothing is acknowledged; once the predecessor resolves one is built, and the write is saved and
    ///      acknowledged
    ///
    func testTheStoreIsBuiltForTheFirstWriteAfterThePredecessor() async throws {
        let builds = Counter()
        let predecessor = InvalidationSignal()
        let store = InMemoryTransferStore(mode: .persistent)
        let acknowledged = TokenLog()
        let writer = StoreWriter(
            predecessor: predecessor,
            makeStore: {
                builds.increment()
                return store
            },
            acknowledge: { acknowledged.append($0) }
        )
        await writer.flush()
        XCTAssertEqual(builds.value, 0)

        let token = StoreToken(transfer: TransferID("a"), write: 1)
        XCTAssertTrue(writer.enqueue(.upsert(.make("a")), token: token))
        let waiting = await waitUntil { predecessor.waiterCount == 1 }
        XCTAssertTrue(waiting, "The writer should wait for its predecessor before it builds the store")
        XCTAssertEqual(builds.value, 0)
        XCTAssertEqual(acknowledged.tokens, [])
        predecessor.resolve()
        await writer.flush()
        XCTAssertEqual(builds.value, 1)
        XCTAssertEqual(acknowledged.tokens, [token])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [TransferID("a")])
    }

    /// A load reads the store in order with the writes: it sees every write queued before it and none queued after.
    ///
    /// - Given: a writer over an in-memory store that holds its file
    /// - When:
    ///    - a record is written, the store is loaded, and another record is written
    /// - Then:
    ///    - the load has the first record alone; the store then holds both
    ///
    func testALoadReadsTheStoreInOrderWithTheWrites() async throws {
        let store = InMemoryTransferStore(mode: .persistent)
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        let loaded = Locked<[StoredTransfer]?>(nil)

        XCTAssertTrue(writer.enqueue(.upsert(.make("a")), token: StoreToken(transfer: TransferID("a"), write: 1)))
        writer.load { records in loaded.update { $0 = records } }
        XCTAssertTrue(writer.enqueue(.upsert(.make("b")), token: StoreToken(transfer: TransferID("b"), write: 2)))
        await writer.flush()

        XCTAssertEqual(loaded.value?.map(\.record.id), [TransferID("a")])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [TransferID("a"), TransferID("b")])
    }

    /// A load has nothing to give from a store that keeps its records in memory, or can't read them, or once the writer
    /// is closed.
    ///
    /// - Given: writers over a memory-only store holding a record, over a store that can't read its records, and over a
    ///   store, closed
    /// - When:
    ///    - each loads
    /// - Then:
    ///    - each gives `nil`
    ///
    func testALoadGivesNothingFromAStoreThatHasNoRecordsToGive() async throws {
        let memoryOnly = InMemoryTransferStore(mode: .memoryOnly)
        try await memoryOnly.upsert(.make("a"))
        let closed = StoreWriter(predecessor: nil, makeStore: { InMemoryTransferStore(mode: .persistent) }, acknowledge: { _ in })
        await closed.close()
        let writers = [
            StoreWriter(predecessor: nil, makeStore: { memoryOnly }, acknowledge: { _ in }),
            StoreWriter(predecessor: nil, makeStore: { UnreadableTransferStore() }, acknowledge: { _ in }),
            closed
        ]

        for (index, writer) in writers.enumerated() {
            let loaded = Locked<[StoredTransfer]?>([])
            writer.load { records in loaded.update { $0 = records } }
            await writer.flush()
            XCTAssertNil(loaded.value, "writer \(index)")
        }
    }

    /// After a failed write the transfer runs memory-only: its record is deleted and its later writes skipped.
    ///
    /// - Given: a store that fails transfer b's upsert at revision 2
    /// - When:
    ///    - a and b are written at revision 1, b at 2 and 3, and a at 2
    /// - Then:
    ///    - b's failure deleted b, b's later write never reached the store, a was saved, and every write was
    ///      acknowledged in order
    ///
    func testAFailedWriteLeavesTheTransferMemoryOnly() async throws {
        let store = ScriptedTransferStore(failing: ["b@2"])
        let acknowledged = TokenLog()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { acknowledged.append($0) })
        let writes: [(String, Int64)] = [("a", 1), ("b", 1), ("b", 2), ("b", 3), ("a", 2)]
        for (number, (id, revision)) in writes.enumerated() {
            let token = StoreToken(transfer: TransferID(id), write: UInt64(number + 1))
            XCTAssertTrue(writer.enqueue(.upsert(.make(id, revision: revision)), token: token))
        }
        await writer.flush()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "upsert b 1", "upsert b 2", "delete b", "upsert a 2"])
        XCTAssertEqual(acknowledged.tokens.map(\.write), [1, 2, 3, 4, 5])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [TransferID("a")])
        XCTAssertEqual(saved.first?.record.revision, 2)
    }

    /// `close` finishes the queued writes, closes the store, and refuses later writes.
    ///
    /// - Given: a writer with a write queued
    /// - When:
    ///    - it is closed, and then another write is enqueued and the writer flushed
    /// - Then:
    ///    - the write was saved before the store closed; the later write is refused, and the flush returns at once
    ///
    func testCloseFinishesTheQueuedWritesThenClosesTheStore() async {
        let store = ScriptedTransferStore()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        XCTAssertTrue(writer.enqueue(.upsert(.make("a")), token: StoreToken(transfer: TransferID("a"), write: 1)))
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "close"])
        XCTAssertFalse(writer.enqueue(.delete, token: StoreToken(transfer: TransferID("a"), write: 2)))
        await writer.flush()
    }

    /// A store that holds its file forgets its tombstones as the writer first uses it, before any write: they are of
    /// earlier coordinators' deletes, whose stores are closed, so none of their writes can still arrive.
    ///
    /// - Given: a store's file holding the tombstone of a transfer deleted at revision 2, for which it refuses a write
    ///   at revision 1
    /// - When:
    ///    - a writer over a new store of that file writes the transfer at revision 1, then loads the records
    /// - Then:
    ///    - the write is taken: the load has the transfer
    ///
    func testAStoreThatHoldsItsFileForgetsItsTombstonesFirst() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let earlier = SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome)
        try await earlier.upsert(.make("deleted", revision: 1))
        try await earlier.delete(TransferID("deleted"))
        let refused = try await earlier.upsert(.make("deleted", revision: 1))
        XCTAssertFalse(refused)
        await earlier.close()
        let writer = StoreWriter(
            predecessor: nil,
            makeStore: { SQLiteTransferStore(scope: .photos, baseDirectory: base, homeDirectory: testHome) },
            acknowledge: { _ in }
        )
        let loaded = Locked<[StoredTransfer]?>(nil)

        XCTAssertTrue(writer.enqueue(.upsert(.make("deleted", revision: 1)), token: StoreToken(transfer: TransferID("deleted"), write: 1)))
        writer.load { records in loaded.update { $0 = records } }
        await writer.flush()

        XCTAssertEqual(loaded.value?.map(\.record.id), [TransferID("deleted")])
        await writer.close()
    }
}

/// The acknowledgements a writer made, in order.
///
/// - Note: `@unchecked Sendable`: `received` is only touched while holding `lock`.
final class TokenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [StoreToken] = []

    var tokens: [StoreToken] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func append(_ token: StoreToken) {
        lock.lock()
        received.append(token)
        lock.unlock()
    }
}

/// An in-memory store that logs every call and fails the upserts it is told to, as "<id>@<revision>". It runs `onClose`
/// when it is closed, so a test can tell from any thread.
actor ScriptedTransferStore: TransferStore {
    private var table = TransferTable()
    private let failing: Set<String>
    private let onClose: (@Sendable () -> Void)?
    private(set) var calls: [String] = []

    init(failing: Set<String> = [], onClose: (@Sendable () -> Void)? = nil) {
        self.failing = failing
        self.onClose = onClose
    }

    func open() throws -> TransferStoreMode {
        .persistent
    }

    func load() throws -> [StoredTransfer] {
        table.load()
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        calls.append("upsert \(record.id.stringValue) \(record.revision)")
        if failing.contains("\(record.id.stringValue)@\(record.revision)") {
            throw TransferStoreFailure.save(FixtureError())
        }
        return table.upsert(record)
    }

    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        calls.append("part \(part.transferID.stringValue) \(part.number) \(revision)")
        return table.upsert(part, revision: revision, updatedAt: updatedAt)
    }

    func delete(_ id: TransferID) throws -> Int64 {
        calls.append("delete \(id.stringValue)")
        return table.delete(id)
    }

    func purgeTombstones() throws -> Int {
        table.purgeTombstones()
    }

    func close() {
        calls.append("close")
        onClose?()
    }
}
