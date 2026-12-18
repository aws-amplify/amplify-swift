//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// Writes a coordinator's records to its store one at a time, in the order `apply` enqueued them, and acknowledges each
/// one. `apply` never awaits a write and no write overtakes an earlier one, so a stale upsert can't follow a transfer's
/// delete and bring it back (probe C9). It also reads the store's records for reattach, in that same order: once, and
/// again after a read that failed.
///
/// - It builds the store, which opens itself, only for its first load or write, and only once the predecessor's store
///   is closed, so two coordinators never hold one store file. A store that holds its file then forgets its tombstones
///   before anything else: no earlier coordinator's write can still arrive. One that can't be opened then, as before
///   the device is first unlocked, forgets them once a later call has opened it.
/// - A store failure never fails a transfer. After a failed write the transfer runs memory-only: the writer deletes its
///   record and skips its later writes. If that delete fails too on a store that is open, or a `.delete` write fails,
///   the record may be left, stale: the writer tries the delete again in place of each later write of the transfer, its
///   terminal upsert and final delete included, and once more before it closes the store. So a record stays only if
///   every try fails, as on a disk that stays full. A store that never opened holds nothing this coordinator wrote, so
///   its failures aren't tried again. The store logs each failure.
final class StoreWriter: Sendable {
    /// One write of one transfer.
    enum Write: Sendable {
        case upsert(TransferRecord)
        /// A part's record, as revision `revision` of its transfer, written at `updatedAt`.
        case part(PartRecord, revision: Int64, updatedAt: Date)
        case delete
    }

    /// What a load of the store gives.
    enum Loaded: Sendable, Equatable {
        /// The records of a store that holds its file.
        case records([StoredTransfer])
        /// None, for good: the store keeps its records in memory, because another holder has its file, or the writer is
        /// closing.
        case memoryOnly
        /// None this time: the store could not be opened or read, as before the device is first unlocked. A later load
        /// reads it again.
        case unreadable
    }

    private enum Item: Sendable {
        case write(Write, StoreToken)
        case flush(CheckedContinuation<Void, Never>)
        case load(@Sendable (Loaded) -> Void)
    }

    private let items: AsyncStream<Item>.Continuation
    private let task: Task<Void, Never>

    /// - Parameter acknowledge: Called after each write, saved or not, in order.
    init(
        predecessor: InvalidationSignal?,
        makeStore: @escaping @Sendable () -> any TransferStore,
        acknowledge: @escaping @Sendable (StoreToken) -> Void
    ) {
        let (stream, items) = AsyncStream.makeStream(of: Item.self, bufferingPolicy: .unbounded)
        self.items = items
        // Detached, at the coordinator's priority, for the reason the coordinator's pump is.
        self.task = Task.detached(priority: TransferCoordinator.taskPriority) {
            var store: (any TransferStore)?
            var ledger = Ledger()
            for await item in stream {
                switch item {
                case .write(let write, let token):
                    let target = await Self.store(&store, after: predecessor, makeStore, noting: &ledger)
                    await ledger.apply(write, of: token.transfer, to: target)
                    await ledger.forgetTombstones(of: target, atFirstUse: false)
                    acknowledge(token)
                case .load(let loaded):
                    let target = await Self.store(&store, after: predecessor, makeStore, noting: &ledger)
                    let records = await Self.records(of: target)
                    if case .records = records {
                        ledger.storeOpened()
                    }
                    await ledger.forgetTombstones(of: target, atFirstUse: false)
                    loaded(records)
                case .flush(let continuation):
                    continuation.resume()
                }
            }
            if let store {
                await ledger.deleteStaleRecords(from: store)
                await store.close()
            }
        }
    }

    /// Reads the store's records, in order with the writes, so it sees every write queued before it and none after.
    /// `loaded` gets them, or why there are none: see `Loaded`.
    func load(_ loaded: @escaping @Sendable (Loaded) -> Void) {
        if case .terminated = items.yield(.load(loaded)) {
            loaded(.memoryOnly)
        }
    }

    /// Queues `write` of `token.transfer`.
    ///
    /// - Returns: `false` once the writer is closing; the write is dropped.
    func enqueue(_ write: Write, token: StoreToken) -> Bool {
        if case .terminated = items.yield(.write(write, token)) {
            return false
        }
        return true
    }

    /// Returns once every write queued before the call is done.
    func flush() async {
        await withCheckedContinuation { continuation in
            if case .terminated = items.yield(.flush(continuation)) {
                continuation.resume()
            }
        }
    }

    /// Finishes the queued writes, closes the store and refuses later writes; returns once the store is closed.
    func close() async {
        items.finish()
        await task.value
    }

    /// `store`, built on first use, once the predecessor's store is closed, with its tombstones forgotten if it opens
    /// then; `ledger` notes a store that opens holding its file.
    private static func store(
        _ store: inout (any TransferStore)?,
        after predecessor: InvalidationSignal?,
        _ makeStore: () -> any TransferStore,
        noting ledger: inout Ledger
    ) async -> any TransferStore {
        if let store {
            return store
        }
        await predecessor?.wait()
        let made = makeStore()
        store = made
        await ledger.forgetTombstones(of: made, atFirstUse: true)
        return made
    }

    /// The store's records if it holds its file; `.memoryOnly` if it keeps them in memory; `.unreadable` if it can't be
    /// opened or read, which the store logs, with no key and no path.
    private static func records(of store: any TransferStore) async -> Loaded {
        do {
            guard try await store.open() == .persistent else {
                return .memoryOnly
            }
            let records = try await store.load()
            return .records(records)
        } catch {
            log("The transfer store's records could not be read, so transfers from earlier launches are not resumed until a later read.")
            return .unreadable
        }
    }

    fileprivate static func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug(message)
    }
}

/// The writer task's account of the transfers it no longer saves.
private struct Ledger {
    /// The transfers a write failed for, which run memory-only: their later writes are skipped.
    private var unsaved: Set<TransferID> = []
    /// The unsaved transfers whose record a failed delete may have left in the store.
    private var stale: Set<TransferID> = []
    /// Whether a store call has succeeded: from then on the store holds what this coordinator wrote, and stays open
    /// until it is closed.
    private var storeIsOpen = false
    /// Whether the store's tombstones are forgotten, or it keeps its records in memory.
    private var tombstonesForgotten = false

    /// Applies `write` of `id`. An unsaved transfer's write is skipped; a stale one's is replaced by a delete, and the
    /// record is no longer stale once that succeeds. After a failed write the record is deleted; if it may be left, the
    /// transfer is stale.
    mutating func apply(_ write: StoreWriter.Write, of id: TransferID, to store: any TransferStore) async {
        if unsaved.contains(id) {
            if stale.contains(id), await delete(id, from: store) {
                stale.remove(id)
            }
            return
        }
        if await save(write, of: id, to: store) {
            return
        }
        unsaved.insert(id)
        StoreWriter.log("Transfer \(id.stringValue) is no longer saved: a store write failed.")
        let deleted: Bool
        if case .delete = write {
            deleted = false
        } else {
            deleted = await delete(id, from: store)
        }
        if !deleted, storeIsOpen {
            stale.insert(id)
        }
    }

    /// Notes that a load read the store's records: it is open.
    mutating func storeOpened() {
        storeIsOpen = true
    }

    /// Forgets the tombstones of earlier coordinators' deletes, once, if `store` holds its file, so the store doesn't
    /// keep a row for each delete for ever: their stores are closed, so none of their writes can still arrive. It tries
    /// at the store's first use, before anything else, and, if the store couldn't be opened then, after a later call
    /// once one has opened it, which asks no more of a store that can't be opened. A store that opens holding its file
    /// is open. A failure is the store's to log.
    mutating func forgetTombstones(of store: any TransferStore, atFirstUse: Bool) async {
        guard !tombstonesForgotten, atFirstUse || storeIsOpen, let mode = try? await store.open() else {
            return
        }
        tombstonesForgotten = true
        guard mode == .persistent else {
            return
        }
        storeIsOpen = true
        _ = try? await store.purgeTombstones()
    }

    /// Tries each stale record's delete once more, before the store closes.
    mutating func deleteStaleRecords(from store: any TransferStore) async {
        for id in stale.sorted(by: { $0.stringValue < $1.stringValue }) {
            let deleted = await delete(id, from: store)
            if deleted {
                stale.remove(id)
            }
        }
    }

    /// Whether `write` was saved.
    private mutating func save(_ write: StoreWriter.Write, of id: TransferID, to store: any TransferStore) async -> Bool {
        do {
            switch write {
            case .upsert(let record):
                try await store.upsert(record)
            case .part(let part, let revision, let updatedAt):
                try await store.upsert(part, revision: revision, updatedAt: updatedAt)
            case .delete:
                try await store.delete(id)
            }
            storeIsOpen = true
            return true
        } catch {
            return false
        }
    }

    /// Whether `id`'s record was deleted.
    private mutating func delete(_ id: TransferID, from store: any TransferStore) async -> Bool {
        do {
            try await store.delete(id)
            storeIsOpen = true
            return true
        } catch {
            return false
        }
    }
}
