//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// `downloadFile` on a fake transport and a manual clock: the request it sends, the move of its staged file to the local
/// file, its value, the checks on the local URL, and the files it leaves behind: the downloaded one, at the local URL,
/// only when it succeeds.
final class DownloadFileTests: XCTestCase {

    // MARK: - The value

    /// A download moves its staged file to the local file, and its value is the local URL and the object its response
    /// headers describe.
    ///
    /// - Given: a running download of `public/photo.jpg` to a local URL with no file there
    /// - When:
    ///    - its task completes with 200, the headers S3 sends with an object, and a staged file of 100 bytes
    /// - Then:
    ///    - the value's `localURL` is the local URL, and its item has the key, the size, the date, the ETag with its
    ///      quotes, the content type, the metadata without its prefix and the version ID; the local file has the staged
    ///      bytes, the staged file is gone, and the final snapshot is 100 of 100 bytes, completed
    ///
    func testADownloadMovesItsStagedFileToTheLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(headers: [
            "Content-Length": "100",
            "Content-Type": "image/jpeg",
            "Etag": "\"etag-1\"",
            "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT",
            "x-amz-version-id": "version-1",
            "x-amz-meta-camera": "X100",
            "x-amz-request-id": "REQUEST1"
        ], file: try files.stage(objectBytes(100)))))
        let result = try await operation.value

        XCTAssertEqual(result, S3DownloadResult(
            item: S3Item(
                path: "public/photo.jpg",
                size: 100,
                lastModified: ISO8601DateFormatter().date(from: "2026-10-21T07:28:00Z"),
                eTag: "\"etag-1\"",
                contentType: "image/jpeg",
                metadata: ["camera": "X100"],
                versionID: "version-1"
            ),
            localURL: local
        ))
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(100))
        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A download to a file sends the GET `downloadData` sends, with its range, and writes the range's bytes.
    ///
    /// - Given: a client for `my-app-bucket` in `us-east-1`
    /// - When:
    ///    - it downloads bytes 100 to 199 of `public/photo.jpg` to a local file, and the task completes with 206,
    ///      `Content-Range: bytes 100-199/5000` and the range's 100 bytes staged
    /// - Then:
    ///    - its one task was a GET of the key on the bucket's regional host, presigned for 50 minutes, with
    ///      `Range: bytes=100-199`; the local file has the range's bytes, the item's size is 5,000, and the final
    ///      snapshot is 100 of 100 bytes, completed
    ///
    func testARangedDownloadWritesTheRange() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let bytes = Data(objectBytes(200).suffix(100))
        let operation = client.downloadFile(
            path: .fromString("public/photo.jpg"),
            local: local,
            options: S3DownloadFileOptions(bytesRange: .closed(100 ... 199))
        )
        await client.coordinator().quiesce()

        let headers = ["Content-Length": "100", "Content-Range": "bytes 100-199/5000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(), downloaded(206, headers: headers, file: try files.stage(bytes))))
        let result = try await operation.value

        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.download)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(request.url?.path, "/public/photo.jpg")
        XCTAssertEqual(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?
            .first { $0.name == "X-Amz-Expires" }?.value, "3000")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=100-199")
        XCTAssertEqual(try Data(contentsOf: local), bytes)
        XCTAssertEqual(result.item.size, 5_000)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A download to a file from a bucket its options name is presigned for that bucket's host and runs on that
    /// bucket's coordinator; a `fromOutputs` name that `buckets` doesn't have fails the operation before it returns.
    ///
    /// - Given: a client whose `buckets` has "archive", `my-archive` in `ap-south-1`
    /// - When:
    ///    - it downloads to local files from `fromBucketInfo` `my-other-bucket` in `us-west-2`, from `fromOutputs`
    ///      "archive", and from `fromOutputs` "photos"
    /// - Then:
    ///    - the first two requests are for `my-other-bucket.s3.us-west-2.amazonaws.com` and
    ///      `my-archive.s3.ap-south-1.amazonaws.com`, each transfer on its own bucket's coordinator, of the two built;
    ///      the third operation had already failed when it returned, with `.validation` naming the missing bucket, and
    ///      made no task
    ///
    func testTheBucketComesFromTheOptions() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(
                region: "us-east-1",
                bucket: "my-app-bucket",
                buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "ap-south-1")]
            ),
            dependencies: harness.dependencies
        )
        let locals = try LocalFiles(for: self)
        let path = S3Path.fromString("public/photo.jpg")
        let other = S3BucketInfo(bucketName: "my-other-bucket", region: "us-west-2")
        let fromInfo = client.downloadFile(path: path, local: locals.url("info.jpg"), options: S3DownloadFileOptions(bucket: .fromBucketInfo(other)))
        let fromOutputs = client.downloadFile(path: path, local: locals.url("outputs.jpg"), options: S3DownloadFileOptions(bucket: .fromOutputs(name: "archive")))
        let unknown = client.downloadFile(path: path, local: locals.url("unknown.jpg"), options: S3DownloadFileOptions(bucket: .fromOutputs(name: "photos")))
        XCTAssertEqual(unknown.state, .failed)
        let scopes = [TransferScope(bucket: "my-other-bucket", region: "us-west-2"), TransferScope(bucket: "my-archive", region: "ap-south-1")]
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for scope in scopes {
            await client.coordinator(for: scope).quiesce()
        }

        let requests = Dictionary(uniqueKeysWithValues: zip(harness.transport.madeTags, harness.transport.madeRequests))
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[fromInfo.tag()]?.download?.url?.host, "my-other-bucket.s3.us-west-2.amazonaws.com")
        XCTAssertEqual(requests[fromOutputs.tag()]?.download?.url?.host, "my-archive.s3.ap-south-1.amazonaws.com")
        for scope in scopes {
            let count = await client.coordinator(for: scope).transferCount
            XCTAssertEqual(count, 1, "\(scope)")
        }
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        unknown.cancel()
        do {
            _ = try await unknown.value
            XCTFail("Expected the download to fail")
        } catch {
            assertValidation(
                error,
                "No bucket named \"photos\" is in AmplifyS3ClientConfiguration.buckets.",
                suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
            )
        }
    }

    /// A download to a file runs on the coordinator of its client's `cacheIdentifier` and is saved in that scope's own
    /// store file, apart from a client of the same bucket with none.
    ///
    /// - Given: two clients of `my-app-bucket` on one registry, one with the `cacheIdentifier` "user-a" and one with
    ///   none, whose stores are SQLite stores in one temporary directory
    /// - When:
    ///    - each downloads an object to a local file
    /// - Then:
    ///    - the registry has a coordinator for the bucket's shared scope and one for its "user-a" scope, and each holds
    ///      only its own client's download; the two scopes' store files differ, and each store holds only its own
    ///      download's record
    ///
    func testEachCacheIdentifierRunsAndSavesOnItsOwnScope() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let made = Locked<[TransferScope: SQLiteTransferStore]>([:])
        let harness = CoordinatorHarness { scope, _ in
            let store = SQLiteTransferStore(scope: scope, baseDirectory: base, homeDirectory: testHome)
            made.update { $0[scope] = store }
            return store
        }
        let shared = try harness.makeClient()
        let user = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"), dependencies: harness.dependencies)
        let userScope = TransferScope(bucket: "my-app-bucket", region: "us-east-1", cacheIdentifier: "user-a")
        let locals = try LocalFiles(for: self)

        let sharedDownload = shared.downloadFile(path: .fromString("public/photo.jpg"), local: locals.url("shared.jpg"))
        let userDownload = user.downloadFile(path: .fromString("private/user-a/photo.jpg"), local: locals.url("user.jpg"))

        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for (scope, operation) in [(TransferScope.test, sharedDownload), (userScope, userDownload)] {
            let coordinator = try XCTUnwrap(harness.registry.state(of: scope)?.coordinator, "\(scope)")
            await coordinator.quiesce()
            let held = await Set(coordinator.transfers.keys)
            XCTAssertEqual(held, [TransferID(operation.transferID)], "\(scope)")
            let store = try XCTUnwrap(made.value[scope], "\(scope)")
            _ = try await store.open()
            let saved = try await store.load()
            XCTAssertEqual(saved.map(\.record.id), [TransferID(operation.transferID)], "\(scope)")
        }
        let files = [TransferScope.test, userScope].map { TransferStoreLocation(scope: $0, baseDirectory: base).storeFile }
        XCTAssertNotEqual(files[0], files[1])
        for file in files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
        }
    }

    /// A file already at the local URL is replaced by the download.
    ///
    /// - Given: a local file holding other bytes, and a running download to it
    /// - When:
    ///    - its task completes with 64 bytes staged
    /// - Then:
    ///    - the local file has the 64 bytes, its directory holds nothing else, and the staged file is gone
    ///
    func testAFileAtTheLocalURLIsReplaced() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("an older photo".utf8).write(to: local)
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))
        _ = try await operation.value

        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(files.remaining, [])
    }

    /// The downloaded file is backed up, as a file the app writes is, though its staged file was excluded from backup.
    ///
    /// - Given: a running download whose staged file the test excludes from backup itself, as no staged file of the
    ///   client's is, its flag settled since macOS may set it asynchronously
    /// - When:
    ///    - its task completes
    /// - Then:
    ///    - the local file reads as backed up, within 10 seconds
    ///
    func testTheDownloadedFileIsBackedUp() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let staged = try files.stage(objectBytes(64))
        try excludeFromBackup(staged)
        let settled = await waitUntil { (try? isExcludedFromBackup(staged)) ?? false }
        XCTAssertTrue(settled, "The staged file's flag didn't settle")
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: staged)))
        _ = try await operation.value

        let backedUp = await waitUntil { (try? isExcludedFromBackup(local)) == false }
        XCTAssertTrue(backedUp, "The downloaded file is still excluded from backup")
    }

    // MARK: - The local file's failures

    /// A local URL whose directory doesn't exist fails the download with `.localFile` once its bytes have arrived, and
    /// its staged file is deleted.
    ///
    /// - Given: a running download to a local URL in a directory that doesn't exist
    /// - When:
    ///    - its task completes with 200 and a staged file
    /// - Then:
    ///    - the value throws `.localFile` saying the directory does not exist, with a failed final snapshot; the staged
    ///      file is gone, and nothing was created
    ///
    func testAMissingDirectoryFailsWithLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.directory.appendingPathComponent("missing/photo.jpg", isDirectory: false)
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))

        do {
            _ = try await operation.value
            XCTFail("Expected the move to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL's directory does not exist.",
                suggestion: "Create the directory, or pass a local URL in one that exists, then start the download again."
            ))
        }
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(locals.remaining, [])
    }

    /// A directory at the local URL is never replaced: the download fails with `.localFile`, and the directory and what
    /// it holds stay as they were.
    ///
    /// - Given: a directory with a file in it, and a running download to the directory's path, given as a file's URL
    /// - When:
    ///    - the task completes with a staged file
    /// - Then:
    ///    - the value throws `.localFile` saying a download doesn't replace a directory; the directory still holds its
    ///      file, and the staged file is gone
    ///
    func testADirectoryAtTheLocalURLIsNotReplaced() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let directory = try LocalFiles(for: self).url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: directory.appendingPathComponent("kept.jpg"))
        let operation = client.downloadFile(
            path: .fromString("public/photo.jpg"),
            local: URL(fileURLWithPath: directory.path, isDirectory: false)
        )
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))

        do {
            _ = try await operation.value
            XCTFail("Expected the move to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL is a directory, which a download doesn't replace.",
                suggestion: "Pass the URL of a file to write, then start the download again."
            ))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["kept.jpg"])
        XCTAssertEqual(files.remaining, [])
    }

    /// A local URL no file can be moved to fails through the transfer before its path resolves, so nothing is sent or
    /// saved.
    ///
    /// - Given: a client whose identity ID provider counts its calls, and whose store records its writes
    /// - When:
    ///    - it downloads an identity path to an `https` URL, to a file URL with a relative path, and to a directory's
    ///      file URL
    /// - Then:
    ///    - each value throws `.validation` for its URL; the provider was never called, no task was made, and the store
    ///      was never written
    ///
    func testAnInvalidLocalURLFailsBeforeThePathResolves() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let calls = Locked(0)
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                calls.update { $0 += 1 }
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )
        let path = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }
        let directory = URL(fileURLWithPath: try LocalFiles(for: self).directory.path, isDirectory: true)
        let cases: [(URL, String)] = [
            (try XCTUnwrap(URL(string: "https://example.com/photo.jpg")), "The local URL is not a file URL."),
            (try XCTUnwrap(URL(string: "file:photo.jpg")), "The local URL's path is not absolute."),
            (directory, "The local URL names a directory.")
        ]

        for (local, description) in cases {
            let operation = client.downloadFile(path: path, local: local)
            // A no-op once the check has failed it; on a regression it stops `value` waiting forever.
            operation.cancel()
            do {
                _ = try await operation.value
                XCTFail("Expected \(description)")
            } catch {
                assertValidation(error, description)
            }
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
    }

    /// A download that fails or is cancelled before its file is moved leaves no new file at the local URL, a file
    /// already there as it was, and no staged file.
    ///
    /// - Given: a download to a local URL with no file there, and one to a local file holding other bytes
    /// - When:
    ///    - the first's task completes with 404 `NoSuchKey` and its error body staged; the second, once it has
    ///      received 40 bytes, is cancelled
    /// - Then:
    ///    - the first throws `.notFound` and the second `.cancelled`; the first local URL has no file, the second its
    ///      old bytes; the second's task was cancelled, and no staged file is left
    ///
    func testAFailedDownloadLeavesTheLocalURLAsItWas() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        try Data("an older photo".utf8).write(to: locals.url("kept.jpg"))
        let coordinator = client.coordinator()
        let missing = client.downloadFile(path: .fromString("public/missing.jpg"), local: locals.url("missing.jpg"))
        let cancelled = client.downloadFile(path: .fromString("public/photo.jpg"), local: locals.url("kept.jpg"))
        await coordinator.quiesce()

        let xml = S3Responses.errorXML(code: "NoSuchKey", message: "The specified key does not exist.")
        harness.transport.emit(.completed(missing.tag(), .success(TaskResponse(statusCode: 404, body: xml, file: try files.stage(xml)))))
        harness.transport.emit(.progress(cancelled.tag(), bytes: 40, total: 100))
        cancelled.cancel()

        for (operation, caseName) in [(missing, "notFound"), (cancelled, "cancelled")] {
            do {
                _ = try await operation.value
                XCTFail("Expected .\(caseName)")
            } catch {
                XCTAssertEqual((error as? S3Error)?.caseName, caseName, "\(error)")
            }
        }
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(locals.remaining, ["kept.jpg"])
        XCTAssertEqual(try Data(contentsOf: locals.url("kept.jpg")), Data("an older photo".utf8))
        XCTAssertEqual(harness.transport.cancelledTags, [cancelled.tag()])
        XCTAssertEqual(files.remaining, [])
    }

    // MARK: - Pause and cancel while moving

    /// A pause or a cancel that comes while the staged file is moved does nothing: the move changes the app's file, so
    /// the download ends as the move does.
    ///
    /// - Given: a download whose task completed, and whose move waits for the held blocking-I/O queue
    /// - When:
    ///    - it is paused and cancelled, and then the queue is let go
    /// - Then:
    ///    - it stays in progress until then; the value is the download, the local file has its bytes, and the final
    ///      snapshot is completed
    ///
    func testAPauseOrCancelWhileMovingDoesNothing() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))
        await coordinator.barrier()

        operation.pause()
        operation.cancel()
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .inProgress)
        held.signal()
        let result = try await operation.value

        XCTAssertEqual(result.localURL, local)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 64, totalBytes: 64, state: .completed))
    }

    // MARK: - A move that waits for its protection class

    /// A download whose file can't take its directory's protection class yet, as while the device is locked, stays in
    /// progress with its staged file, and is moved once the class can be set, at its next try.
    ///
    /// - Given: a client whose moves can't set a class while the device is locked, in a local directory reported as
    ///   `complete`, and a running download there
    /// - When:
    ///    - its task completes while the device is locked; then the device is unlocked, and the clock moves to the next
    ///      try, 10 s on
    /// - Then:
    ///    - while locked, the download is in progress and unfinished, nothing is at the local URL, and the staged file
    ///      is kept; then the value's local URL is the local file, which has the bytes, and no staged file is left
    ///
    func testADownloadWhoseFileCantBeProtectedYetMovesOnceItCan() async throws {
        let isLocked = Locked(true)
        let harness = CoordinatorHarness(fileProtection: .locked(isLocked, directoryClass: .complete))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))
        await coordinator.quiesce()
        let retry = harness.clock.now() + DownloadMachine.protectionRetryDelay
        let armed = await waitUntil { harness.clock.deadlines == [retry] }
        XCTAssertTrue(armed, "\(harness.clock.deadlines)")
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        XCTAssertEqual(files.remaining.count, 1)

        isLocked.update { $0 = false }
        harness.clock.advance(to: retry)
        let moved = await waitUntil { operation.state == .completed }
        guard moved else {
            // Ends a download that never moved, so `value` can't hang the test.
            operation.cancel()
            return XCTFail("The download stayed \(operation.state)")
        }
        let result = try await operation.value

        XCTAssertEqual(result.localURL, local)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 64, totalBytes: 64, state: .completed))
    }

    /// A cancel while the move waits for its protection class ends the download: the file at the local URL is as it
    /// was, and the staged file is deleted.
    ///
    /// - Given: a client whose moves can't set a class, a local file holding other bytes in a directory reported as
    ///   `complete`, and a download to it whose task completed, so its move waits
    /// - When:
    ///    - it is cancelled
    /// - Then:
    ///    - the value throws `.cancelled`; the local file has its old bytes and nothing is beside it, and no staged file
    ///      is left
    ///
    func testACancelWhileTheMoveWaitsLeavesTheLocalFileAndNoStagedFile() async throws {
        let harness = CoordinatorHarness(
            fileProtection: .refusing(directoryClass: .complete, fileClass: .completeUntilFirstUserAuthentication)
        )
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("an older photo".utf8).write(to: local)
        let coordinator = client.coordinator()
        let operation = client.downloadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(files.remaining.count, 1)

        operation.cancel()

        let ended = await waitUntil { operation.state != .inProgress }
        XCTAssertTrue(ended, "The download stayed in progress")
        if ended {
            do {
                _ = try await operation.value
                XCTFail("Expected the download to be cancelled")
            } catch {
                XCTAssertEqual((error as? S3Error)?.caseName, "cancelled", "\(error)")
            }
        }
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(try Data(contentsOf: local), Data("an older photo".utf8))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(files.remaining, [])
    }

    // MARK: - A refused move

    /// A move a draining coordinator refuses deletes the staged file, and the download fails with the coordinator's
    /// error. A drain waits for every task's completion, so the coordinator is marked draining by hand.
    ///
    /// - Given: a running download to a local file, on a coordinator then marked draining
    /// - When:
    ///    - its task completes with 200 and a staged file
    /// - Then:
    ///    - the value throws the stopped-transfers error, with a failed final snapshot; the staged file is gone, and
    ///      nothing is at the local URL
    ///
    func testAMoveADrainingCoordinatorRefusesDeletesTheStagedFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = harness.makeCoordinator()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let machine = DownloadMachine(
            path: .fromString("public/photo.jpg"),
            target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            accelerate: false,
            range: nil,
            destination: .file(local)
        )
        let handle = TransferHandle<S3DownloadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        let operation = S3Operation(handle: handle)
        let request = TransferRequest(
            id: machine.id,
            machine: machine,
            handle: handle,
            operation: operation,
            context: client.core.context,
            isPersisted: true
        )
        coordinator.inbox.yield(.submit(request))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])

        await coordinator.markDraining()
        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))

        do {
            _ = try await operation.value
            XCTFail("Expected the move to be refused")
        } catch {
            let stopped = TransferCoordinator.stoppedTransfers
            assertS3Error(error, ExpectedS3Error(
                caseName: stopped.caseName,
                description: stopped.errorDescription,
                suggestion: stopped.recoverySuggestion
            ))
        }
        await coordinator.blockingIO.flush()

        XCTAssertEqual(operation.state, .failed)
        XCTAssertEqual(files.remaining, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        withExtendedLifetime(client) {}
    }
}
