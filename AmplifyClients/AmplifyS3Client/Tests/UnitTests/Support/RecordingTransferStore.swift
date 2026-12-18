//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A store that keeps its records as `InMemoryTransferStore` does, holding its file, and records every write it is
/// given, its parts' included, in order, saved or not. It fails the record upserts `failing` picks, as a store whose
/// disk is full would, and while `locked` holds `true` it can't be opened: every call throws, and records nothing, as
/// a store whose file is protected until the device is first unlocked does. Unlike `InMemoryTransferStore`, it can
/// still be read once closed, so a test can read it after its coordinator has drained.
actor RecordingTransferStore: TransferStore {
    enum Write: Equatable {
        case upsert(TransferRecord)
        case part(PartRecord, revision: Int64)
        case delete(TransferID)
    }

    private var table = TransferTable()
    private let failing: @Sendable (TransferRecord) -> Bool
    private let locked: Locked<Bool>?
    private(set) var writes: [Write] = []
    /// How many times its records were read.
    private(set) var loadCount = 0

    init(failing: @escaping @Sendable (TransferRecord) -> Bool = { _ in false }, locked: Locked<Bool>? = nil) {
        self.failing = failing
        self.locked = locked
    }

    /// Holds `records` and their `parts`, as an earlier launch left them, without logging them as writes. Each part was
    /// written when its record was, so it keeps the record's date.
    func seed(_ records: [TransferRecord], parts: [PartRecord] = []) {
        for record in records {
            _ = table.upsert(record)
        }
        for part in parts {
            guard let record = table.load().first(where: { $0.record.id == part.transferID })?.record else {
                continue
            }
            _ = table.upsert(part, revision: record.revision + 1, updatedAt: record.updatedAt)
        }
    }

    /// The records it holds, with their parts, as a load gives them, without counting a load.
    var records: [StoredTransfer] {
        table.load()
    }

    /// The records a load would return now, oldest first, without counting it as a load.
    var stored: [TransferRecord] {
        table.load().map(\.record)
    }

    /// The records upserted, in order.
    var upserts: [TransferRecord] {
        writes.compactMap { write in
            guard case .upsert(let record) = write else {
                return nil
            }
            return record
        }
    }

    /// Each write as "upsert <revision> <state>", "part <number> <revision>" or "delete".
    var log: [String] {
        writes.map { write in
            switch write {
            case .upsert(let record):
                "upsert \(record.revision) \(record.state.storedName)"
            case .part(let part, let revision):
                "part \(part.number) \(revision)"
            case .delete:
                "delete"
            }
        }
    }

    func open() throws -> TransferStoreMode {
        try checkUnlocked()
        return .persistent
    }

    func load() throws -> [StoredTransfer] {
        try checkUnlocked()
        loadCount += 1
        return table.load()
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        try checkUnlocked()
        writes.append(.upsert(record))
        if failing(record) {
            throw TransferStoreFailure.save(FixtureError())
        }
        return table.upsert(record)
    }

    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        try checkUnlocked()
        writes.append(.part(part, revision: revision))
        return table.upsert(part, revision: revision, updatedAt: updatedAt)
    }

    func delete(_ id: TransferID) throws -> Int64 {
        try checkUnlocked()
        writes.append(.delete(id))
        return table.delete(id)
    }

    func purgeTombstones() throws -> Int {
        try checkUnlocked()
        return table.purgeTombstones()
    }

    func close() {}

    private func checkUnlocked() throws {
        if locked?.value == true {
            throw TransferStoreFailure.open(FixtureError())
        }
    }
}
