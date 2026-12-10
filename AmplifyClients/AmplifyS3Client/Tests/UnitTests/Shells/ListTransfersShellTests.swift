//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `listTransfers` is implemented.
final class ListTransfersShellTests: XCTestCase {

    /// `listTransfers` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `listTransfers` is called
    /// - Then:
    ///    - it throws "listTransfers is not implemented yet."
    ///
    func testListTransfersThrowsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertThrowsNotYetImplemented("listTransfers") {
            _ = try await client.listTransfers()
        }
    }
}
