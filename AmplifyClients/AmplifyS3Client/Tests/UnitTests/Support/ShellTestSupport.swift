//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// Fails unless `error` is the error an API that is not implemented yet throws.
func assertNotYetImplemented(_ error: Error, _ api: String, file: StaticString = #filePath, line: UInt = #line) {
    guard case .unknown(let description, let suggestion, nil) = error as? S3Error else {
        return XCTFail("Unexpected error: \(error)", file: file, line: line)
    }
    XCTAssertEqual(description, "\(api) is not implemented yet.", file: file, line: line)
    XCTAssertEqual(suggestion, "Do not use this API until it is implemented.", file: file, line: line)
}

/// Fails unless `body` throws the error an API that is not implemented yet throws.
func assertThrowsNotYetImplemented(
    _ api: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("Expected \(api) to throw", file: file, line: line)
    } catch {
        assertNotYetImplemented(error, api, file: file, line: line)
    }
}

/// Fails unless `operation` is the failed handle a transfer API that is not implemented yet returns.
func assertFailsNotYetImplemented<Value>(
    _ operation: S3Operation<Value>,
    _ api: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    XCTAssertEqual(operation.state, .failed, file: file, line: line)
    do {
        _ = try await operation.value
        XCTFail("Expected \(api) to fail", file: file, line: line)
    } catch {
        assertNotYetImplemented(error, api, file: file, line: line)
    }
}
