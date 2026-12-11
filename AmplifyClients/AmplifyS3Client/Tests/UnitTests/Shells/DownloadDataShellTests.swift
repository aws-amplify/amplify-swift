//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `downloadData` is implemented.
final class DownloadDataShellTests: XCTestCase {

    /// `downloadData` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `downloadData` is called
    /// - Then:
    ///    - it returns a failed handle whose value throws "downloadData is not implemented yet."
    ///
    func testDownloadDataFailsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertFailsNotYetImplemented(client.downloadData(path: .fromString("a.txt")), "downloadData")
    }
}
