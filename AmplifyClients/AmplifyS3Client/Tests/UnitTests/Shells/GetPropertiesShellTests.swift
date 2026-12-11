//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `getProperties` is implemented.
final class GetPropertiesShellTests: XCTestCase {

    /// `getProperties` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `getProperties` is called
    /// - Then:
    ///    - it throws "getProperties is not implemented yet."
    ///
    func testGetPropertiesThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("getProperties") {
            _ = try await client.getProperties(path: .fromString("a.txt"))
        }
    }
}
