//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation
@preconcurrency import SQLite

/// Finds the scope a background `URLSession` identifier names. The identifier carries only the scope's `hash16`, which
/// can't be inverted, so the scope comes from this process's registry, or else from the `meta` row of the store the
/// hash names.
enum TransferStoreLookup {
    /// The scope `identifier` names, from the registry or else from its store; `nil` if it is malformed, or if no
    /// coordinator or live client context has its scope and its store is missing or can't be read now.
    ///
    /// - `identifier` is untrusted. It names a store only if it is `AmplifyS3Client.backgroundSessionIdentifierPrefix`
    ///   followed by exactly 16 lowercase hex characters, which is checked before any path is built from it.
    /// - A scope with a coordinator in `dependencies.registry`, or a live client context registered for it, answers
    ///   with no file I/O.
    /// - Otherwise the store at `<base>/awss3transfer_<hash16>.db` answers, if its `meta` row names a scope with that
    ///   hash; see `readScope(of:hash16:afterSnapshot:)`. If it doesn't, the registry is asked again, since a client or
    ///   coordinator made meanwhile may be creating the store.
    /// - `nil` means the identifier isn't this client's when it has another form, or names no scope of the registry
    ///   and no store, or a store not created yet. It means the store can't be read now when the store is there but
    ///   can't be opened, stays locked against reading past `busyTimeout`, is damaged, holds another scope, or was
    ///   written by a newer version. Those are logged as warnings, and a store that is missing or not created yet at
    ///   debug, with the hash, never the bucket or a path.
    /// - It takes no lease: it can't lease a scope before it knows it.
    static func scope(forBackgroundSessionIdentifier identifier: String, dependencies: ClientDependencies) async
        -> TransferScope? {
        await scope(forBackgroundSessionIdentifier: identifier, dependencies: dependencies, afterSnapshot: {})
    }

    /// `scope(forBackgroundSessionIdentifier:dependencies:)` for a `handleBackgroundEvents(identifier:)` call, which
    /// waits out another connection's lock on the store for up to `backgroundEventsBusyTimeout`, as a coordinator's
    /// store does, in place of `busyTimeout`: the call waits up to 20 s anyway, and a connection that rebuilds the WAL
    /// index of a store a killed app left with a long WAL can hold its lock for longer than `busyTimeout`.
    static func backgroundEventsScope(
        forBackgroundSessionIdentifier identifier: String,
        dependencies: ClientDependencies
    ) async -> TransferScope? {
        await scope(forBackgroundSessionIdentifier: identifier, dependencies: dependencies, busyTimeout: backgroundEventsBusyTimeout) {}
    }

    /// `scope(forBackgroundSessionIdentifier:dependencies:)`, running `afterSnapshot` as `readScope` does; tests change
    /// the registry there.
    static func scope(
        forBackgroundSessionIdentifier identifier: String,
        dependencies: ClientDependencies,
        afterSnapshot: () -> Void
    ) async -> TransferScope? {
        await scope(forBackgroundSessionIdentifier: identifier, dependencies: dependencies, busyTimeout: busyTimeout, afterSnapshot: afterSnapshot)
    }

    /// The lookup, waiting out a lock on the store for up to `busyTimeout`.
    private static func scope(
        forBackgroundSessionIdentifier identifier: String,
        dependencies: ClientDependencies,
        busyTimeout: TimeInterval,
        afterSnapshot: () -> Void
    ) async -> TransferScope? {
        guard let hash16 = hash16(of: identifier) else {
            return nil
        }
        let registry = dependencies.registry
        if let scope = registry.scope(withHash16: hash16.stringValue) {
            return scope
        }
        let location = storeLocation(of: hash16, dependencies: dependencies)
        do {
            return try read(location.storeFile, hash16: hash16.stringValue, busyTimeout: busyTimeout, afterSnapshot: afterSnapshot)
        } catch {
            if let scope = registry.scope(withHash16: hash16.stringValue) {
                return scope
            }
            log(error, hash16: hash16.stringValue)
            return nil
        }
    }

    /// Where the store `hash16` names is: in `dependencies.baseDirectory`, or in the default base directory if it is
    /// `nil`, as a coordinator built from the same dependencies keeps it.
    static func storeLocation(of hash16: TransferScope.Hash16, dependencies: ClientDependencies) -> TransferStoreLocation {
        TransferStoreLocation(hash16: hash16, baseDirectory: dependencies.baseDirectory ?? TransferStoreLocation.defaultBaseDirectory)
    }

    /// The 16 lowercase hex characters after this client's prefix, if `identifier` is exactly those two.
    static func hash16(of identifier: String) -> TransferScope.Hash16? {
        let prefix = AmplifyS3Client.backgroundSessionIdentifierPrefix.utf8
        let bytes = identifier.utf8
        guard bytes.starts(with: prefix) else {
            return nil
        }
        return TransferScope.Hash16(utf8: bytes.dropFirst(prefix.count))
    }

    /// The scope the `meta` row of the store at `file` names, if it has the hash `hash16` and this version can read the
    /// store; otherwise `nil`, logged.
    ///
    /// It reads the store as its coordinator, of this process or another, may hold it: without its lock, read-only,
    /// and through a live writer's WAL. It creates no directory or file, but for the `-wal` and `-shm` that an older
    /// system SQLite may create while a coordinator turns WAL on, and changes no store data, protection class or backup
    /// flag; like any SQLite reader, it may rewrite the store's `-shm`. It reads briefly on the calling task: a lock
    /// against reading fails it once `busyTimeout` has passed. Tests call it from threads, and change the store in
    /// `afterSnapshot`, which runs once the way to read it is chosen.
    static func readScope(of file: URL, hash16: String, afterSnapshot: () -> Void = {}) -> TransferScope? {
        do {
            return try read(file, hash16: hash16, busyTimeout: busyTimeout, afterSnapshot: afterSnapshot)
        } catch {
            log(error, hash16: hash16)
            return nil
        }
    }

    /// The scope the store names, read in the way a snapshot of it calls for. If that read fails and the store's
    /// header or WAL files have changed since, as when a coordinator turns WAL on or opens the store meanwhile, it is
    /// read once more, as it is then.
    private static func read(_ file: URL, hash16: String, busyTimeout: TimeInterval, afterSnapshot: () -> Void) throws -> TransferScope {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw LookupFailure.missing
        }
        let snapshot = try StoreSnapshot(of: file)
        afterSnapshot()
        do {
            return try read(file, as: snapshot, hash16: hash16, busyTimeout: busyTimeout)
        } catch {
            let now = try StoreSnapshot(of: file)
            guard now != snapshot else {
                throw error
            }
            return try read(file, as: now, hash16: hash16, busyTimeout: busyTimeout)
        }
    }

    private static func read(_ file: URL, as snapshot: StoreSnapshot, hash16: String, busyTimeout: TimeInterval) throws -> TransferScope {
        let connection = try openReadOnly(file, as: snapshot, busyTimeout: busyTimeout)
        let version = try TransferStoreSchema.userVersion(of: connection)
        guard version <= Int64(TransferStoreSchema.migrations.count) else {
            throw LookupFailure.newerVersion
        }
        guard version >= 1 else {
            throw LookupFailure.notAStore
        }
        guard let row = try connection.prepare("SELECT bucket, region, cache_identifier FROM meta WHERE id = 1").failableNext() else {
            throw LookupFailure.notCreated
        }
        guard let bucket = row[0] as? String else {
            throw UnreadableValue(column: "bucket")
        }
        guard let region = row[1] as? String else {
            throw UnreadableValue(column: "region")
        }
        // As `TransferStoreSchema.checkMeta` reads it, so the scope is the one a coordinator opens the store for.
        let cacheIdentifier = (row[2] as? Blob).map { String(decoding: $0.bytes, as: UTF8.self) }
        let scope = TransferScope(bucket: bucket, region: region, cacheIdentifier: cacheIdentifier)
        guard scope.hash16 == hash16 else {
            throw LookupFailure.otherScope
        }
        return scope
    }

    /// What the way to read a store is chosen from: its header, and which of its WAL files exist.
    private struct StoreSnapshot: Equatable {
        let header: [UInt8]
        let hasWAL: Bool
        let hasSharedMemory: Bool

        init(of file: URL) throws {
            self.header = try TransferStoreLookup.databaseHeader(of: file)
            self.hasWAL = FileManager.default.fileExists(atPath: file.path + "-wal")
            self.hasSharedMemory = FileManager.default.fileExists(atPath: file.path + "-shm")
        }
    }

    /// A read-only connection to the store at `file`, as `snapshot` says it is, that changes no store data and waits
    /// out a lock for up to `busyTimeout`.
    ///
    /// SQLite reads a store in WAL mode through its `-wal` and `-shm` files. Without them, what a read-only connection
    /// does depends on the SQLite: upstream SQLite creates both in a writable directory, as an older system SQLite may,
    /// and macOS 26's (3.51) fails the open. So a store is read through them, beside any live writer, only if both
    /// exist, as they do for a store open elsewhere, left by a killed app, or closed by an SQLite that keeps its WAL
    /// files, as macOS 26's does. One not in WAL mode with neither, as a coordinator's first open leaves it until it
    /// turns WAL on, is read with SQLite's locks: a writer's exclusive lock fails the read once `busyTimeout` has
    /// passed. Any other store has no WAL in use, so its file holds every commit, and it is read as immutable, which
    /// uses neither file and takes no lock.
    private static func openReadOnly(_ file: URL, as snapshot: StoreSnapshot, busyTimeout: TimeInterval) throws -> Connection {
        let header = snapshot.header
        guard !header.isEmpty else {
            throw LookupFailure.notCreated
        }
        guard header.count == 100, header.starts(with: headerStart) else {
            throw LookupFailure.notAStore
        }
        // Byte 19, the read version, is 1 for a rollback journal and 2 for WAL.
        let readsWithLocks = snapshot.hasWAL ? snapshot.hasSharedMemory : !snapshot.hasSharedMemory && header[19] == 1
        let uri = URL(fileURLWithPath: file.path, isDirectory: false).absoluteString + (readsWithLocks ? "?mode=ro" : "?immutable=1")
        let connection = try Connection(.uri(uri), readonly: true)
        connection.usesExtendedErrorCodes = true
        connection.busyTimeout = busyTimeout
        return connection
    }

    /// How long a read waits out another connection's lock, such as SQLite's while it rebuilds a store's WAL index on a
    /// first open, or checkpoints the WAL as the last connection closes.
    private static let busyTimeout: TimeInterval = 0.1

    /// How long a `handleBackgroundEvents(identifier:)` call's read waits out such a lock: as long as a coordinator's
    /// store connection does.
    static let backgroundEventsBusyTimeout: TimeInterval = 2

    /// The start of SQLite's 100-byte database header.
    private static let headerStart = Array("SQLite format 3\u{0}".utf8)

    /// The first 100 bytes of `file`, or all of a shorter one.
    private static func databaseHeader(of file: URL) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try Array(handle.read(upToCount: 100) ?? Data())
    }

    /// Why a store names no scope.
    private enum LookupFailure: Error {
        case missing
        /// An empty file, or a store migrated without its `meta` row: a coordinator is creating it, or stopped before
        /// it was done. Either way it holds no transfer.
        case notCreated
        /// Not an SQLite database, or at no version this client writes.
        case notAStore
        case newerVersion
        /// Its `meta` row names a scope with another hash: the file was renamed, or copied from another store.
        case otherScope
    }

    /// Logs why the store `hash16` names gave no scope: at debug if it holds no transfer, else as a warning.
    private static func log(_ error: Error, hash16: String) {
        let logger = AmplifyLogging.logger(for: "AmplifyS3Client")
        let noClient = "and no client or transfer in this process has its bucket."
        switch error as? LookupFailure {
        case .missing: logger.debug("Transfer store \(hash16) of a background session doesn't exist, \(noClient)")
        case .notCreated: logger.debug("Transfer store \(hash16) of a background session isn't created yet, \(noClient)")
        default: logger.warn("Transfer store \(hash16) of a background session could not be read: \(describe(error)).")
        }
    }

    /// For logs: never the bucket, a key or a path.
    private static func describe(_ error: Error) -> String {
        switch error as? LookupFailure {
        case .missing: "it doesn't exist"
        case .notCreated: "it isn't created yet"
        case .notAStore: "its file is damaged, or is not a transfer store"
        case .newerVersion: "a newer version of AmplifyS3Client wrote it"
        case .otherScope: "it is another bucket's, region's or cacheIdentifier's store"
        case nil: SQLiteTransferStore.describe(error) ?? "an error"
        }
    }
}
