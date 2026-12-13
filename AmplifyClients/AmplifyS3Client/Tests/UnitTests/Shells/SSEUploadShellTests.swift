//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when uploads with server-side encryption are implemented.
final class SSEUploadShellTests: XCTestCase {

    /// An upload with server-side encryption is not implemented yet: a query-signed PUT can't carry it.
    ///
    /// - Given: a client whose store records its writes, and a file of 10 bytes
    /// - When:
    ///    - it uploads the file with `.aes256`, `.awsKms` and `.awsKms(keyId:)`
    /// - Then:
    ///    - each value throws "SSE uploads is not implemented yet."; nothing was presigned, sent or saved
    ///
    func testAnUploadWithServerSideEncryptionFailsNotYetImplemented() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))

        for encryption in [S3ServerSideEncryption.aes256, .awsKms, .awsKms(keyId: "key-1")] {
            let operation = client.uploadFile(
                path: .fromString("public/photo.jpg"),
                local: local,
                options: S3UploadFileOptions(serverSideEncryption: encryption)
            )
            do {
                _ = try await operation.value
                XCTFail("Expected \(encryption.algorithm) to fail")
            } catch {
                assertNotYetImplemented(error, "SSE uploads")
            }
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
    }

    /// The file is checked, and its size routed, before server-side encryption is: an upload with it of a missing file
    /// is `.localFile`, and of a file over the threshold is a multipart upload.
    ///
    /// - Given: a client whose threshold is 100 bytes, a URL with nothing there, and a file of 101 bytes
    /// - When:
    ///    - it uploads each with `.aes256`
    /// - Then:
    ///    - the first value throws `.localFile` saying the file is missing, and the second "multipart uploads is not
    ///      implemented yet."; nothing was presigned or sent
    ///
    func testTheFileAndItsSizeAreCheckedFirst() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(threshold: 100), dependencies: harness.dependencies)
        let locals = try LocalFiles(for: self)
        let large = try locals.file("large.bin", holding: objectBytes(101))
        let options = S3UploadFileOptions(serverSideEncryption: .aes256)

        do {
            _ = try await client.uploadFile(path: .fromString("public/missing.jpg"), local: locals.url("missing.jpg"), options: options).value
            XCTFail("Expected the file to be missing")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            ))
        }
        do {
            _ = try await client.uploadFile(path: .fromString("public/large.bin"), local: large, options: options).value
            XCTFail("Expected a multipart upload")
        } catch {
            assertNotYetImplemented(error, "multipart uploads")
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [])
    }
}
