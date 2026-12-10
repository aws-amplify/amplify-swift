//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `S3Error.statusCode` and `s3ErrorCode` are implemented.
final class S3ErrorHTTPDetailsShellTests: XCTestCase {

    /// An error's HTTP details are not mapped yet.
    ///
    /// - Given: a service error
    /// - When:
    ///    - `statusCode` and `s3ErrorCode` are read
    /// - Then:
    ///    - both are `nil`
    ///
    func testHTTPDetailsAreNotMappedYet() {
        let error = S3Error.service("Service error.", "Retry.", URLError(.badServerResponse))
        XCTAssertNil(error.statusCode)
        XCTAssertNil(error.s3ErrorCode)
    }
}
