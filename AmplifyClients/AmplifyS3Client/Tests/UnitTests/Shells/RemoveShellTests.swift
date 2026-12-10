//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `remove` is implemented.
final class RemoveShellTests: XCTestCase {

    /// `remove` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `remove` is called
    /// - Then:
    ///    - it throws "remove is not implemented yet."
    ///
    func testRemoveThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("remove") {
            _ = try await client.remove(path: .fromString("a.txt"))
        }
    }
}
