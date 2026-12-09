//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest
@testable import AmplifyRecordCache

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AutoFlushSchedulerTests: XCTestCase, @unchecked Sendable {

    var mockStorage: MockRecordStorage!
    var mockSender: MockRecordSender!
    var recordClient: RecordClient!
    var scheduler: AutoFlushScheduler!

    override func setUp() async throws {
        try await super.setUp()
        mockStorage = MockRecordStorage()
        mockSender = MockRecordSender()
        recordClient = RecordClient(
            sender: mockSender,
            storage: mockStorage
        )
    }

    override func tearDown() async throws {
        await scheduler?.disable()
        scheduler = nil
        recordClient = nil
        mockSender = nil
        mockStorage = nil
        try await super.tearDown()
    }

    /// - Given: a scheduler with a 1-second interval over a mock storage
    /// - When: it is started and runs for 2.5 seconds
    /// - Then:
    ///    - it has flushed exactly twice
    func testStartShouldBeginPeriodicFlushing() async throws {
        // Given
        let interval: TimeInterval = 1
        scheduler = AutoFlushScheduler(interval: interval, recordClient: recordClient)

        // When
        await scheduler.start()
        try await Task.sleep(nanoseconds: 2_500_000_000) // 2.5s
        await scheduler.disable()

        // Then - should have called getRecordsByStream at least 2 times (flush calls it)
        let callCount = await mockStorage.getRecordsByStreamCallCount
        XCTAssertEqual(
            callCount,
            2,
            "Should flush exactly 2 times in 2.5 seconds with 1 second interval"
        )
    }

    /// - Given: a scheduler with a 1-second interval over a mock storage
    /// - When: it runs for 1.5 seconds, is disabled, and 2 more seconds pass
    /// - Then:
    ///    - it flushed exactly once before being disabled, and never after
    func testDisableShouldStopPeriodicFlushing() async throws {
        // Given
        let interval: TimeInterval = 1
        scheduler = AutoFlushScheduler(interval: interval, recordClient: recordClient)

        // When
        await scheduler.start()
        try await Task.sleep(nanoseconds: 1_500_000_000) // 1.5s
        await scheduler.disable()

        let countAfterDisable = await mockStorage.getRecordsByStreamCallCount
        try await Task.sleep(nanoseconds: 2_000_000_000) // 2s

        // Then - should have flushed exactly 1 time, no more after disable
        XCTAssertEqual(
            countAfterDisable,
            1,
            "Should flush exactly 1 time in 1.5 seconds"
        )
        let finalCount = await mockStorage.getRecordsByStreamCallCount
        XCTAssertEqual(
            finalCount,
            1,
            "Should not flush after disable"
        )
    }

    /// - Given: a scheduler with a 1-second interval that has been running for 0.5 seconds
    /// - When: it is started again and runs for 1.5 more seconds
    /// - Then:
    ///    - it has flushed exactly once: the restart cancelled the first job and started the interval again
    func testStartShouldCancelPreviousJobAndRestart() async throws {
        // Given
        let interval: TimeInterval = 1
        scheduler = AutoFlushScheduler(interval: interval, recordClient: recordClient)

        // When
        await scheduler.start()
        try await Task.sleep(nanoseconds: 500_000_000) // 0.5s
        await scheduler.start() // Restart - should cancel previous job
        try await Task.sleep(nanoseconds: 1_500_000_000) // 1.5s
        await scheduler.disable()

        // Then - should flush exactly 1 time (from the restarted scheduler)
        let callCount = await mockStorage.getRecordsByStreamCallCount
        XCTAssertEqual(
            callCount,
            1,
            "Should flush exactly 1 time after restart"
        )
    }
}

// MARK: - Mock Record Storage

/// Mock storage that tracks operations
actor MockRecordStorage: RecordStorage {
    var addRecordCallCount = 0
    var getRecordsByStreamCallCount = 0
    var deleteRecordsCallCount = 0
    var clearRecordsCallCount = 0

    /// What every read returns, as one stream's records: none unless a test gives some.
    private let records: [Record]
    /// What `deleteRecords(upTo:)` throws, if anything.
    private let discardError: Error?
    /// What `incrementRetryCount(ids:)` throws, if anything.
    private let retryUpdateError: Error?

    init(records: [Record] = [], discardError: Error? = nil, retryUpdateError: Error? = nil) {
        self.records = records
        self.discardError = discardError
        self.retryUpdateError = retryUpdateError
    }

    func addRecord(_ input: RecordInput) throws {
        addRecordCallCount += 1
    }

    func getRecordsByStream(afterIdByStream: [String: Int64]) throws -> [[Record]] {
        getRecordsByStreamCallCount += 1
        let pending = records.filter { $0.id > afterIdByStream[$0.streamName, default: .min] }
        return pending.isEmpty ? [] : [pending]
    }

    func deleteRecords(ids: [Int64]) throws {
        deleteRecordsCallCount += 1
    }

    func maxRecordId() throws -> Int64? {
        records.map(\.id).max()
    }

    func deleteRecords(upTo id: Int64) throws {
        deleteRecordsCallCount += 1
        if let discardError {
            throw discardError
        }
    }

    func incrementRetryCount(ids: [Int64]) throws {
        if let retryUpdateError {
            throw retryUpdateError
        }
    }

    func clearRecords() throws -> Int {
        clearRecordsCallCount += 1
        return 0
    }

    func getCurrentCacheSize() throws -> Int64 {
        return 0
    }
}

final class MockRecordSender: RecordSender {
    func putRecords(streamName: String, records: [Record]) async throws -> PutRecordsResponse {
        return PutRecordsResponse(successfulIds: [], retryableIds: [], failedIds: [])
    }
}
