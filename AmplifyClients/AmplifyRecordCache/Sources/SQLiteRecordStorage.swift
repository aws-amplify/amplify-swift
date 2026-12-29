//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import CryptoKit
import Foundation
@preconcurrency import SQLite

/// Uses actor for thread-safe access (Swift's recommended approach)
package actor SQLiteRecordStorage: RecordStorage {
    private let database: Connection
    private let cacheMaxBytes: Int64
    private let maxRecords: Int
    private let maxRecordSizeBytes: Int64
    private let maxBytesPerStream: Int64
    private let maxPartitionKeyLength: Int?
    private let hasPartitionKey: Bool
    private var cachedSize: Int64 = 0

    // Table and columns
    private static let records = Table("records")
    private static let id = Expression<Int64>("id")
    private static let streamName = Expression<String>("stream_name")
    private static let partitionKey = Expression<String>("partition_key")
    private static let data = Expression<Data>("data")
    private static let dataSize = Expression<Int>("data_size")
    private static let retryCount = Expression<Int>("retry_count")
    private static let createdAt = Expression<Double>("created_at")

    /// - Parameters:
    ///   - dbPrefix: Prefix for the database file name (e.g. "kinesis_records" or "firehose_records")
    ///   - identifier: Region or unique identifier appended to the database file name
    ///   - cacheIdentifier: A caller-chosen name for a cache of its own within `identifier`, or `nil` for the
    ///     file every client of `identifier` shares (see `fileName(dbPrefix:identifier:cacheIdentifier:)`)
    ///   - maxRecords: Maximum number of records per stream per batch
    ///   - cacheMaxBytes: Maximum total cache size in bytes
    ///   - maxRecordSizeBytes: Maximum size of a single record in bytes
    ///   - maxBytesPerStream: Maximum total payload size per batch in bytes
    ///   - maxPartitionKeyLength: Maximum partition key length in Unicode scalars, or nil if no partition key
    ///   - connection: Optional database connection (for testing)
    package init(
        dbPrefix: String = "kinesis_records",
        identifier: String,
        cacheIdentifier: String? = nil,
        maxRecords: Int,
        cacheMaxBytes: Int64,
        maxRecordSizeBytes: Int64,
        maxBytesPerStream: Int64,
        maxPartitionKeyLength: Int? = nil,
        connection: Connection? = nil
    ) throws {
        self.identifier = identifier
        self.maxRecords = maxRecords
        self.cacheMaxBytes = cacheMaxBytes
        self.maxRecordSizeBytes = maxRecordSizeBytes
        self.maxBytesPerStream = maxBytesPerStream
        self.maxPartitionKeyLength = maxPartitionKeyLength
        self.hasPartitionKey = maxPartitionKeyLength != nil

        let db = try connection ?? Self.createFileConnection(
            dbPrefix: dbPrefix,
            identifier: identifier,
            cacheIdentifier: cacheIdentifier
        )
        self.database = db

        try Self.setupSchema(on: db, hasPartitionKey: hasPartitionKey)
        let size = try Self.wrapDatabaseError {
            try db.scalar(Self.records.select(Self.dataSize.sum)) ?? 0
        }
        self.cachedSize = Int64(size)
    }

    /// Keep backward-compatible convenience init for existing Kinesis usage
    private let identifier: String

    /// The database file's name.
    ///
    /// With no cache identifier it is `<prefix>_<identifier>.db`: the file every client of the region shares, as
    /// before the option existed, so existing caches are kept. With one it is `<prefix>_<identifier>_<hash>.db`,
    /// where the hash is the SHA-256, in lowercase hex, of the cache identifier in Unicode's canonical decomposed
    /// form (NFD): identifiers that compare equal as `String`s name one file, whichever form they were typed in.
    /// The caller's string never reaches the file system, so any characters are safe, and identifiers that differ
    /// only in case name different files even on a case-insensitive volume. The hash is unsalted: it keeps odd
    /// characters out of the file name, and does not hide a guessable identifier from someone who can list the
    /// directory.
    ///
    /// - Throws: `RecordCacheError.validation` for an empty cache identifier.
    package static func fileName(dbPrefix: String, identifier: String, cacheIdentifier: String?) throws -> String {
        guard let cacheIdentifier else {
            return "\(dbPrefix)_\(identifier).db"
        }
        guard !cacheIdentifier.isEmpty else {
            throw RecordCacheError.validation(
                "The cache identifier is empty.",
                "Pass a non-empty cache identifier, or none to use the cache the region's clients share."
            )
        }
        // Canonical form first: `==` on `String` ignores the normalization form, and so must the file. The
        // decomposed form, since Foundation's composed mapping leaves some equal strings apart (Hangul).
        let canonical = cacheIdentifier.decomposedStringWithCanonicalMapping
        let hash = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(dbPrefix)_\(identifier)_\(hash).db"
    }

    private static func createFileConnection(
        dbPrefix: String,
        identifier: String,
        cacheIdentifier: String?
    ) throws -> Connection {
        let fileName = try fileName(dbPrefix: dbPrefix, identifier: identifier, cacheIdentifier: cacheIdentifier)
        guard let path = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else {
            throw RecordCacheError.database(
                "Failed to locate application support directory",
                defaultRecoverySuggestion
            )
        }

        let dbPath = path.appendingPathComponent(fileName).path
        return try wrapDatabaseError {
            try Connection(dbPath)
        }
    }

    /// Sets up the database schema (tables and indices)
    private static func setupSchema(on connection: Connection, hasPartitionKey: Bool) throws {
        try wrapDatabaseError {
            if hasPartitionKey {
                try connection.run(records.create(ifNotExists: true) { table in
                    table.column(id, primaryKey: .autoincrement)
                    table.column(streamName)
                    table.column(partitionKey)
                    table.column(data)
                    table.column(dataSize)
                    table.column(retryCount, defaultValue: 0)
                    table.column(createdAt, defaultValue: Date().timeIntervalSince1970)
                })
            } else {
                try connection.run(records.create(ifNotExists: true) { table in
                    table.column(id, primaryKey: .autoincrement)
                    table.column(streamName)
                    table.column(data)
                    table.column(dataSize)
                    table.column(retryCount, defaultValue: 0)
                    table.column(createdAt, defaultValue: Date().timeIntervalSince1970)
                })
            }

            try connection.execute("CREATE INDEX IF NOT EXISTS idx_stream_id ON records (stream_name, id)")
            try connection.execute("CREATE INDEX IF NOT EXISTS idx_data_size ON records (data_size)")
        }
    }

    package func addRecord(_ input: RecordInput) throws {
        // Validate partition key if this storage requires one
        if hasPartitionKey {
            guard let pk = input.partitionKey else {
                throw RecordCacheError.validation(
                    "Partition key is required",
                    "Provide a partition key between 1 and \(maxPartitionKeyLength!) characters."
                )
            }
            let partitionKeyScalarCount = pk.unicodeScalars.count
            if partitionKeyScalarCount == 0 || partitionKeyScalarCount > maxPartitionKeyLength! {
                throw RecordCacheError.validation(
                    "Partition key length \(partitionKeyScalarCount) is outside the allowed range of 1–\(maxPartitionKeyLength!) characters",
                    "Use a partition key between 1 and \(maxPartitionKeyLength!) characters."
                )
            }
        }

        // Validate per-record size limit
        if Int64(input.dataSize) > maxRecordSizeBytes {
            throw RecordCacheError.validation(
                "Record size \(input.dataSize) bytes exceeds the maximum of \(maxRecordSizeBytes) bytes",
                "Reduce the size of the data so it does not exceed \(maxRecordSizeBytes) bytes."
            )
        }

        // Check cache size limit before adding
        if cachedSize + Int64(input.dataSize) > cacheMaxBytes {
            throw RecordCacheError.limitExceeded(
                "Cache size limit exceeded: \(cachedSize + Int64(input.dataSize)) bytes > \(cacheMaxBytes) bytes",
                "Call flush() to send cached records or increase the cacheMaxBytes option."
            )
        }

        let insert: Insert
        if hasPartitionKey {
            insert = Self.records.insert(
                Self.streamName <- input.streamName,
                Self.partitionKey <- (input.partitionKey ?? ""),
                Self.data <- input.data,
                Self.dataSize <- input.dataSize,
                Self.retryCount <- 0,
                Self.createdAt <- Date().timeIntervalSince1970
            )
        } else {
            insert = Self.records.insert(
                Self.streamName <- input.streamName,
                Self.data <- input.data,
                Self.dataSize <- input.dataSize,
                Self.retryCount <- 0,
                Self.createdAt <- Date().timeIntervalSince1970
            )
        }

        _ = try Self.wrapDatabaseError {
            try database.run(insert)
        }
        cachedSize += Int64(input.dataSize)
    }

    package func getRecordsByStream(afterIdByStream: [String: Int64] = [:]) throws -> [[Record]] {
        try Self.wrapDatabaseError {
            // Build per-stream WHERE clauses
            let streamFilter: String
            if afterIdByStream.isEmpty {
                streamFilter = ""
            } else {
                let conditions = afterIdByStream.map { _ in
                    "NOT (stream_name = ? AND id <= ?)"
                }.joined(separator: " AND ")
                streamFilter = "WHERE \(conditions)"
            }

            let partitionKeySelect = hasPartitionKey ? "partition_key," : ""
            let query = """
                SELECT id, stream_name, \(partitionKeySelect) data, data_size, retry_count, created_at
                FROM (
                    SELECT *,
                           ROW_NUMBER() OVER (PARTITION BY stream_name ORDER BY id) as rn,
                           SUM(data_size) OVER (PARTITION BY stream_name ORDER BY id) as running_size
                    FROM records
                    \(streamFilter)
                )
                WHERE rn <= ? AND running_size <= ?
                ORDER BY stream_name, id
                """

            // Bind per-stream after-id filters
            var bindings: [Binding?] = afterIdByStream.flatMap { streamName, afterId in
                [streamName as Binding?, afterId as Binding?]
            }
            bindings.append(maxRecords as Binding?)
            bindings.append(maxBytesPerStream as Binding?)

            var recordsByStream: [String: [Record]] = [:]

            let expectedColumns = hasPartitionKey ? 7 : 6
            // Not for-in: SQLite.swift's `next()` uses `try!`, so a failed step would crash instead of throwing.
            let statement = try database.prepare(query, bindings)
            while let row = try statement.failableNext() {
                guard row.count >= expectedColumns else {
                    throw RecordCacheError.database(
                        "Unexpected row format: expected \(expectedColumns) columns, got \(row.count)",
                        defaultRecoverySuggestion
                    )
                }

                if hasPartitionKey {
                    guard let id = row[0] as? Int64,
                          let streamName = row[1] as? String,
                          let partitionKey = row[2] as? String,
                          let blob = row[3] as? SQLite.Blob,
                          let retryCount = row[5] as? Int64,
                          let createdAt = row[6] as? Double else {
                        throw RecordCacheError.database(
                            "Failed to parse record from database",
                            defaultRecoverySuggestion
                        )
                    }

                    let record = Record(
                        id: id,
                        streamName: streamName,
                        partitionKey: partitionKey,
                        data: Data(blob.bytes),
                        retryCount: Int(retryCount),
                        createdAt: Date(timeIntervalSince1970: createdAt)
                    )
                    recordsByStream[record.streamName, default: []].append(record)
                } else {
                    guard let id = row[0] as? Int64,
                          let streamName = row[1] as? String,
                          let blob = row[2] as? SQLite.Blob,
                          let retryCount = row[4] as? Int64,
                          let createdAt = row[5] as? Double else {
                        throw RecordCacheError.database(
                            "Failed to parse record from database",
                            defaultRecoverySuggestion
                        )
                    }

                    let record = Record(
                        id: id,
                        streamName: streamName,
                        partitionKey: nil,
                        data: Data(blob.bytes),
                        retryCount: Int(retryCount),
                        createdAt: Date(timeIntervalSince1970: createdAt)
                    )
                    recordsByStream[record.streamName, default: []].append(record)
                }
            }

            return Array(recordsByStream.values)
        }
    }

    package func deleteRecords(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }

        try Self.wrapDatabaseError {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            let sql = "DELETE FROM records WHERE id IN (\(placeholders))"

            let statement = try database.prepare(sql)
            try statement.run(ids.map { $0 as Binding })
        }

        try resetCacheSizeFromDb()
    }

    package func incrementRetryCount(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }

        try Self.wrapDatabaseError {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            let sql = "UPDATE records SET retry_count = retry_count + 1 WHERE id IN (\(placeholders))"

            let statement = try database.prepare(sql)
            try statement.run(ids.map { $0 as Binding })
        }
    }

    /// See `RecordStorage.maxRecordId()`.
    package func maxRecordId() throws -> Int64? {
        try Self.wrapDatabaseError {
            try database.scalar(Self.records.select(Self.id.max))
        }
    }

    /// See `RecordStorage.deleteRecords(upTo:)`.
    package func deleteRecords(upTo id: Int64) throws {
        try Self.wrapDatabaseError {
            _ = try database.run(Self.records.filter(Self.id <= id).delete())
        }
        try resetCacheSizeFromDb()
    }

    package func clearRecords() throws -> Int {
        let count = try Self.wrapDatabaseError {
            let count = try database.scalar(Self.records.count)
            try database.run(Self.records.delete())
            return count
        }
        cachedSize = 0
        return count
    }

    package func getCurrentCacheSize() throws -> Int64 {
        return cachedSize
    }

    /// Resets the cached size by recalculating from the database
    private func resetCacheSizeFromDb() throws {
        let size = try Self.wrapDatabaseError {
            try database.scalar(Self.records.select(Self.dataSize.sum)) ?? 0
        }
        cachedSize = Int64(size)
    }

    /// Wraps a throwing closure so that any non-RecordCacheError is converted
    /// to `.database` with the underlying SQLite error attached.
    private static func wrapDatabaseError<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let error as RecordCacheError {
            throw error
        } catch {
            throw RecordCacheError.database(
                "A database error occurred",
                defaultRecoverySuggestion,
                error
            )
        }
    }
}
