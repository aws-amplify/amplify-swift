//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `uploadFile` is implemented.
final class UploadFileShellTests: XCTestCase {

    /// `uploadFile` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `uploadFile` is called
    /// - Then:
    ///    - it returns a failed handle whose value throws "uploadFile is not implemented yet."
    ///
    func testUploadFileFailsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertFailsNotYetImplemented(client.uploadFile(path: .fromString("a.txt"), local: FileManager.default.temporaryDirectory.appendingPathComponent("a.txt")), "uploadFile")
    }
}
