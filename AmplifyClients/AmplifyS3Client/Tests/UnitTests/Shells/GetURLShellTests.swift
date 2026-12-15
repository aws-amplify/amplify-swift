//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `getURL` is implemented.
final class GetURLShellTests: XCTestCase {

    /// `getURL` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `getURL` is called
    /// - Then:
    ///    - it throws "getURL is not implemented yet."
    ///
    func testGetURLThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("getURL") {
            _ = try await client.getURL(path: .fromString("a.txt"))
        }
    }
}
