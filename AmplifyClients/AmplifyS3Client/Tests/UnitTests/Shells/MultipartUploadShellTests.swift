//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when multipart uploads are implemented.
final class MultipartUploadShellTests: XCTestCase {

    /// A file larger than `multipartUploadThreshold` would be a multipart upload, which is not implemented yet.
    ///
    /// - Given: a client whose threshold is 100 bytes, with a file of 101 bytes, and one with the default 5 MiB
    ///   threshold, with a file of 5 MiB and one byte; and stores that record their writes
    /// - When:
    ///    - each uploads its file
    /// - Then:
    ///    - each value throws "multipart uploads is not implemented yet."; nothing was presigned, sent or saved
    ///
    func testAFileOverTheThresholdFailsNotYetImplemented() async throws {
        let locals = try LocalFiles(for: self)
        let cases: [(AmplifyS3ClientOptions, URL)] = [
            (.uploads(threshold: 100), try locals.file("small.bin", holding: objectBytes(101))),
            (AmplifyS3ClientOptions(), try locals.file("large.bin", size: 5 * 1_024 * 1_024 + 1))
        ]
        for (options, local) in cases {
            let store = RecordingTransferStore()
            let harness = CoordinatorHarness { _, _ in store }
            let client = try AmplifyS3Client.test(options: options, dependencies: harness.dependencies)

            let operation = client.uploadFile(path: .fromString("public/\(local.lastPathComponent)"), local: local)

            do {
                _ = try await operation.value
                XCTFail("Expected \(local.lastPathComponent) to fail")
            } catch {
                assertNotYetImplemented(error, "multipart uploads")
            }
            await client.coordinator().quiesce()
            XCTAssertEqual(harness.transport.madeTags, [], local.lastPathComponent)
            let writes = await store.writes
            XCTAssertEqual(writes, [], local.lastPathComponent)
        }
    }
}
