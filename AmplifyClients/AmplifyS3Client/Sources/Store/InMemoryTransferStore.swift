//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A transfer store that keeps its records in memory, under the same rules as the SQLite store; coordinator tests use
/// it in place of one.
actor InMemoryTransferStore: TransferStore {
    private let mode: TransferStoreMode
    private var table = TransferTable()
    private var isClosed = false

    /// - Parameter mode: What `open` reports. Tests pass `.persistent` for a store that holds its file.
    init(mode: TransferStoreMode = .memoryOnly) {
        self.mode = mode
    }

    @discardableResult
    func open() throws -> TransferStoreMode {
        try checkOpen()
        return mode
    }

    func load() throws -> [StoredTransfer] {
        try checkOpen()
        return table.load()
    }

    @discardableResult
    func upsert(_ record: TransferRecord) throws -> Bool {
        try checkOpen()
        return table.upsert(record)
    }

    @discardableResult
    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        try checkOpen()
        return table.upsert(part, revision: revision, updatedAt: updatedAt)
    }

    @discardableResult
    func delete(_ id: TransferID) throws -> Int64 {
        try checkOpen()
        return table.delete(id)
    }

    @discardableResult
    func purgeTombstones() throws -> Int {
        try checkOpen()
        return table.purgeTombstones()
    }

    func close() {
        isClosed = true
        table = TransferTable()
    }

    private func checkOpen() throws {
        if isClosed {
            throw TransferStoreFailure.closed
        }
    }
}

/// Records kept in memory, under the rules `TransferStore` describes. An `InMemoryTransferStore`, and an
/// `SQLiteTransferStore` that runs memory-only, keep theirs in one.
struct TransferTable: Sendable {
    private var records: [TransferID: TransferRecord] = [:]
    private var parts: [TransferID: [Int: PartRecord]] = [:]
    private var tombstones: [TransferID: Int64] = [:]

    /// In the SQLite store's order: by creation date, then by the ID's UTF-8 bytes.
    func load() -> [StoredTransfer] {
        records.values
            .filter { !$0.isSettled }
            .sorted { lhs, rhs in
                lhs.createdAt != rhs.createdAt
                    ? lhs.createdAt < rhs.createdAt
                    : lhs.id.stringValue.utf8.lexicographicallyPrecedes(rhs.id.stringValue.utf8)
            }
            .map { record in
                let stored = parts[record.id]?.values.sorted { $0.number < $1.number } ?? []
                return StoredTransfer(record: record, parts: stored)
            }
    }

    mutating func upsert(_ record: TransferRecord) -> Bool {
        if let stored = records[record.id] {
            guard record.revision > stored.revision else {
                return false
            }
            if stored.uploadId != record.uploadId {
                parts[record.id] = nil
            }
        } else {
            if let tombstone = tombstones[record.id], record.revision <= tombstone {
                return false
            }
            tombstones[record.id] = nil
        }
        records[record.id] = record
        return true
    }

    mutating func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) -> Bool {
        guard var record = records[part.transferID], revision > record.revision else {
            return false
        }
        record.revision = revision
        record.updatedAt = updatedAt
        records[part.transferID] = record
        parts[part.transferID, default: [:]][part.number] = part
        return true
    }

    mutating func delete(_ id: TransferID) -> Int64 {
        let revision = (records[id]?.revision ?? tombstones[id] ?? 0) + 1
        records[id] = nil
        parts[id] = nil
        tombstones[id] = revision
        return revision
    }

    mutating func purgeTombstones() -> Int {
        let count = tombstones.count
        tombstones = [:]
        return count
    }
}
