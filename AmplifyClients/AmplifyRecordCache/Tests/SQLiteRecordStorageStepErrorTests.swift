//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import SQLite
import SQLite3
import XCTest
@testable import AmplifyRecordCache

/// Errors SQLite raises while stepping through a prepared query, such as the "disk I/O error" of a locked device.
final class SQLiteRecordStorageStepErrorTests: XCTestCase {

    /// A failed step is thrown, not trapped (#4482).
    ///
    /// - Given: a storage with partition keys (Kinesis's schema) and one without (Firehose's), each holding two
    ///   records in one stream; a second connection to the file then sets both sizes to `Int64.max`
    /// - When:
    ///    - records are read by stream, so the stream's running size overflows while SQLite steps through the query
    /// - Then:
    ///    - the read throws `RecordCacheError.database`, with SQLite's "integer overflow" `Result.error` as the
    ///      underlying error, instead of trapping in SQLite.swift's `try!`
    ///
    func testGetRecordsByStreamThrowsWhenSQLiteFailsWhileStepping() async throws {
        for maxPartitionKeyLength in [256, nil] {
            let schema = maxPartitionKeyLength == nil ? "without partition keys" : "with partition keys"
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
            addTeardownBlock { try? FileManager.default.removeItem(at: file) }
            let storage = try SQLiteRecordStorage(
                identifier: "test_step_error",
                maxRecords: 1_000,
                cacheMaxBytes: 1_024 * 1_024,
                maxRecordSizeBytes: 10 * 1_024 * 1_024,
                maxBytesPerStream: 10 * 1_024 * 1_024,
                maxPartitionKeyLength: maxPartitionKeyLength,
                connection: Connection(file.path)
            )
            let partitionKey = maxPartitionKeyLength == nil ? nil : "key"
            try await storage.addRecord(RecordInput(streamName: "stream", partitionKey: partitionKey, data: Data([1])))
            try await storage.addRecord(RecordInput(streamName: "stream", partitionKey: partitionKey, data: Data([2])))
            // `addRecord` refuses such sizes, so a second connection to the file writes them.
            try Connection(file.path).run("UPDATE records SET data_size = ?", Int64.max)

            do {
                _ = try await storage.getRecordsByStream(afterIdByStream: [:])
                XCTFail("Expected RecordCacheError.database \(schema)")
            } catch let RecordCacheError.database(_, _, underlyingError) {
                guard case let .error(message, code, _)? = underlyingError as? SQLite.Result else {
                    XCTFail("Expected SQLite.Result.error \(schema), got \(String(describing: underlyingError))")
                    continue
                }
                XCTAssertEqual(message, "integer overflow", schema)
                XCTAssertEqual(code, SQLITE_ERROR, schema)
            }
        }
    }
}
