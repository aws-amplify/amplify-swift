//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `uploadData` is implemented.
final class UploadDataShellTests: XCTestCase {

    /// `uploadData` is not implemented yet.
    ///
    /// - Given: a client
    /// - When:
    ///    - `uploadData` is called
    /// - Then:
    ///    - it returns a failed handle whose value throws "uploadData is not implemented yet."
    ///
    func testUploadDataFailsNotYetImplemented() async throws {
        let client = try AmplifyS3Client.test()
        await assertFailsNotYetImplemented(client.uploadData(path: .fromString("a.txt"), data: Data("hello".utf8)), "uploadData")
    }
}
