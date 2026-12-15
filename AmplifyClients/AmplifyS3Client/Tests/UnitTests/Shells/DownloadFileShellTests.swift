//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `downloadFile` is implemented.
final class DownloadFileShellTests: XCTestCase {

    /// `downloadFile` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `downloadFile` is called
    /// - Then:
    ///    - it returns a failed handle whose value throws "downloadFile is not implemented yet."
    ///
    func testDownloadFileFailsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertFailsNotYetImplemented(client.downloadFile(path: .fromString("a.txt"), local: FileManager.default.temporaryDirectory.appendingPathComponent("a.txt")), "downloadFile")
    }
}
