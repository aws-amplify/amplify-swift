//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `close` is implemented.
final class CloseShellTests: XCTestCase {

    /// `close` is not implemented yet: it returns at once.
    ///
    /// - Given: a client
    /// - When:
    ///    - it is closed twice
    /// - Then:
    ///    - each `close` returns, and `s3Client` keeps its configuration
    ///
    func testCloseReturnsAtOnce() async throws {
        let client = try AmplifyS3Client.test()
        await client.close()
        await client.close()
        XCTAssertEqual(client.s3Client.config.region, "us-east-1")
    }
}
