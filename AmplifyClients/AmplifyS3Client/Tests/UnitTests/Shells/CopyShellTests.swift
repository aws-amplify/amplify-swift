//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `copy` is implemented.
final class CopyShellTests: XCTestCase {

    /// `copy` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `copy` is called
    /// - Then:
    ///    - it throws "copy is not implemented yet."
    ///
    func testCopyThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("copy") {
            _ = try await client.copy(source: .fromString("a.txt"), destination: .fromString("b.txt"))
        }
    }
}
