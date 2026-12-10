//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `removeMany` is implemented.
final class RemoveManyShellTests: XCTestCase {

    /// `removeMany` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `removeMany` is called
    /// - Then:
    ///    - it throws "removeMany is not implemented yet."
    ///
    func testRemoveManyThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("removeMany") {
            _ = try await client.removeMany(paths: [.fromString("a.txt")])
        }
    }
}
