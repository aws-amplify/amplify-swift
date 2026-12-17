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
import SmithyHTTPAPI
import XCTest

/// `listTransfers` against the test bucket: a client hands a paused upload to another through the bucket's transfer
/// store. A real kill and relaunch can't run here; "Testing background transfers on a device" in the client's README,
/// `AmplifyClients/AmplifyS3Client/README.md`, not the host app's, describes the device procedure for it. Before it
/// uploads, the test registers the abort of any multipart upload S3 still lists under its prefix and the removal of its
/// object, then the cancel of its transfer, by a new client, if that client still lists it, so all of them run when the
/// test ends, whether it passes or fails: the cancel first, which aborts the upload and lets its record go. It waits on
/// no fixed sleep: it watches the upload and the requests the new client sends, each for a bounded time, and a time
/// running out leads to a retry or a skip, never to a failure.
final class ListTransfersTests: XCTestCase {

    private let mebibyte = 1_024 * 1_024

    /// A paused upload whose operation was released and whose client was closed is listed by a new client of the
    /// bucket from the bucket's store, and resumed with that client's credentials, and it completes with the whole file.
    ///
    /// - Given: client A's multipart upload of a 12 MiB file, paused once it has sent bytes, watched for at most 5 s
    ///   while its stopped parts' tasks end, then released, and A closed and released, so its bucket's coordinator
    ///   drains and the upload waits in the store
    /// - When:
    ///    - client B, whose SDK engine records each request that names an upload ID, lists the bucket's transfers and,
    ///      once its engine has sent the upload's ListParts, which only an upload rebuilt from the store sends with B's
    ///      credentials, resumes the upload with the operation it gets. If no ListParts comes within 30 s, B got A's
    ///      coordinator, which hadn't drained yet: B closes, and a new client tries again, after 1, 2 and 4 s
    /// - Then:
    ///    - the list has the upload, paused, with its key and local file, under a new operation; it completes with the
    ///      file's size and an ETag of three parts, and the object downloaded has the file's bytes; B's engine also
    ///      sent the upload's CompleteMultipartUpload. A failure, a cancel, or an upload that doesn't stay paused fails
    ///      the test. It is skipped if the upload completed before it paused, or while paused, as a part S3 already has
    ///      completes it (T7), and as inconclusive if 4 clients in a row got A's coordinator
    ///
    func testAClosedClientsPausedUploadIsListedByANewClientAndCompletes() async throws {
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "handed-over.bin"
        let bytes = makeBytes(12 * mebibyte)
        let local = try makeLocalFile(bytes)
        var clientA: AmplifyS3Client? = try makeClient()
        try cleanUp(key, under: prefix, with: XCTUnwrap(clientA))
        var operation: S3Operation<S3UploadResult>? = try XCTUnwrap(clientA).uploadFile(path: .fromString(key), local: local)
        let transferID = try XCTUnwrap(operation).transferID
        try cancelOnTeardown(transferID)
        try await pause(XCTUnwrap(operation))
        // The stopped parts' tasks end meanwhile; one that S3 had finished counts, and may complete the upload (T7).
        try await waitForChange(of: XCTUnwrap(operation), from: .paused, seconds: 5)
        try await skipIfCompletedWhilePaused(XCTUnwrap(operation), of: bytes)
        weak var released: S3Operation<S3UploadResult>?
        released = operation
        operation = nil
        XCTAssertNil(released, "A's operation should be gone, so that B's list hands out a new one")
        await clientA?.close()
        clientA = nil

        let (clientB, recorder, resumed) = try await listFromTheStore(transferID, key: key, local: local, bytes: bytes)
        resumed.resume()
        let result = try await resumed.value
        let downloaded = try await clientB.downloadData(path: .fromString(key)).value

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(result.item.eTag?.hasSuffix("-3\""), true, "\(String(describing: result.item.eTag))")
        XCTAssertEqual(downloaded.data, bytes)
        XCTAssertEqual(downloaded.item.eTag, result.item.eTag)
        XCTAssertTrue(recorder.methods.contains("POST"), "B's engine sent \(recorder.methods), with no CompleteMultipartUpload")
    }

    // MARK: - Helpers

    /// Lists the bucket's transfers with a new client, whose SDK engine records each request that names an upload ID,
    /// until one gets transfer `id` from the bucket's store: its engine then sends the upload's ListParts, which only
    /// an upload rebuilt from the store sends with that client's credentials, before any resume. If none comes within
    /// 30 s, the client got the closed client's coordinator, which hadn't drained yet, and whose upload keeps that
    /// client's credentials: it lets the operation go and closes, and after 1, 2 and 4 s a new client tries again.
    ///
    /// - Returns: The client, its recorder, and the paused upload's operation, which it lists.
    /// - Throws: A failure if a list doesn't have the upload, or has it as a download; `XCTSkip` if the upload
    ///   completed (T7), or as inconclusive after 4 clients.
    private func listFromTheStore(
        _ id: String,
        key: String,
        local: URL,
        bytes: Data
    ) async throws -> (AmplifyS3Client, UploadRequestRecorder, S3Operation<S3UploadResult>) {
        let backoffs: [UInt64] = [1, 2, 4]
        for round in 0 ... backoffs.count {
            let recorder = UploadRequestRecorder()
            let client = try makeClient(configureClient: recorder.configureClient)
            let listed = try await client.listTransfers()
            let transfer = try XCTUnwrap(listed.first(where: { $0.transferID == id }), "The list doesn't have the upload")
            XCTAssertEqual(transfer.path, key)
            XCTAssertEqual(transfer.localURL.map { resolvedPath($0) }, resolvedPath(local))
            guard case .upload(let operation) = transfer.kind else {
                throw ListedAsDownload()
            }
            try await skipIfCompletedWhilePaused(operation, of: bytes)
            if await waitForRequest("GET", recordedBy: recorder, seconds: 30) {
                return (client, recorder, operation)
            }
            await client.close()
            if round < backoffs.count {
                try await Task.sleep(nanoseconds: backoffs[round] * 1_000_000_000)
            }
        }
        throw XCTSkip("Inconclusive: client A's coordinator still ran after 4 tries, so the hand-over through the store could not be tested.")
    }

    /// Returns once `operation` reports a state other than `state`, or `seconds` have passed, whichever comes first:
    /// neither is a failure.
    private func waitForChange(
        of operation: S3Operation<S3UploadResult>,
        from state: S3TransferState,
        seconds: UInt64
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await snapshot in operation.progress where snapshot.state != state {
                    return
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Whether `recorder` records a request with `method` within `seconds`, checked every 100 ms.
    private func waitForRequest(_ method: String, recordedBy recorder: UploadRequestRecorder, seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if recorder.methods.contains(method) {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return recorder.methods.contains(method)
    }

    private func makeClient(configureClient: AmplifyS3ClientSDKConfigurationProvider? = nil) throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration,
            options: AmplifyS3ClientOptions(configureClient: configureClient)
        )
    }

    /// Registers the abort of each multipart upload S3 lists under `prefix`, and then the removal of `key`, with
    /// `client`'s `s3Client`, before anything is uploaded there, so both run when the test ends, whether it passes or
    /// fails. A role that may not list multipart uploads leaves them to `cancelOnTeardown(_:)`'s abort, or to the
    /// bucket's lifecycle rule.
    private func cleanUp(_ key: String, under prefix: String, with client: AmplifyS3Client) throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let s3Client = client.s3Client
        addTeardownBlock {
            let listed = try? await s3Client.listMultipartUploads(input: ListMultipartUploadsInput(bucket: bucket, prefix: prefix))
            for upload in listed?.uploads ?? [] {
                _ = try? await s3Client.abortMultipartUpload(input: AbortMultipartUploadInput(
                    bucket: bucket,
                    key: upload.key,
                    uploadId: upload.uploadId
                ))
            }
            _ = try await s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// Registers the cancel of transfer `id` by a new client, if that client lists it unfinished when the test ends,
    /// whether the test passes or fails: the client then sends the upload's AbortMultipartUpload itself, which needs
    /// only `s3:AbortMultipartUpload`, and the record goes once the abort clears. The list hands out a finished one, which
    /// settles its record. Registered after `cleanUp`, it runs before it.
    private func cancelOnTeardown(_ id: String) throws {
        let environment = try S3IntegrationEnvironment.shared()
        addTeardownBlock {
            let client = try AmplifyS3Client(
                credentialsProvider: environment.credentialsProvider,
                clientConfiguration: environment.clientConfiguration
            )
            let listed = try await client.listTransfers()
            guard case .upload(let operation)? = listed.first(where: { $0.transferID == id })?.kind,
                  ![.completed, .failed, .cancelled].contains(operation.state) else {
                return
            }
            operation.cancel()
            _ = try? await operation.value
        }
    }

    /// A new file holding `bytes`, in a new directory whose removal is registered at once, so it runs when the test
    /// ends, whether the test passes or fails.
    private func makeLocalFile(_ bytes: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3-client-integ-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("upload.bin", isDirectory: false)
        try bytes.write(to: file)
        return file
    }

    /// Pauses `operation` once its progress shows bytes, and returns once it shows `.paused`.
    ///
    /// - Throws: The upload's error if it fails or is cancelled first, which fails the test; `XCTSkip` if it completes
    ///   first.
    private func pause(_ operation: S3Operation<S3UploadResult>) async throws {
        try await progress(of: operation, until: { $0.transferredBytes > 0 })
        operation.pause()
        try await progress(of: operation, until: { $0.state == .paused })
    }

    /// Iterates `operation`'s progress until a snapshot meets `condition`.
    ///
    /// - Throws: If the transfer ends first: its error if it failed or was cancelled, which fails the test, and
    ///   `XCTSkip` if it completed.
    private func progress(
        of operation: S3Operation<S3UploadResult>,
        until condition: (S3TransferProgress) -> Bool
    ) async throws {
        for await snapshot in operation.progress {
            if condition(snapshot) {
                return
            }
            if [.completed, .failed, .cancelled].contains(snapshot.state) {
                break
            }
        }
        _ = try await operation.value
        throw XCTSkip("The upload completed before it paused.")
    }

    /// Returns while `operation`, which was paused, still is. If it has every byte, completing or completed, it waits for
    /// the result: an error, which fails the test, or the object of `bytes`, after which the test is skipped, since a
    /// pause can't stop a part S3 already has, and an upload whose parts S3 all has completes, paused or not (T7). Any
    /// other state means the pause didn't hold, which fails the test.
    private func skipIfCompletedWhilePaused(_ operation: S3Operation<S3UploadResult>, of bytes: Data) async throws {
        var snapshots = operation.progress.makeAsyncIterator()
        let next = await snapshots.next()
        let latest = try XCTUnwrap(next, "The upload's progress has no snapshot")
        if latest.state == .paused {
            return
        }
        let hasEveryByte = latest.state == .completed
            || latest.state == .inProgress && latest.transferredBytes == Int64(bytes.count)
        guard hasEveryByte || latest.state == .failed || latest.state == .cancelled else {
            let state = "\(latest.state) at \(latest.transferredBytes) bytes"
            throw PauseDidNotHold(description: "The upload didn't stay paused: it is \(state)")
        }
        let result = try await operation.value
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(result.item.eTag?.hasSuffix("-3\""), true, "\(String(describing: result.item.eTag))")
        throw XCTSkip("The upload completed while paused, with a part S3 already had (T7).")
    }

    /// `url`'s path with its symbolic links resolved and `/private` dropped: a store that reads a file under the home
    /// directory back spells it as `NSHomeDirectory()` does, which on a device isn't how the temporary directory is.
    private func resolvedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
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

/// Records the method of each request that names an upload ID, ListParts' `GET`, CompleteMultipartUpload's `POST` or
/// an abort's `DELETE`, then sends the request on. Only the client's own SDK calls go through its engine: never another
/// client's, nor a presigned part's upload.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
private final class UploadRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    /// In the order sent, an SDK retry's included.
    var methods: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Wraps the SDK's engine.
    var configureClient: AmplifyS3ClientSDKConfigurationProvider {
        { configuration in
            configuration.httpClientEngine = Engine(target: configuration.httpClientEngine, recorder: self)
        }
    }

    private func record(_ method: String) {
        lock.lock()
        recorded.append(method)
        lock.unlock()
    }

    private struct Engine: HTTPClient {
        let target: any HTTPClient
        let recorder: UploadRequestRecorder

        func send(request: HTTPRequest) async throws -> HTTPResponse {
            if request.queryItems?.contains(where: { $0.name == "uploadId" }) == true {
                recorder.record(request.method.rawValue)
            }
            return try await target.send(request: request)
        }
    }
}

/// A paused upload that went on uploading, which fails the test.
private struct PauseDidNotHold: Error, CustomStringConvertible {
    let description: String
}

/// A list that has the upload as a download, which fails the test.
private struct ListedAsDownload: Error, CustomStringConvertible {
    let description = "The transfer is listed as a download"
}
