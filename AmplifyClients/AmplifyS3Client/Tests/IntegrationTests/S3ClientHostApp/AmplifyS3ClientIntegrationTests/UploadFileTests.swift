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

final class UploadFileTests: XCTestCase {

    /// `uploadFile` stores the file with its content type and metadata, which `getProperties` reads back. A non-ASCII
    /// metadata value comes back as S3 returns it, verbatim or RFC 2047-encoded, and the test records which.
    ///
    /// - Given: a local file of 1,024 bytes, and a key under a new prefix
    /// - When:
    ///    - `uploadFile` uploads it as `text/plain` with the metadata `color: blue` and `city: Zürich`, and then
    ///      `getProperties` reads the object
    /// - Then:
    ///    - the value's item has the key, the size, an ETag, the content type and the metadata as sent; the object has
    ///      the same size, ETag and version ID, the content type and `color: blue`; its `city` is "Zürich", or an RFC
    ///      2047 encoding of it, and the test attaches the value S3 returned; the final snapshot is every byte,
    ///      completed
    ///
    func testUploadFileStoresItsContentTypeAndMetadata() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "upload.txt"
        try removeAtTheEnd(key, with: client)
        let local = try makeLocalFile(makeBytes(1_024))

        let operation = client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(metadata: ["color": "blue", "city": "Zürich"], contentType: "text/plain")
        )
        let result = try await operation.value
        let properties = try await client.getProperties(path: .fromString(key))

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, 1_024)
        XCTAssertNotNil(result.item.eTag)
        XCTAssertEqual(result.item.contentType, "text/plain")
        XCTAssertEqual(result.item.metadata, ["color": "blue", "city": "Zürich"])
        XCTAssertEqual(properties.size, 1_024)
        XCTAssertEqual(properties.eTag, result.item.eTag)
        XCTAssertEqual(properties.versionID, result.item.versionID)
        XCTAssertEqual(properties.contentType, "text/plain")
        XCTAssertEqual(properties.metadata["color"], "blue")
        let city = try XCTUnwrap(properties.metadata["city"])
        // For the metadata-encoding question (Q9): how a non-ASCII value sent in the presigned URL comes back.
        let record = XCTAttachment(string: "getProperties returned the metadata value \"Zürich\" as: \(city)")
        record.name = "Non-ASCII metadata round trip"
        record.lifetime = .keepAlways
        add(record)
        XCTAssertTrue(city == "Zürich" || decodingRFC2047(city) == "Zürich", "S3 returned \(city)")
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(transferredBytes: 1_024, totalBytes: 1_024, state: .completed))
    }

    /// Without a content type, `uploadFile` stores the object as `application/octet-stream`, with no metadata, and its
    /// item has the object's ETag and version ID.
    ///
    /// - Given: a local file of 64 KiB, and a key under a new prefix
    /// - When:
    ///    - `uploadFile` uploads it with no options, and then `getProperties` reads the object
    /// - Then:
    ///    - the item and the object have the content type `application/octet-stream`; the object has the file's size,
    ///      no metadata, and the item's ETag and version ID
    ///
    func testUploadFileWithoutAContentTypeStoresOctetStream() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "upload.bin"
        try removeAtTheEnd(key, with: client)
        let local = try makeLocalFile(makeBytes(64 * 1_024))

        let result = try await client.uploadFile(path: .fromString(key), local: local).value
        let properties = try await client.getProperties(path: .fromString(key))

        XCTAssertEqual(result.item.contentType, "application/octet-stream")
        XCTAssertEqual(properties.contentType, "application/octet-stream")
        XCTAssertEqual(properties.size, 64 * 1_024)
        XCTAssertEqual(properties.metadata, [:])
        XCTAssertEqual(properties.eTag, result.item.eTag)
        XCTAssertEqual(properties.versionID, result.item.versionID)
    }

    /// A local file that doesn't exist fails `uploadFile` with `.localFile`, and nothing is stored.
    ///
    /// - Given: a local URL with no file there, and a key under a new prefix
    /// - When:
    ///    - `uploadFile` uploads it, and then `getProperties` reads the key
    /// - Then:
    ///    - the value throws `.localFile`, and `getProperties` throws `.notFound`
    ///
    func testUploadFileOfAMissingFileFailsWithLocalFile() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "missing.txt"
        try removeAtTheEnd(key, with: client)
        let local = try makeLocalDirectory().appendingPathComponent("missing.txt", isDirectory: false)

        do {
            let result = try await client.uploadFile(path: .fromString(key), local: local).value
            XCTFail("Expected .localFile, not an upload to \(result.item.path)")
        } catch {
            guard case .localFile = error as? S3Error else {
                return XCTFail("Expected .localFile, not \(error)")
            }
        }
        do {
            let item = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound, not \(item)")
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

    /// Registers the deletion of `key` with `s3Client` before anything is uploaded there, so it runs when the test
    /// ends, whether the test passes or fails.
    private func removeAtTheEnd(_ key: String, with client: AmplifyS3Client) throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// A new file holding `bytes`, in a new directory whose removal is registered at once, so it runs when the test
    /// ends, whether the test passes or fails.
    private func makeLocalFile(_ bytes: Data) throws -> URL {
        let file = try makeLocalDirectory().appendingPathComponent("upload.bin", isDirectory: false)
        try bytes.write(to: file)
        return file
    }

    /// A new, empty directory for the test's local files, removed when the test ends.
    private func makeLocalDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3-client-integ-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Fails unless `operation`'s final snapshot is `expected`.
    private func assertFinalSnapshot(
        of operation: S3Operation<S3UploadResult>,
        is expected: S3TransferProgress,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var last: S3TransferProgress?
        for await snapshot in operation.progress {
            last = snapshot
        }
        XCTAssertEqual(last, expected, file: file, line: line)
    }

    /// `count` bytes in a pattern that shows where a slice of them was cut.
    private func makeBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0 ..< count {
                buffer[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 10)
            }
        }
        return data
    }

    /// `value` as RFC 2047 encoded words in UTF-8, each `=?UTF-8?B?…?=` or `=?UTF-8?Q?…?=`, decoded and joined; `nil`
    /// if it isn't such words.
    private func decodingRFC2047(_ value: String) -> String? {
        var decoded = ""
        for word in value.split(separator: " ") {
            let fields = word.split(separator: "?", omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0] == "=", fields[4] == "=", fields[1].uppercased() == "UTF-8" else {
                return nil
            }
            let text = fields[3]
            let bytes: [UInt8]? = switch fields[2].uppercased() {
            case "B":
                Data(base64Encoded: String(text)).map(Array.init)
            case "Q":
                quotedPrintableBytes(text)
            default:
                nil
            }
            guard let bytes, let string = String(bytes: bytes, encoding: .utf8) else {
                return nil
            }
            decoded += string
        }
        return decoded
    }

    /// The bytes of RFC 2047's Q encoding: `_` is a space, and `=XX` a byte in hex.
    private func quotedPrintableBytes(_ text: Substring) -> [UInt8]? {
        let input = Array(text.utf8)
        var bytes: [UInt8] = []
        var index = 0
        while index < input.count {
            switch input[index] {
            case UInt8(ascii: "_"):
                bytes.append(UInt8(ascii: " "))
                index += 1
            case UInt8(ascii: "="):
                guard index + 2 < input.count,
                      let byte = UInt8(String(decoding: input[(index + 1) ... (index + 2)], as: UTF8.self), radix: 16) else {
                    return nil
                }
                bytes.append(byte)
                index += 3
            default:
                bytes.append(input[index])
                index += 1
            }
        }
        return bytes
    }
}
