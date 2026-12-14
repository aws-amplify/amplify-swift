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
/// delete and bring it back (probe C9). It also reads the store's records once, for reattach, in that same order.
///
/// - It builds the store, which opens itself, only for its first load or write, and only once the predecessor's store
///   is closed, so two coordinators never hold one store file. A store that holds its file then forgets its tombstones
///   before anything else: no earlier coordinator's write can still arrive.
/// - A store failure never fails a transfer. After a failed write the transfer runs memory-only: the writer deletes its
///   record, so no stale one is left to resume, and skips its later writes. The store logs the failure.
final class StoreWriter: Sendable {
    /// One write of one transfer.
    enum Write: Sendable {
        case upsert(TransferRecord)
        /// A part's record, as revision `revision` of its transfer, written at `updatedAt`.
        case part(PartRecord, revision: Int64, updatedAt: Date)
        case delete
    }

    private enum Item: Sendable {
        case write(Write, StoreToken)
        case flush(CheckedContinuation<Void, Never>)
        case load(@Sendable ([StoredTransfer]?) -> Void)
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
            var unsaved: Set<TransferID> = []
            for await item in stream {
                switch item {
                case .write(let write, let token):
                    let target = await Self.store(&store, after: predecessor, makeStore)
                    if !unsaved.contains(token.transfer) {
                        let saved = await Self.apply(write, of: token.transfer, to: target)
                        if !saved {
                            unsaved.insert(token.transfer)
                            Self.log("Transfer \(token.transfer.stringValue) is no longer saved: a store write failed.")
                        }
                    }
                    acknowledge(token)
                case .load(let loaded):
                    let target = await Self.store(&store, after: predecessor, makeStore)
                    let records = await Self.records(of: target)
                    loaded(records)
                case .flush(let continuation):
                    continuation.resume()
                }
            }
            await store?.close()
        }
    }

    /// Reads the store's records, in order with the writes, so it sees every write queued before it and none after.
    /// `loaded` gets them, or `nil` if the store keeps its records in memory, because another holder has its file, or
    /// can't be opened or read; then there is nothing to reattach to.
    func load(_ loaded: @escaping @Sendable ([StoredTransfer]?) -> Void) {
        if case .terminated = items.yield(.load(loaded)) {
            loaded(nil)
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

    /// `store`, built on first use, once the predecessor's store is closed, with its tombstones forgotten.
    private static func store(
        _ store: inout (any TransferStore)?,
        after predecessor: InvalidationSignal?,
        _ makeStore: () -> any TransferStore
    ) async -> any TransferStore {
        if let store {
            return store
        }
        await predecessor?.wait()
        let made = makeStore()
        store = made
        await purgeTombstones(of: made)
        return made
    }

    /// Forgets the tombstones of earlier coordinators' deletes, if `store` holds its file, so the store doesn't keep a
    /// row for each delete for ever. Their stores are closed, so none of their writes can still arrive. A failure is the
    /// store's to log.
    private static func purgeTombstones(of store: any TransferStore) async {
        guard (try? await store.open()) == .persistent else {
            return
        }
        _ = try? await store.purgeTombstones()
    }

    /// The store's records if it holds its file; `nil` if it is memory-only, or can't be opened or read, which the store
    /// logs, with no key and no path.
    private static func records(of store: any TransferStore) async -> [StoredTransfer]? {
        do {
            guard try await store.open() == .persistent else {
                return nil
            }
            return try await store.load()
        } catch {
            log("The transfer store's records could not be read, so transfers from earlier launches are not resumed.")
            return nil
        }
    }

    /// Whether `write` was saved. A failed record or part write deletes the record, so the transfer runs memory-only.
    private static func apply(_ write: Write, of id: TransferID, to store: any TransferStore) async -> Bool {
        do {
            switch write {
            case .upsert(let record):
                try await store.upsert(record)
            case .part(let part, let revision, let updatedAt):
                try await store.upsert(part, revision: revision, updatedAt: updatedAt)
            case .delete:
                try await store.delete(id)
            }
            return true
        } catch {
            if case .delete = write {
                return false
            }
            _ = try? await store.delete(id)
            return false
        }
    }

    private static func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug(message)
    }
}
