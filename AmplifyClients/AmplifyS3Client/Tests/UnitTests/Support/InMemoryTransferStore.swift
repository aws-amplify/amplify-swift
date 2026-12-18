//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A transfer store that keeps its records in a `TransferTable`, under the same rules as the SQLite store; coordinator
/// tests use it in place of one, and the store's contract tests run on it.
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
