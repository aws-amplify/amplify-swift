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
        let loaded = Locked<StoreWriter.Loaded?>(nil)

        XCTAssertTrue(writer.enqueue(.upsert(.make("a")), token: StoreToken(transfer: TransferID("a"), write: 1)))
        writer.load { result in loaded.update { $0 = result } }
        XCTAssertTrue(writer.enqueue(.upsert(.make("b")), token: StoreToken(transfer: TransferID("b"), write: 2)))
        await writer.flush()

        guard case .records(let records)? = loaded.value else {
            return XCTFail("The load gave \(String(describing: loaded.value)), not records.")
        }
        XCTAssertEqual(records.map(\.record.id), [TransferID("a")])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [TransferID("a"), TransferID("b")])
    }

    /// A load has no records to give from a store that keeps its records in memory, or once the writer is closed, for
    /// good, and from a store that can't be opened or read, this time.
    ///
    /// - Given: writers over a memory-only store holding a record, over a store that can't read its records, over a
    ///   store that can't be opened, and over a store, closed
    /// - When:
    ///    - each loads
    /// - Then:
    ///    - the memory-only store's and the closed writer's give `.memoryOnly`, and the other two `.unreadable`
    ///
    func testALoadGivesNothingFromAStoreThatHasNoRecordsToGive() async throws {
        let memoryOnly = InMemoryTransferStore(mode: .memoryOnly)
        try await memoryOnly.upsert(.make("a"))
        let lockedStore = RecordingTransferStore(locked: Locked(true))
        let closed = StoreWriter(predecessor: nil, makeStore: { InMemoryTransferStore(mode: .persistent) }, acknowledge: { _ in })
        await closed.close()
        let writers: [(StoreWriter, StoreWriter.Loaded)] = [
            (StoreWriter(predecessor: nil, makeStore: { memoryOnly }, acknowledge: { _ in }), .memoryOnly),
            (StoreWriter(predecessor: nil, makeStore: { UnreadableTransferStore() }, acknowledge: { _ in }), .unreadable),
            (StoreWriter(predecessor: nil, makeStore: { lockedStore }, acknowledge: { _ in }), .unreadable),
            (closed, .memoryOnly)
        ]

        for (index, (writer, expected)) in writers.enumerated() {
            let loaded = Locked<StoreWriter.Loaded?>(nil)
            writer.load { result in loaded.update { $0 = result } }
            await writer.flush()
            XCTAssertEqual(loaded.value, expected, "writer \(index)")
        }
    }

    /// A load after one that failed reads the store again, so a store that can be opened by then gives its records.
    ///
    /// - Given: a writer over a store that holds a record and can't be opened yet, as before the device is first
    ///   unlocked
    /// - When:
    ///    - it loads, the store becomes one it can open, and it loads again
    /// - Then:
    ///    - the first load gives `.unreadable`, and the second the record
    ///
    func testALoadAfterOneThatFailedReadsTheStoreAgain() async throws {
        let locked = Locked(true)
        let store = RecordingTransferStore(locked: locked)
        await store.seed([.make("a")])
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        let loads = Locked<[StoreWriter.Loaded]>([])

        writer.load { result in loads.update { $0.append(result) } }
        await writer.flush()
        locked.update { $0 = false }
        writer.load { result in loads.update { $0.append(result) } }
        await writer.flush()

        let records = await store.records
        XCTAssertEqual(loads.value, [.unreadable, .records(records)])
        XCTAssertEqual(records.map(\.record.id), [TransferID("a")])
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

    /// A failed write's cleanup delete that fails too is tried again in place of the transfer's next write.
    ///
    /// - Given: a store that fails transfer b's upsert at revision 2, and b's first delete
    /// - When:
    ///    - a and b are written at revision 1, b at 2 and 3, and a at 2
    /// - Then:
    ///    - b's failed cleanup delete was tried again in place of b at 3, and that delete removed b; a was saved, and
    ///      every write was acknowledged in order
    ///
    func testAFailedCleanupDeleteIsRetriedAtTheTransfersNextWrite() async throws {
        let store = ScriptedTransferStore(failing: ["b@2"], failingDeletes: ["b": 1])
        let acknowledged = TokenLog()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { acknowledged.append($0) })
        let writes: [(String, Int64)] = [("a", 1), ("b", 1), ("b", 2), ("b", 3), ("a", 2)]
        for (number, (id, revision)) in writes.enumerated() {
            let token = StoreToken(transfer: TransferID(id), write: UInt64(number + 1))
            XCTAssertTrue(writer.enqueue(.upsert(.make(id, revision: revision)), token: token))
        }
        await writer.flush()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "upsert b 1", "upsert b 2", "delete b", "delete b", "upsert a 2"])
        XCTAssertEqual(acknowledged.tokens.map(\.write), [1, 2, 3, 4, 5])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [TransferID("a")])
        XCTAssertEqual(saved.first?.record.revision, 2)
    }

    /// A record a failed delete left is deleted once more before the store closes.
    ///
    /// - Given: a store that fails transfer b's upsert at revision 2, and b's first delete
    /// - When:
    ///    - b is written at revision 1 and 2, and the writer is closed
    /// - Then:
    ///    - the failed cleanup delete was tried again before the store closed, and nothing is left
    ///
    func testAStaleRecordIsDeletedOnceMoreBeforeTheStoreCloses() async throws {
        let store = ScriptedTransferStore(failing: ["b@2"], failingDeletes: ["b": 1])
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        XCTAssertTrue(writer.enqueue(.upsert(.make("b", revision: 1)), token: StoreToken(transfer: TransferID("b"), write: 1)))
        XCTAssertTrue(writer.enqueue(.upsert(.make("b", revision: 2)), token: StoreToken(transfer: TransferID("b"), write: 2)))
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert b 1", "upsert b 2", "delete b", "delete b", "close"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// A `.delete` write that fails is tried again before the store closes.
    ///
    /// - Given: a store that fails transfer b's first delete
    /// - When:
    ///    - b is written at revision 1, then deleted, and the writer is closed
    /// - Then:
    ///    - the delete was tried twice, the second time before the store closed, and nothing is left
    ///
    func testAFailedDeleteWriteIsRetriedBeforeTheStoreCloses() async throws {
        let store = ScriptedTransferStore(failingDeletes: ["b": 1])
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        XCTAssertTrue(writer.enqueue(.upsert(.make("b", revision: 1)), token: StoreToken(transfer: TransferID("b"), write: 1)))
        XCTAssertTrue(writer.enqueue(.delete, token: StoreToken(transfer: TransferID("b"), write: 2)))
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert b 1", "delete b", "delete b", "close"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// While every delete of a stale transfer fails, as on a disk that stays full, none of its later upserts reaches
    /// the store.
    ///
    /// - Given: a store that fails transfer b's upsert at revision 2, and every delete of b
    /// - When:
    ///    - b is written at revisions 1 to 4, and the writer is closed
    /// - Then:
    ///    - the writes at 3 and 4 were each replaced by a delete, and one more delete was tried before the store
    ///      closed; b at 1 is left, and every write was acknowledged in order
    ///
    func testADeleteThatKeepsFailingLetsNoLaterUpsertThrough() async throws {
        let store = ScriptedTransferStore(failing: ["b@2"], failingDeletes: ["b": .max])
        let acknowledged = TokenLog()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { acknowledged.append($0) })
        for revision in 1 ... 4 {
            let token = StoreToken(transfer: TransferID("b"), write: UInt64(revision))
            XCTAssertTrue(writer.enqueue(.upsert(.make("b", revision: Int64(revision))), token: token))
        }
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert b 1", "upsert b 2", "delete b", "delete b", "delete b", "delete b", "close"])
        XCTAssertEqual(acknowledged.tokens.map(\.write), [1, 2, 3, 4])
        let left = try await store.load()
        XCTAssertEqual(left.map(\.record.revision), [1])
    }

    /// A store none of whose calls has succeeded holds nothing this writer wrote, so its failures aren't tried again.
    ///
    /// - Given: a store that can't be opened, and fails transfer a's upsert at revision 1 and a's first delete, before
    ///   any call succeeded
    /// - When:
    ///    - a is written at revisions 1 to 3, and the writer is closed
    /// - Then:
    ///    - after the failed upsert and its delete, a's later writes made no store call, and the store was closed
    ///
    func testAStoreThatNeverOpenedIsNotRetried() async {
        let store = ScriptedTransferStore(failing: ["a@1"], failingDeletes: ["a": 1], failsOpen: true)
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        for revision in 1 ... 3 {
            let token = StoreToken(transfer: TransferID("a"), write: UInt64(revision))
            XCTAssertTrue(writer.enqueue(.upsert(.make("a", revision: Int64(revision))), token: token))
        }
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "delete a", "close"])
    }

    /// A store that opened holding its file as the writer first used it, to forget its tombstones, counts as open: it
    /// may hold an earlier launch's record of the transfer, so a delete that fails after a failed write is tried again.
    ///
    /// - Given: a store that opens, and fails transfer a's upsert at revision 1 and a's first delete
    /// - When:
    ///    - a is written at revisions 1 to 3, and the writer is closed
    /// - Then:
    ///    - after the failed upsert and its delete, the delete is tried again in place of the next write, and succeeds;
    ///      the last write makes no store call, and the store was closed
    ///
    func testAStoreThatOpenedAtFirstUseTriesAFailedDeleteAgain() async {
        let store = ScriptedTransferStore(failing: ["a@1"], failingDeletes: ["a": 1])
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        for revision in 1 ... 3 {
            let token = StoreToken(transfer: TransferID("a"), write: UInt64(revision))
            XCTAssertTrue(writer.enqueue(.upsert(.make("a", revision: Int64(revision))), token: token))
        }
        await writer.close()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "delete a", "delete a", "close"])
    }

    /// A load that read the store's records counts as a call that succeeded: from then on the store holds what this
    /// writer wrote, so a cleanup delete that fails is tried again before the store closes.
    ///
    /// - Given: a store that fails transfer a's upsert at revision 1 and a's first delete
    /// - When:
    ///    - the writer loads the store's records, a is written at revision 1, and the writer is closed
    /// - Then:
    ///    - the load gives the store's records, none; after the failed upsert and its delete, the delete is tried once
    ///      more before the store closes
    ///
    func testALoadThatReadTheStoreCountsAsOpen() async {
        let store = ScriptedTransferStore(failing: ["a@1"], failingDeletes: ["a": 1])
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        let loaded = await withCheckedContinuation { continuation in
            writer.load { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(writer.enqueue(.upsert(.make("a", revision: 1)), token: StoreToken(transfer: TransferID("a"), write: 1)))
        await writer.close()

        XCTAssertEqual(loaded, .records([]))
        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "delete a", "delete a", "close"])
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
        let loaded = Locked<StoreWriter.Loaded?>(nil)

        XCTAssertTrue(writer.enqueue(.upsert(.make("deleted", revision: 1)), token: StoreToken(transfer: TransferID("deleted"), write: 1)))
        writer.load { result in loaded.update { $0 = result } }
        await writer.flush()

        guard case .records(let records)? = loaded.value else {
            return XCTFail("The load gave \(String(describing: loaded.value)), not records.")
        }
        XCTAssertEqual(records.map(\.record.id), [TransferID("deleted")])
        await writer.close()
    }

    /// A store that can't be opened as the writer first uses it, as before the device is first unlocked, forgets its
    /// tombstones once a later call has opened it, so they don't wait for the next coordinator, and a store that keeps
    /// failing to open is asked nothing more for them.
    ///
    /// - Given: a store holding the tombstone of a transfer deleted at revision 2, which refuses a write of it at
    ///   revision 1, and which can't be opened yet
    /// - When:
    ///    - a writer loads the store's records; the store can then be opened; the writer writes another transfer, then
    ///      the deleted one at revision 1, and loads again
    /// - Then:
    ///    - the first load gives `.unreadable`; the second has both transfers: the tombstone was forgotten once the
    ///      first write had opened the store
    ///
    func testAStoreThatOpensAfterItsFirstUseForgetsItsTombstonesThen() async throws {
        let locked = Locked(false)
        let store = RecordingTransferStore(locked: locked)
        _ = try await store.upsert(.make("deleted", revision: 1))
        _ = try await store.delete(TransferID("deleted"))
        locked.update { $0 = true }
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { _ in })
        let first = Locked<StoreWriter.Loaded?>(nil)
        writer.load { result in first.update { $0 = result } }
        await writer.flush()
        XCTAssertEqual(first.value, .unreadable)
        locked.update { $0 = false }

        XCTAssertTrue(writer.enqueue(.upsert(.make("other", revision: 1)), token: StoreToken(transfer: TransferID("other"), write: 1)))
        XCTAssertTrue(writer.enqueue(.upsert(.make("deleted", revision: 1)), token: StoreToken(transfer: TransferID("deleted"), write: 2)))
        let second = Locked<StoreWriter.Loaded?>(nil)
        writer.load { result in second.update { $0 = result } }
        await writer.flush()

        guard case .records(let records)? = second.value else {
            return XCTFail("The load gave \(String(describing: second.value)), not records.")
        }
        XCTAssertEqual(Set(records.map(\.record.id)), [TransferID("other"), TransferID("deleted")])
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

/// An in-memory store that logs every call and fails the upserts it is told to, as "<id>@<revision>", and the first n
/// deletes of each transfer in `failingDeletes`. It runs `onClose` when it is closed, so a test can tell from any
/// thread.
actor ScriptedTransferStore: TransferStore {
    private var table = TransferTable()
    private let failing: Set<String>
    private var failingDeletes: [String: Int]
    private let onClose: (@Sendable () -> Void)?
    private let failsOpen: Bool
    private(set) var calls: [String] = []

    /// - Parameter failsOpen: Whether `open()` throws, as a store that can't be opened does; the other calls don't open.
    init(
        failing: Set<String> = [],
        failingDeletes: [String: Int] = [:],
        failsOpen: Bool = false,
        onClose: (@Sendable () -> Void)? = nil
    ) {
        self.failing = failing
        self.failingDeletes = failingDeletes
        self.failsOpen = failsOpen
        self.onClose = onClose
    }

    func open() throws -> TransferStoreMode {
        if failsOpen {
            throw TransferStoreFailure.open(FixtureError())
        }
        return .persistent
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
        if let left = failingDeletes[id.stringValue], left > 0 {
            failingDeletes[id.stringValue] = left - 1
            throw TransferStoreFailure.delete(FixtureError())
        }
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
