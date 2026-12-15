//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `list` is implemented.
final class ListShellTests: XCTestCase {

    /// `list` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `list` is called
    /// - Then:
    ///    - it throws "list is not implemented yet."
    ///
    func testListThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("list") {
            _ = try await client.list(path: .fromString("photos/"))
        }
    }
}
