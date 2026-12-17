//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import Foundation
import XCTest

/// `uploadData` against the test bucket: a small payload with one PUT, and one of 12 MiB in three parts, each read back
/// with `getProperties` and downloaded. Each test registers the abort of any multipart upload S3 still lists under its
/// prefix, and the removal of its object, before it uploads, so both run when it ends, whether it passes or fails.
final class UploadDataTests: XCTestCase {

    private let mebibyte = 1_024 * 1_024

    /// A small payload goes up with one PUT, with its content type and metadata, and comes back byte for byte.
    ///
    /// - Given: 1 KiB of data, and a key under a new prefix
    /// - When:
    ///    - `uploadData` uploads it as `text/plain` with the metadata `color: blue`, then `getProperties` reads the
    ///      object and `downloadData` downloads it
    /// - Then:
    ///    - the item has the key, the size, the content type, the metadata and an ETag that names no parts, as one PUT's
    ///      does; the object has the same size, ETag and version ID, the content type and the metadata, and the data's
    ///      bytes; the final snapshot is every byte, completed
    ///
    func testUploadDataSendsASmallPayloadWithOnePut() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "data.txt"
        try cleanUp(key, under: prefix, with: client)
        let bytes = makeBytes(1_024)

        let operation = client.uploadData(
            path: .fromString(key),
            data: bytes,
            options: S3UploadDataOptions(metadata: ["color": "blue"], contentType: "text/plain")
        )
        let result = try await operation.value
        let properties = try await client.getProperties(path: .fromString(key))
        let downloaded = try await client.downloadData(path: .fromString(key)).value

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(result.item.contentType, "text/plain")
        XCTAssertEqual(result.item.metadata, ["color": "blue"])
        let eTag = try XCTUnwrap(result.item.eTag)
        XCTAssertFalse(eTag.contains("-"), "A multipart upload's ETag: \(eTag)")
        XCTAssertEqual(properties.size, Int64(bytes.count))
        XCTAssertEqual(properties.eTag, result.item.eTag)
        XCTAssertEqual(properties.versionID, result.item.versionID)
        XCTAssertEqual(properties.contentType, "text/plain")
        XCTAssertEqual(properties.metadata["color"], "blue")
        XCTAssertEqual(downloaded.data, bytes)
        let final = await finalSnapshot(of: operation)
        XCTAssertEqual(final, S3TransferProgress(transferredBytes: Int64(bytes.count), totalBytes: Int64(bytes.count), state: .completed))
    }

    /// A payload of 12 MiB goes up in three parts, of 5, 5 and 2 MiB, which S3 joins in order.
    ///
    /// - Given: a client with the default threshold and part size, 5 MiB, and 12 MiB of data in a pattern whose period
    ///   divides no mebibyte, so that a part cut at a wrong offset shows
    /// - When:
    ///    - `uploadData` uploads it as `video/mp4` with the metadata `color: blue`, then `getProperties` reads the
    ///      object and `downloadData` downloads it
    /// - Then:
    ///    - the item has the key, 12 MiB, the content type, the metadata and an ETag that names three parts; the object
    ///      has the same size, ETag and version ID, the content type and the metadata, and the data's bytes; the final
    ///      snapshot is every byte, completed
    ///
    func testUploadDataSendsALargePayloadInThreeParts() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "data.mp4"
        try cleanUp(key, under: prefix, with: client)
        let bytes = makeBytes(12 * mebibyte)

        let operation = client.uploadData(
            path: .fromString(key),
            data: bytes,
            options: S3UploadDataOptions(metadata: ["color": "blue"], contentType: "video/mp4")
        )
        let result = try await operation.value
        let properties = try await client.getProperties(path: .fromString(key))
        let downloaded = try await client.downloadData(path: .fromString(key)).value

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(result.item.contentType, "video/mp4")
        XCTAssertEqual(result.item.metadata, ["color": "blue"])
        XCTAssertEqual(result.item.eTag?.hasSuffix("-3\""), true, "\(String(describing: result.item.eTag))")
        XCTAssertEqual(properties.size, Int64(bytes.count))
        XCTAssertEqual(properties.eTag, result.item.eTag)
        XCTAssertEqual(properties.versionID, result.item.versionID)
        XCTAssertEqual(properties.contentType, "video/mp4")
        XCTAssertEqual(properties.metadata["color"], "blue")
        XCTAssertEqual(downloaded.data, bytes)
        let final = await finalSnapshot(of: operation)
        XCTAssertEqual(final, S3TransferProgress(transferredBytes: Int64(bytes.count), totalBytes: Int64(bytes.count), state: .completed))
    }

    /// A key that ends in "/", as a folder marker's does, keeps it: S3 stores the object `uploadData` sends at that
    /// key, and `getProperties` and `remove` find it there, so S3 took the signature over the path with its "/".
    ///
    /// - Given: no data, and the key "folder/" under a new prefix
    /// - When:
    ///    - `uploadData` uploads it, `s3Client` lists the keys under the prefix's "folder", `getProperties` reads the
    ///      object, `remove` removes it, and `getProperties` reads it again
    /// - Then:
    ///    - the item's path is the key; the listing holds only the key, with its "/"; the object has 0 bytes; after the
    ///      removal, `getProperties` throws `.notFound`
    ///
    func testAKeyEndingInASlashIsUploadedWithIt() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "folder/"
        try cleanUp(key, under: prefix, with: client)
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket

        let result = try await client.uploadData(path: .fromString(key), data: Data()).value
        let listed = try await client.s3Client.listObjectsV2(input: ListObjectsV2Input(bucket: bucket, prefix: prefix + "folder"))
        let properties = try await client.getProperties(path: .fromString(key))
        _ = try await client.remove(path: .fromString(key))

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual((listed.contents ?? []).compactMap(\.key), [key])
        XCTAssertEqual(properties.size, 0)
        do {
            let found = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound after the removal, not \(found.path)")
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)")
            }
        }
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Registers the abort of each multipart upload S3 lists under `prefix`, and then the removal of `key`, with
    /// `s3Client`, before anything is uploaded there, so both run when the test ends, whether it passes or fails: the
    /// aborts first, so a removal that throws can't skip them. A role that may not list multipart uploads leaves them
    /// to the bucket's lifecycle rule.
    private func cleanUp(_ key: String, under prefix: String, with client: AmplifyS3Client) throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            let listed = try? await client.s3Client.listMultipartUploads(input: ListMultipartUploadsInput(bucket: bucket, prefix: prefix))
            for upload in listed?.uploads ?? [] {
                _ = try? await client.s3Client.abortMultipartUpload(input: AbortMultipartUploadInput(
                    bucket: bucket,
                    key: upload.key,
                    uploadId: upload.uploadId
                ))
            }
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// `operation`'s last snapshot, once it has ended.
    private func finalSnapshot(of operation: S3Operation<S3UploadResult>) async -> S3TransferProgress? {
        var last: S3TransferProgress?
        for await snapshot in operation.progress {
            last = snapshot
        }
        return last
    }

    /// `count` bytes in a pattern of period 251, a prime, which divides no mebibyte, part size or copy step: bytes
    /// read from an offset a whole number of those away from the right one differ from the right ones.
    private func makeBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0 ..< count {
                buffer[index] = UInt8(truncatingIfNeeded: index % 251)
            }
        }
        return data
    }
}
