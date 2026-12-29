//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest
@testable @_spi(WebSocket) import AWSPluginsCore

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class RetryWithJitterTests: XCTestCase, @unchecked Sendable {
    struct TestError: Error {
        let message: String
    }

    func testNext_returnDistinctValues() async {
        let retryWithJitter = RetryWithJitter()
        var values = Set<UInt>()
        for _ in 0 ..< 20 {
            await values.insert(retryWithJitter.next())
        }
        XCTAssert(values.count > 10)
    }

    func testNext_doNotBreachMaxCap() async {
        let max: UInt = 100_000
        let retryWithJitter = RetryWithJitter(max: max)
        var values = Set<UInt>()
        for _ in 0 ..< 50 {
            await values.insert(retryWithJitter.next())
        }
        XCTAssert(values.allSatisfy { $0 < max})
    }

    /// Verifies that a long outage, with many retries and no `reset()`, does not overflow the backoff.
    ///
    /// - Given: A `RetryWithJitter` with the default base and cap
    /// - When: `next()` is called 100 times in a row
    /// - Then: Every interval is below the cap, and the retry count stops where the limit reaches the cap
    func testNext_manyRetriesWithoutReset_doNotBreachMaxCap() async {
        let max: UInt = 6_400
        let retryWithJitter = RetryWithJitter()
        var values = [UInt]()
        for _ in 0 ..< 100 {
            await values.append(retryWithJitter.next())
        }
        XCTAssert(values.allSatisfy { $0 < max })
        // 25 ms * 2^8 is the 6,400 ms cap.
        let retryCount = await retryWithJitter.retryCount
        XCTAssertEqual(retryCount, 8)
    }

    func testExecute_operationFailed_retryToMaxRetryCount() async {
        let maxRetryCount = 3
        let retryAttempts = expectation(description: "Total retry attempts")
        retryAttempts.expectedFulfillmentCount = maxRetryCount
        let failedWithExceedMaxRetryCountError =
            expectation(description: "Execute should be failed with exceedMaxRetryCount error")
        do {
            try await RetryWithJitter.execute(maxRetryCount: UInt(maxRetryCount)) {
                retryAttempts.fulfill()
                throw TestError(message: "Failed operation")
            }
        } catch {
            XCTAssert(error is RetryWithJitter.Error)
            if case .maxRetryExceeded(let errors) = (error as! RetryWithJitter.Error) {
                XCTAssertEqual(errors.count, maxRetryCount)
                XCTAssert(errors.reduce(true) {
                    $0 && (($1 as? TestError).map { $0.message.contains("Failed operation") } == true)
                } )
                failedWithExceedMaxRetryCountError.fulfill()
            }
        }
        await fulfillment(of: [retryAttempts, failedWithExceedMaxRetryCountError], timeout: 5)
    }

    func testExecute_operationSucceeded_noRetryObserved() async {
        let maxRetryCount = 3
        let retryAttempts = expectation(description: "Total retry attempts")
        retryAttempts.isInverted = true
        let succeedExpectation =
            expectation(description: "Execute should be succeed")
        do {
            try await RetryWithJitter.execute(maxRetryCount: UInt(maxRetryCount)) {
                succeedExpectation.fulfill()
            }
        } catch {
            XCTFail("No error expected")
        }
        await fulfillment(of: [retryAttempts, succeedExpectation], timeout: 1)
    }
}
