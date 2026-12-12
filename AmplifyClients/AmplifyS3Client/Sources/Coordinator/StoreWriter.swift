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
/// delete and bring it back (probe C9).
///
/// - It builds the store, which opens itself, only for the first write, and only once the predecessor's store is
///   closed, so two coordinators never hold one store file.
/// - A store failure never fails a transfer. After a failed write the transfer runs memory-only: the writer deletes its
///   record, so no stale one is left to resume, and skips its later writes. The store logs the failure.
final class StoreWriter: Sendable {
    /// One write of one transfer.
    enum Write: Sendable {
        case upsert(TransferRecord)
        case part(PartRecord, revision: Int64)
        case delete
    }

    private enum Item: Sendable {
        case write(Write, StoreToken)
        case flush(CheckedContinuation<Void, Never>)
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
                    let target: any TransferStore
                    if let store {
                        target = store
                    } else {
                        target = await Self.open(after: predecessor, makeStore)
                        store = target
                    }
                    if !unsaved.contains(token.transfer) {
                        let saved = await Self.apply(write, of: token.transfer, to: target)
                        if !saved {
                            unsaved.insert(token.transfer)
                            Self.log("Transfer \(token.transfer.stringValue) is no longer saved: a store write failed.")
                        }
                    }
                    acknowledge(token)
                case .flush(let continuation):
                    continuation.resume()
                }
            }
            await store?.close()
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

    private static func open(after predecessor: InvalidationSignal?, _ makeStore: () -> any TransferStore) async -> any TransferStore {
        await predecessor?.wait()
        return makeStore()
    }

    /// Whether `write` was saved. A failed record or part write deletes the record, so the transfer runs memory-only.
    private static func apply(_ write: Write, of id: TransferID, to store: any TransferStore) async -> Bool {
        do {
            switch write {
            case .upsert(let record):
                try await store.upsert(record)
            case .part(let part, let revision):
                try await store.upsert(part, revision: revision)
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
