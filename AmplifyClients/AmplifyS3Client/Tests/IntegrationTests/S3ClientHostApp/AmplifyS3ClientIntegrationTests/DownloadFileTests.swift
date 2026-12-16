//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import Foundation
import Smithy
import XCTest

final class DownloadFileTests: XCTestCase {

    /// `downloadFile` writes what `putObject` stored to the local file, and describes the object as its response does.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, with a content type and metadata
    /// - When:
    ///    - `downloadFile` downloads it to a local URL with no file there
    /// - Then:
    ///    - the value's `localURL` is that URL, and the file there has the stored bytes; the item has the key, the size,
    ///      the ETag and version ID S3 gave the upload, the content type, the metadata and a last-modified date from the
    ///      last hour; the final snapshot is every byte, completed
    ///
    func testDownloadFileWritesTheStoredObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "download.txt"
        let bytes = makeBytes(1_024)
        let stored = try await put(bytes, at: key, metadata: ["color": "blue"], with: client)
        let local = try makeLocalDirectory().appendingPathComponent("download.txt", isDirectory: false)

        let operation = client.downloadFile(path: .fromString(key), local: local)
        let result = try await operation.value

        XCTAssertEqual(result.localURL, local)
        XCTAssertEqual(try Data(contentsOf: local), bytes)
        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, 1_024)
        XCTAssertEqual(result.item.eTag, stored.eTag)
        XCTAssertEqual(result.item.versionID, stored.versionId)
        XCTAssertEqual(result.item.contentType, "application/octet-stream")
        XCTAssertEqual(result.item.metadata, ["color": "blue"])
        let lastModified = try XCTUnwrap(result.item.lastModified)
        XCTAssertLessThan(abs(lastModified.timeIntervalSinceNow), 3_600)
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(transferredBytes: 1_024, totalBytes: 1_024, state: .completed))
    }

    /// A ranged `downloadFile` writes only the range's bytes, both ends included, and the item has the whole object's
    /// size.
    ///
    /// - Given: an object of 1,000 bytes stored under a new prefix
    /// - When:
    ///    - `downloadFile` downloads bytes 100 to 199 of it to a local URL
    /// - Then:
    ///    - the file there has those 100 bytes, the item's size is 1,000, and the final snapshot is 100 of 100 bytes
    ///
    func testARangedDownloadFileWritesTheRange() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "ranged.bin"
        let bytes = makeBytes(1_000)
        try await put(bytes, at: key, metadata: [:], with: client)
        let local = try makeLocalDirectory().appendingPathComponent("ranged.bin", isDirectory: false)

        let operation = client.downloadFile(path: .fromString(key), local: local, options: S3DownloadFileOptions(bytesRange: .closed(100 ... 199)))
        let result = try await operation.value

        XCTAssertEqual(try Data(contentsOf: local), bytes.subdata(in: 100 ..< 200))
        XCTAssertEqual(result.item.size, 1_000)
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// `downloadFile` replaces a file already at the local URL.
    ///
    /// - Given: an object of 4 KiB stored under a new prefix, and a local file holding other bytes
    /// - When:
    ///    - `downloadFile` downloads the object to that file
    /// - Then:
    ///    - the file has the stored bytes, and its directory holds nothing else
    ///
    func testDownloadFileReplacesAFileThere() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "replaced.bin"
        let bytes = makeBytes(4 * 1_024)
        try await put(bytes, at: key, metadata: [:], with: client)
        let directory = try makeLocalDirectory()
        let local = directory.appendingPathComponent("replaced.bin", isDirectory: false)
        try Data("an older file".utf8).write(to: local)

        _ = try await client.downloadFile(path: .fromString(key), local: local).value

        XCTAssertEqual(try Data(contentsOf: local), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["replaced.bin"])
    }

    /// A `downloadFile` paused once bytes arrive resumes, and writes the whole object.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadFile` starts, is paused once its progress shows bytes, and is resumed once it shows `.paused`
    /// - Then:
    ///    - the local file has all of the stored bytes; the test is skipped if the download finished before it paused
    ///
    func testAPausedDownloadFileResumesAndWritesTheObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "paused.bin"
        let bytes = makeBytes(10 * 1_024 * 1_024)
        try await put(bytes, at: key, metadata: [:], with: client)
        let local = try makeLocalDirectory().appendingPathComponent("paused.bin", isDirectory: false)

        let operation = client.downloadFile(path: .fromString(key), local: local)
        try await pause(operation)
        operation.resume()
        let result = try await operation.value

        XCTAssertEqual(result.item.size, Int64(bytes.count))
        let written = try Data(contentsOf: local)
        XCTAssertEqual(written.count, bytes.count)
        XCTAssertEqual(written, bytes)
    }

    /// A local URL in a directory that doesn't exist fails `downloadFile` with `.localFile`, and nothing is created.
    ///
    /// - Given: an object stored under a new prefix, and a local URL in a directory that doesn't exist
    /// - When:
    ///    - `downloadFile` downloads the object to that URL
    /// - Then:
    ///    - the value throws `.localFile`, and the local directory still holds nothing
    ///
    func testDownloadFileToAMissingDirectoryFailsWithLocalFile() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "missing-directory.txt"
        try await put(makeBytes(64), at: key, metadata: [:], with: client)
        let directory = try makeLocalDirectory()
        let local = directory.appendingPathComponent("missing/photo.jpg", isDirectory: false)

        do {
            let result = try await client.downloadFile(path: .fromString(key), local: local).value
            XCTFail("Expected .localFile, not a file at \(result.localURL.lastPathComponent)")
        } catch {
            guard case .localFile = error as? S3Error else {
                return XCTFail("Expected .localFile, not \(error)")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Stores `bytes` at `key` with `s3Client`, as "application/octet-stream". Its deletion is registered first, so it
    /// runs when the test ends, whether the test passes or fails.
    @discardableResult
    private func put(
        _ bytes: Data,
        at key: String,
        metadata: [String: String],
        with client: AmplifyS3Client
    ) async throws -> PutObjectOutput {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
        return try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(bytes),
            bucket: bucket,
            contentType: "application/octet-stream",
            key: key,
            metadata: metadata
        ))
    }

    /// A new, empty directory for the test's local files. Its removal is registered at once, so it runs when the test
    /// ends, whether the test passes or fails.
    private func makeLocalDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3-client-integ-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Pauses `operation` once its progress shows bytes, and returns once it shows `.paused`.
    ///
    /// - Throws: The download's error if it fails or is cancelled before it pauses; `XCTSkip` only if it completes
    ///   first.
    private func pause(_ operation: S3Operation<S3DownloadResult>) async throws {
        guard await snapshot(of: operation, where: { $0.transferredBytes > 0 }) != nil else {
            _ = try await operation.value
            throw XCTSkip("The download finished before it could be paused.")
        }
        operation.pause()
        guard await snapshot(of: operation, where: { $0.state == .paused }) != nil else {
            _ = try await operation.value
            throw XCTSkip("The download finished before it paused.")
        }
    }

    /// Iterates `operation`'s progress until a snapshot meets `condition`, and returns it; `nil` if the transfer ends
    /// first.
    private func snapshot(
        of operation: S3Operation<S3DownloadResult>,
        where condition: (S3TransferProgress) -> Bool
    ) async -> S3TransferProgress? {
        for await snapshot in operation.progress {
            if condition(snapshot) {
                return snapshot
            }
            if [.completed, .failed, .cancelled].contains(snapshot.state) {
                return nil
            }
        }
        return nil
    }

    /// Fails unless `operation`'s final snapshot is `expected`.
    private func assertFinalSnapshot(
        of operation: S3Operation<S3DownloadResult>,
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
}
