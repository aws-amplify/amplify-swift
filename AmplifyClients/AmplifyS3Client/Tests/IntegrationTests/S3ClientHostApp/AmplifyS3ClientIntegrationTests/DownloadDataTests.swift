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

final class DownloadDataTests: XCTestCase {

    /// `downloadData` reads back what `putObject` stored, with the object as its response describes it.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, with a content type and metadata
    /// - When:
    ///    - `downloadData` downloads it
    /// - Then:
    ///    - the value has the stored bytes, and the item has the key, the size, the ETag and version ID S3 gave the
    ///      upload, the content type, the metadata and a last-modified date from the last hour; the final snapshot is
    ///      every byte, completed
    ///
    func testDownloadDataReturnsTheStoredObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "download.txt"
        let bytes = makeBytes(1_024)
        let stored = try await put(bytes, at: key, metadata: ["color": "blue"], with: client)

        let operation = client.downloadData(path: .fromString(key))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes)
        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, 1_024)
        XCTAssertEqual(result.item.eTag, stored.eTag)
        XCTAssertEqual(result.item.versionID, stored.versionId)
        XCTAssertEqual(result.item.contentType, "application/octet-stream")
        XCTAssertEqual(result.item.metadata, ["color": "blue"])
        let lastModified = try XCTUnwrap(result.item.lastModified)
        XCTAssertLessThan(abs(lastModified.timeIntervalSinceNow), 3_600)
        XCTAssertEqual(operation.state, .completed)
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(transferredBytes: 1_024, totalBytes: 1_024, state: .completed))
    }

    /// A ranged download gets only the range's bytes, both ends included, and the whole object's size.
    ///
    /// - Given: an object of 1,000 bytes stored under a new prefix
    /// - When:
    ///    - `downloadData` downloads bytes 100 to 199
    /// - Then:
    ///    - the value has those 100 bytes, the item's size is 1,000, and the final snapshot is 100 of 100 bytes
    ///
    func testARangedDownloadReturnsTheRange() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "ranged.bin"
        let bytes = makeBytes(1_000)
        try await put(bytes, at: key, metadata: [:], with: client)

        let operation = client.downloadData(path: .fromString(key), options: S3DownloadDataOptions(bytesRange: .closed(100 ... 199)))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes.subdata(in: 100 ..< 200))
        XCTAssertEqual(result.item.size, 1_000)
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A download from an offset gets the rest of the object after it, and counts out of the rest's size.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` downloads `.from(9 MiB)`
    /// - Then:
    ///    - the value has the object's last MiB, the item's size is 10 MiB, and the final snapshot is 1 MiB of 1 MiB
    ///
    func testADownloadFromAnOffsetReturnsTheRestOfTheObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "from-offset.bin"
        let mebibyte = 1_024 * 1_024
        let bytes = makeBytes(10 * mebibyte)
        try await put(bytes, at: key, metadata: [:], with: client)

        let operation = client.downloadData(path: .fromString(key), options: S3DownloadDataOptions(bytesRange: .from(Int64(9 * mebibyte))))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes.subdata(in: 9 * mebibyte ..< 10 * mebibyte))
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(
            transferredBytes: Int64(mebibyte),
            totalBytes: Int64(mebibyte),
            state: .completed
        ))
    }

    /// An object stored with a `Content-Encoding` downloads as stored, whole or as a range: URLSession never decodes
    /// it, so its bytes are the object's and match its size.
    ///
    /// - Given: 4,096 bytes that aren't gzip, stored under a new prefix labelled `Content-Encoding: gzip`
    /// - When:
    ///    - `downloadData` downloads bytes 100 to 199, and then the whole object
    /// - Then:
    ///    - the range's value is the stored bytes 100 to 199; the whole one's is all 4,096 stored bytes, and its item's
    ///      size is 4,096
    ///
    func testAnObjectStoredWithAContentEncodingDownloadsAsStored() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "encoded.bin"
        let bytes = makeBytes(4_096)
        try await put(bytes, at: key, metadata: [:], contentEncoding: "gzip", with: client)

        let range = try await client.downloadData(path: .fromString(key), options: S3DownloadDataOptions(bytesRange: .closed(100 ... 199))).value
        let whole = try await client.downloadData(path: .fromString(key)).value

        XCTAssertEqual(range.data, bytes.subdata(in: 100 ..< 200))
        XCTAssertEqual(whole.data, bytes)
        XCTAssertEqual(whole.item.size, 4_096)
    }

    /// A download paused once bytes arrive completes with the whole object after its resume, whether it continued from
    /// the paused bytes or started again.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` starts, and is paused once its progress shows bytes, and resumed once it shows `.paused`
    /// - Then:
    ///    - the value has all of the stored bytes; the test is skipped if the download finished before it paused
    ///
    func testAPausedDownloadCompletesAfterItsResume() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "paused.bin"
        let bytes = makeBytes(10 * 1_024 * 1_024)
        try await put(bytes, at: key, metadata: [:], with: client)

        let operation = client.downloadData(path: .fromString(key))
        try await pauseAndResume(operation)
        let result = try await operation.value

        XCTAssertEqual(result.data.count, bytes.count)
        XCTAssertEqual(result.data, bytes)
        XCTAssertEqual(result.item.size, Int64(bytes.count))
    }

    /// A ranged download paused once bytes arrive completes with exactly the range's bytes after its resume, whether it
    /// continued inside the range or downloaded it again: from here, a resume and a restart look the same, so the unit
    /// tests and the local-session probes check how it resumes.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` starts on bytes 1 MiB to 9 MiB - 1, and is paused once its progress shows bytes, and resumed
    ///      once it shows `.paused`
    /// - Then:
    ///    - the value has exactly that range's bytes, its total was the range's 8 MiB, and the item's size is 10 MiB;
    ///      the test is skipped if the download finished before it paused
    ///
    func testAPausedRangedDownloadCompletesWithItsRange() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "paused-ranged.bin"
        let mebibyte = 1_024 * 1_024
        let bytes = makeBytes(10 * mebibyte)
        try await put(bytes, at: key, metadata: [:], with: client)
        let range = S3ByteRange.closed(Int64(mebibyte) ... Int64(9 * mebibyte - 1))

        let operation = client.downloadData(path: .fromString(key), options: S3DownloadDataOptions(bytesRange: range))
        try await pauseAndResume(operation)
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes.subdata(in: mebibyte ..< 9 * mebibyte))
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        await assertFinalSnapshot(of: operation, is: S3TransferProgress(
            transferredBytes: Int64(8 * mebibyte),
            totalBytes: Int64(8 * mebibyte),
            state: .completed
        ))
    }

    /// A download paused while its object is replaced completes with the new object, never with bytes of both.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` starts and is paused once its progress shows bytes; while it is paused, `putObject` replaces
    ///      the object with 10 MiB of other bytes; then it is resumed
    /// - Then:
    ///    - the value has exactly the new object's bytes and its ETag, however S3 answered the resumed request; the
    ///      test is skipped if the download finished before it paused, as a pause after the last byte is a no-op
    ///
    func testADownloadPausedWhileItsObjectIsReplacedGetsTheNewObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "replaced.bin"
        let original = makeBytes(10 * 1_024 * 1_024)
        try await put(original, at: key, metadata: [:], with: client)
        let replacement = makeBytes(10 * 1_024 * 1_024, seed: 7)

        let operation = client.downloadData(path: .fromString(key))
        try await pause(operation)
        let replaced = try await put(replacement, at: key, metadata: [:], with: client)
        operation.resume()
        let result = try await operation.value
        try skipIfTheOriginalFinished(result, original)

        XCTAssertEqual(result.data.count, replacement.count)
        XCTAssertEqual(result.data, replacement)
        XCTAssertEqual(result.item.eTag, replaced.eTag)
    }

    /// A download paused again after a resume that followed its object's replacement still completes with the new
    /// object, never with bytes of both: a second pause keeps the version the first pinned.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` starts and is paused once its progress shows bytes; while it is paused, `putObject` replaces
    ///      the object with 10 MiB of other bytes; it is resumed, paused again once its progress passes the first
    ///      pause's, and resumed
    /// - Then:
    ///    - the value has exactly the new object's bytes and its ETag, however S3 answered the resumed requests; the
    ///      test is skipped if the download finished before either pause, or before the first took effect
    ///
    func testADownloadPausedAgainAfterItsObjectIsReplacedGetsTheNewObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "replaced-twice.bin"
        let original = makeBytes(10 * 1_024 * 1_024)
        try await put(original, at: key, metadata: [:], with: client)
        let replacement = makeBytes(10 * 1_024 * 1_024, seed: 7)

        let operation = client.downloadData(path: .fromString(key))
        let first = try await pause(operation)
        let replaced = try await put(replacement, at: key, metadata: [:], with: client)
        operation.resume()
        try await pause(operation, after: first.transferredBytes)
        operation.resume()
        let result = try await operation.value
        try skipIfTheOriginalFinished(result, original)

        XCTAssertEqual(result.data.count, replacement.count)
        XCTAssertEqual(result.data, replacement)
        XCTAssertEqual(result.item.eTag, replaced.eTag)
    }

    /// A download cancelled while its bytes arrive throws `.cancelled`, with a cancelled final snapshot.
    ///
    /// - Given: an object of 10 MiB stored under a new prefix
    /// - When:
    ///    - `downloadData` starts, and is cancelled once its progress shows bytes
    /// - Then:
    ///    - the value throws `.cancelled`, and the final snapshot is cancelled, with the bytes received; the test is
    ///      skipped if the download finished before bytes showed, or before the cancel took effect
    ///
    func testACancelledDownloadThrowsCancelled() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "cancelled.bin"
        try await put(makeBytes(10 * 1_024 * 1_024), at: key, metadata: [:], with: client)

        let operation = client.downloadData(path: .fromString(key))
        guard await snapshot(of: operation, where: { $0.transferredBytes > 0 }) != nil else {
            throw XCTSkip("The download finished before it could be cancelled.")
        }
        operation.cancel()

        do {
            let result = try await operation.value
            throw XCTSkip("The download finished, with \(result.data.count) bytes, before the cancel took effect.")
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            guard case .cancelled = error as? S3Error else {
                return XCTFail("Expected .cancelled, not \(error)")
            }
        }
        let final = await finalSnapshot(of: operation)
        XCTAssertEqual(final?.state, .cancelled)
        XCTAssertGreaterThan(final?.transferredBytes ?? 0, 0)
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Stores `bytes` at `key` with `s3Client`, as "application/octet-stream", labelled with `contentEncoding` when
    /// given. Its deletion is registered first, so it runs when the test ends, whether the test passes or fails.
    @discardableResult
    private func put(
        _ bytes: Data,
        at key: String,
        metadata: [String: String],
        contentEncoding: String? = nil,
        with client: AmplifyS3Client
    ) async throws -> PutObjectOutput {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
        return try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(bytes),
            bucket: bucket,
            contentEncoding: contentEncoding,
            contentType: "application/octet-stream",
            key: key,
            metadata: metadata
        ))
    }

    /// Skips the test if `result` is the `original` object: the download had finished when the pause came, so the pause
    /// was a no-op and the replacement came too late (T7).
    private func skipIfTheOriginalFinished(_ result: S3DownloadDataResult, _ original: Data) throws {
        if result.data == original {
            throw XCTSkip("The download finished before it paused, so it got the object as it was.")
        }
    }

    /// Pauses `operation` once its progress shows bytes, then resumes it once it shows `.paused`.
    ///
    /// - Throws: `XCTSkip` if the download finishes before it pauses.
    private func pauseAndResume(_ operation: S3Operation<S3DownloadDataResult>) async throws {
        try await pause(operation)
        operation.resume()
    }

    /// Pauses `operation` once its progress shows more than `bytes`, and returns once it shows `.paused`, with that
    /// snapshot.
    ///
    /// - Throws: `XCTSkip` if the download finishes before it pauses.
    @discardableResult
    private func pause(_ operation: S3Operation<S3DownloadDataResult>, after bytes: Int64 = 0) async throws -> S3TransferProgress {
        guard await snapshot(of: operation, where: { $0.transferredBytes > bytes }) != nil else {
            throw XCTSkip("The download finished before it could be paused.")
        }
        operation.pause()
        guard let paused = await snapshot(of: operation, where: { $0.state == .paused }) else {
            throw XCTSkip("The download finished before it paused.")
        }
        return paused
    }

    /// Iterates `operation`'s progress until a snapshot meets `condition`, and returns it; `nil` if the transfer ends
    /// first, a terminal snapshot meeting it included.
    private func snapshot(
        of operation: S3Operation<S3DownloadDataResult>,
        where condition: (S3TransferProgress) -> Bool
    ) async -> S3TransferProgress? {
        for await snapshot in operation.progress {
            // Checked first: a terminal snapshot has the bytes too, but nothing can be paused or cancelled any more.
            if [.completed, .failed, .cancelled].contains(snapshot.state) {
                return nil
            }
            if condition(snapshot) {
                return snapshot
            }
        }
        return nil
    }

    /// `operation`'s last snapshot, once it has ended.
    private func finalSnapshot(of operation: S3Operation<S3DownloadDataResult>) async -> S3TransferProgress? {
        var last: S3TransferProgress?
        for await snapshot in operation.progress {
            last = snapshot
        }
        return last
    }

    /// Fails unless `operation`'s final snapshot is `expected`.
    private func assertFinalSnapshot(
        of operation: S3Operation<S3DownloadDataResult>,
        is expected: S3TransferProgress,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let last = await finalSnapshot(of: operation)
        XCTAssertEqual(last, expected, file: file, line: line)
    }

    /// `count` bytes in a pattern that shows where a slice of them was cut, with no period below 64 MiB, so no slice of
    /// a test's object matches one cut elsewhere; another `seed` gives other bytes.
    private func makeBytes(_ count: Int, seed: Int = 0) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0 ..< count {
                buffer[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 10 &+ index >> 18 &+ seed)
            }
        }
        return data
    }
}
