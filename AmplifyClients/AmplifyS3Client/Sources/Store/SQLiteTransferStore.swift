//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// A scope's transfer store in `<base>/awss3transfer_<hash16>.db`.
///
/// Nothing is created until the first call, which creates the directory, takes the file's lock and opens the file; a
/// failed open leaves the store unopened, so the next call tries again. If another holder has the lock, the store keeps
/// its records in memory instead, for its whole life, and says so. It logs each failure to open, read or write, with
/// no key and no path. Its connection is created and used only inside the actor, and no call waits for another task:
/// the lock is taken without waiting, and each statement runs briefly on SQLite.swift's queue.
actor SQLiteTransferStore: TransferStore {
    nonisolated let scope: TransferScope
    nonisolated let location: TransferStoreLocation
    private let homeDirectory: URL
    private var state = State.unopened
    /// The records while memory-only.
    private var memory = TransferTable()

    private enum State {
        case unopened
        case persistent(SQLiteTransferFile)
        case memoryOnly
        case closed
    }

    /// - Parameter homeDirectory: The directory local files are stored relative to.
    init(scope: TransferScope, baseDirectory: URL, homeDirectory: URL = StoredPath.defaultHomeDirectory) {
        self.scope = scope
        self.location = TransferStoreLocation(scope: scope, baseDirectory: baseDirectory)
        self.homeDirectory = homeDirectory
    }

    @discardableResult
    func open() throws -> TransferStoreMode {
        switch state {
        case .persistent:
            return .persistent
        case .memoryOnly:
            return .memoryOnly
        case .closed:
            throw TransferStoreFailure.closed
        case .unopened:
            break
        }
        do {
            guard let file = try SQLiteTransferFile.open(location, scope: scope, home: homeDirectory) else {
                state = .memoryOnly
                log("Another holder has transfer store \(scope.hash16) locked, so this one keeps its transfers in memory.")
                return .memoryOnly
            }
            state = .persistent(file)
            return .persistent
        } catch {
            let failure = error as? S3Error ?? TransferStoreFailure.open(error)
            let detail = Self.describe(error).map { ", \($0)" } ?? ""
            log("\(failure.errorDescription) Store \(scope.hash16)\(detail).")
            throw failure
        }
    }

    func load() throws -> [StoredTransfer] {
        guard let file = try openFile() else {
            return memory.load()
        }
        return try run(TransferStoreFailure.read, "could not read its records") { try file.load() }
    }

    @discardableResult
    func upsert(_ record: TransferRecord) throws -> Bool {
        guard let file = try openFile() else {
            return memory.upsert(record)
        }
        return try run(TransferStoreFailure.save, "could not save transfer \(record.id.stringValue)") {
            try file.upsert(record)
        }
    }

    @discardableResult
    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        guard let file = try openFile() else {
            return memory.upsert(part, revision: revision, updatedAt: updatedAt)
        }
        return try run(TransferStoreFailure.save, "could not save a part of transfer \(part.transferID.stringValue)") {
            try file.upsert(part, revision: revision, updatedAt: updatedAt)
        }
    }

    @discardableResult
    func delete(_ id: TransferID) throws -> Int64 {
        guard let file = try openFile() else {
            return memory.delete(id)
        }
        return try run(TransferStoreFailure.delete, "could not delete transfer \(id.stringValue)") { try file.delete(id) }
    }

    @discardableResult
    func purgeTombstones() throws -> Int {
        guard let file = try openFile() else {
            return memory.purgeTombstones()
        }
        return try run(TransferStoreFailure.purge, "could not purge its tombstones") { try file.purgeTombstones() }
    }

    func close() {
        if case .persistent(let file) = state {
            file.close()
        }
        state = .closed
        memory = TransferTable()
    }

    /// The open file, or `nil` while memory-only; opens the store first.
    private func openFile() throws -> SQLiteTransferFile? {
        try open()
        guard case .persistent(let file) = state else {
            return nil
        }
        return file
    }

    /// Runs `body`, logging a failure and throwing it as `failure` makes it.
    ///
    /// - Parameter action: Reads after "Transfer store <hash16>", such as "could not read its records"; it names no key.
    private func run<Value>(
        _ failure: (Error) -> S3Error,
        _ action: String,
        _ body: () throws -> Value
    ) throws -> Value {
        do {
            return try body()
        } catch {
            log("Transfer store \(scope.hash16) \(action): \(Self.describe(error) ?? "an error").")
            throw failure(error)
        }
    }

    /// For logs: SQLite's result code, the unreadable column, a URL the store can't write, or the error's domain and
    /// code; never a key or a path. `nil` for an `S3Error` with nothing underneath, whose description says it all.
    static func describe(_ error: Error) -> String? {
        if let code = SQLiteTransferFile.resultCode(of: error) {
            return "SQLite error \(code)"
        }
        if let unreadable = error as? UnreadableValue {
            return "an unreadable \(unreadable.column) value"
        }
        if error is UnstorablePath {
            return "a URL that is not an absolute file URL"
        }
        if let s3Error = error as? S3Error {
            return s3Error.underlyingError.flatMap(describe)
        }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    private func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").warn(message)
    }
}
