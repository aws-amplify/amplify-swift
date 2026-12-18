//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// Reattach of downloads to local files (§5.9) on a fake transport and a manual clock: a download an earlier launch
/// saved meets the tasks its background session kept, and `listTransfers` hands out a finished one once (D17).
final class ReattachDownloadTests: XCTestCase {

    private let id = "download-1"

    // MARK: - A running record

    /// A running download adopts the task of its latest attempt that the session still runs, and takes its file.
    ///
    /// - Given: a download saved in progress, and a session that still runs its attempt 2's task
    /// - When:
    ///    - the transfers are listed, and then that task completes with the object
    /// - Then:
    ///    - the task was resumed and none made; the download completes with the object at its local file
    ///
    func testARunningDownloadAdoptsTheTaskTheSessionStillRuns() async throws {
        let tag = earlierTag(id, attempt: 2)
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let files = try StagedFiles(for: self)
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download(id, to: destination)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.resumedTags, [tag])
        XCTAssertEqual(harness.transport.madeTags, [])
        let file = try files.stage(objectBytes(10))
        harness.transport.emit(.completed(tag, downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: file)))
        let result = try await boundedValue(of: try XCTUnwrap(listed.first).downloadOperation())
        XCTAssertEqual(result.localURL, destination)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
    }

    /// The end of a download's task that finished while the app was gone, which the session reports before it lists
    /// its tasks, waits for the link and completes the download: it isn't dropped as stale (T5).
    ///
    /// - Given: a download saved in progress, whose attempt 1's task finished while the app was gone, so the session
    ///   doesn't list it, and a session that holds its listing
    /// - When:
    ///    - the transfers are listed, the task's 200 arrives while the listing is held, and the listing goes on
    /// - Then:
    ///    - the download completes with that file at its local file, and no task was made
    ///
    func testADownloadsEndReportedBeforeTheLinkCompletesIt() async throws {
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let files = try StagedFiles(for: self)
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download(id, to: destination)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        let file = try files.stage(objectBytes(10))
        harness.transport.emit(.completed(earlierTag(id), downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: file)))
        await listGate.open()
        let listed = try await listing.value

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).downloadOperation())
        XCTAssertEqual(result.localURL, destination)
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A paused download whose earlier launch's pause found its task finished takes that task's 200, which the session
    /// reports at the relaunch, as within a launch (T7): it completes with the file instead of downloading it again.
    ///
    /// - Given: a download saved paused without resume data, whose attempt 1's task finished while the app was gone,
    ///   and a session that holds its listing
    /// - When:
    ///    - the transfers are listed, the task's 200 with its file arrives while the listing is held, and the listing
    ///      goes on
    /// - Then:
    ///    - the download completes with that file at its local file, and no task was made
    ///
    func testAPausedDownloadTakesThe200OfATaskItsPauseFoundFinished() async throws {
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let files = try StagedFiles(for: self)
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download(id, to: destination, state: .paused)])
        let client = try harness.makeClient()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        let file = try files.stage(objectBytes(10))
        harness.transport.emit(.completed(earlierTag(id), downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: file)))
        await listGate.open()
        let listed = try await listing.value

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).downloadOperation())
        XCTAssertEqual(result.localURL, destination)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// The late end of an earlier launch's download task that the session neither listed nor reported before the link
    /// is stale, though the restart repeats its tag, and the file it staged stays: the restart stages its own under
    /// the same name, which its end then brings.
    ///
    /// - Given: a download saved in progress, whose attempt 1's task finished without reporting its end, and a session
    ///   that holds its listing, which then doesn't name that task
    /// - When:
    ///    - the transfers are listed, the restart's attempt 1 is made, and then the earlier task's 200 is reported,
    ///      with its identifier, and its bytes staged under the attempt's name; then the restart's bytes are staged
    ///      there, and its 200 is reported
    /// - Then:
    ///    - the earlier end changes nothing, and its file is left for the restart's; the download completes with the
    ///      restart's bytes at its local file
    ///
    func testAnEarlierLaunchsDownloadEndingAfterTheLinkLeavesTheRestartsFile() async throws {
        let tag = earlierTag(id)
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate, earlierTasks: [tag.taskDescription]))
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download(id, to: destination)])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)
        harness.transport.finishWithoutReporting(tag)
        await listGate.open()
        let listed = try await listing.value
        let operation = try XCTUnwrap(listed.first).downloadOperation()
        let made = await waitUntil { harness.transport.madeTags == [tag] }
        XCTAssertTrue(made, "The restart should repeat attempt 1: \(harness.transport.madeTags)")
        let staging = StagingDirectory(scope: .test, baseDirectory: harness.baseDirectory)
        try staging.create()
        let file = staging.downloadFile(for: tag)
        try objectBytes(10).write(to: file)
        let earlier = try XCTUnwrap(harness.transport.earlierLaunchTasks.first)

        let headers = ["ETag": "\"etag-1\"", "Content-Length": "10"]
        harness.transport.emit(.completed(tag, downloaded(headers: headers, file: file), task: earlier.identifier))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try objectBytes(20).write(to: file)
        harness.transport.emit(.completed(tag, downloaded(headers: ["ETag": "\"etag-2\"", "Content-Length": "20"], file: file)))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(20))
    }

    /// Of a download's two tasks, the older attempt's is stale and cancelled, and the latest's adopted.
    ///
    /// - Given: a download saved in progress, and a session that runs its attempts 1 and 2
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - attempt 1's task was cancelled; attempt 2's was resumed, and not cancelled
    ///
    func testAStaleAttemptsTaskIsCancelledAndTheLatestAdopted() async throws {
        let tags = [earlierTag(id, attempt: 1), earlierTag(id, attempt: 2)]
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: tags.map(\.taskDescription)))
        await harness.seed([TransferRecord.download(id, to: harness.locals.url("video.mp4"))])
        let client = try harness.makeClient()

        _ = try await client.listTransfers()

        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true, false])
        XCTAssertEqual(harness.transport.resumedTags, [tags[1]])
    }

    /// An adopted task of a download pinned to a version may have been made from resume data, so a resumed response of
    /// another version isn't taken, since URLSession may have joined two versions' bytes: the download starts again,
    /// with `If-Match` on its version, and the response's file goes.
    ///
    /// - Given: a download saved in progress, pinned to `etag-1`, whose session still runs its attempt 1's task
    /// - When:
    ///    - the transfers are listed, and that task's 206 of the object's 10 bytes brings `etag-2`
    /// - Then:
    ///    - attempt 2's task is made, a GET with `If-Match: "etag-1"`, and the first response's file is deleted
    ///
    func testAnAdoptedTasksResponseOfAnotherVersionStartsTheDownloadAgain() async throws {
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let files = try StagedFiles(for: self)
        await harness.seed([TransferRecord.download(id, to: harness.locals.url("video.mp4"), eTag: "\"etag-1\"")])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        _ = try await client.listTransfers()
        await coordinator.quiesce()

        let file = try files.stage(objectBytes(10))
        let headers = ["ETag": "\"etag-2\"", "Content-Range": "bytes 0-9/10"]
        harness.transport.emit(.completed(earlierTag(id), downloaded(206, headers: headers, file: file)))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, attempt: 2)])
        XCTAssertEqual(harness.transport.madeRequests.first?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// A ranged download that restarts keeps its record's range and acceleration.
    ///
    /// - Given: a download of bytes 0 to 1,023, accelerated, saved in progress, pinned to `etag-1`, with no task left
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it is listed with the range's 1,024 bytes to go; its one task is a GET of the accelerated endpoint with
    ///      `Range: bytes=0-1023` and `If-Match: "etag-1"`
    ///
    func testARangedDownloadRestartsWithItsRangeAndAcceleration() async throws {
        let harness = try ReattachHarness(for: self)
        var record = TransferRecord.download(id, to: harness.locals.url("video.mp4"), eTag: "\"etag-1\"")
        record.bytesRange = .closed(0 ... 1_023)
        record.useAccelerateEndpoint = true
        await harness.seed([record])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(try XCTUnwrap(listed.first).downloadOperation().handle.snapshot.totalBytes, 1_024)
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id)])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.download)
        XCTAssertEqual(request.url?.host, "my-app-bucket.s3-accelerate.amazonaws.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-1023")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
    }

    /// A download of its object's bytes from an offset to the end restarts with the same range, its size still unknown.
    ///
    /// - Given: a download of the bytes from 1,024 to the object's end, saved in progress, pinned to `etag-1`, with no
    ///   task left
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it is listed with no total yet; its one task is a GET with `Range: bytes=1024-` and `If-Match: "etag-1"`
    ///
    func testADownloadFromAnOffsetRestartsWithItsRange() async throws {
        let harness = try ReattachHarness(for: self)
        var record = TransferRecord.download(id, to: harness.locals.url("video.mp4"), eTag: "\"etag-1\"")
        record.bytesRange = .from(1_024)
        await harness.seed([record])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertNil(try XCTUnwrap(listed.first).downloadOperation().handle.snapshot.totalBytes)
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id)])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1024-")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
    }

    // MARK: - A finished record

    /// A finished download no handle got is listed once, as a download, with its local file and result at once, and its
    /// record then goes; a ranged one's final snapshot counts the range's bytes.
    ///
    /// - Given: a download of bytes 0 to 1,023 of a 5,000-byte object, saved completed and not delivered, and a failed
    ///   download, not delivered
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has both as downloads, with their local files; the first's `value` names its local file and
    ///      the object, and its snapshot is 1,024 of 1,024 bytes, completed; the second's `value` throws its saved
    ///      error; both records are deleted, and the second list is empty
    ///
    func testAFinishedDownloadRecordIsListedOnceWithItsFile() async throws {
        let harness = try ReattachHarness(for: self)
        let completedFile = harness.locals.url("video.mp4")
        let failedFile = harness.locals.url("song.mp3")
        var completed = TransferRecord.download(id, to: completedFile, created: 1).finished(.completed, eTag: "\"etag-1\"", versionID: "version-1")
        completed.bytesRange = .closed(0 ... 1_023)
        completed.size = 5_000
        let failure = S3Error.accessDenied("Access to the object was denied.", "Check the credentials' permissions.")
        let failed = TransferRecord.download("download-2", to: failedFile, key: "public/song.mp3", created: 2).finished(.failed, error: failure)
        await harness.seed([completed, failed])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [id, "download-2"])
        XCTAssertEqual(listed.map(\.localURL), [completedFile, failedFile])
        let operation = try XCTUnwrap(listed.first).downloadOperation()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_024, totalBytes: 1_024, state: .completed))
        let result = try await operation.value
        XCTAssertEqual(result.localURL, completedFile)
        XCTAssertEqual(result.item.path, "public/video.mp4")
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(result.item.versionID, "version-1")
        do {
            _ = try await listed[1].downloadOperation().value
            XCTFail("Expected the saved failure")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "accessDenied",
                description: "Access to the object was denied.",
                suggestion: "Check the credentials' permissions."
            ))
        }
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["delete", "delete"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    /// A finished ranged download read from the store counts only the bytes the object had, which S3 sent, as the
    /// download counted them in its own launch: a range past the object's end isn't counted whole.
    ///
    /// - Given: downloads saved completed and not delivered: of bytes 100 to 199 of a 150-byte object, of bytes 1,000
    ///   to the last of a 1,900-byte object, of the bytes from 1,000 of a 1,900-byte object, and of bytes 0 to 1,023
    ///   with no object size saved
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - their snapshots are 50 of 50, 900 of 900, 900 of 900, and 1,024 of 1,024 bytes, completed
    ///
    func testAFinishedRangedDownloadCountsOnlyTheBytesTheObjectHad() async throws {
        let harness = try ReattachHarness(for: self)
        let ranges: [(range: S3ByteRange, size: Int64?)] = [
            (.closed(100 ... 199), 150),
            (.closed(1_000 ... .max), 1_900),
            (.from(1_000), 1_900),
            (.closed(0 ... 1_023), nil)
        ]
        let records = ranges.enumerated().map { index, saved in
            var record = TransferRecord.download("download-\(index)", to: harness.locals.url("\(index).mp4"), created: TimeInterval(index))
                .finished(.completed, eTag: "\"etag-\(index)\"")
            record.bytesRange = saved.range
            record.size = saved.size
            return record
        }
        await harness.seed(records)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["download-0", "download-1", "download-2", "download-3"])
        XCTAssertEqual(try listed.map { try $0.downloadOperation().handle.snapshot }, [
            S3TransferProgress(transferredBytes: 50, totalBytes: 50, state: .completed),
            S3TransferProgress(transferredBytes: 900, totalBytes: 900, state: .completed),
            S3TransferProgress(transferredBytes: 900, totalBytes: 900, state: .completed),
            S3TransferProgress(transferredBytes: 1_024, totalBytes: 1_024, state: .completed)
        ])
    }

    /// A download of this launch that finishes after its operation is released is listed once, with its local file.
    ///
    /// - Given: a download to a local file whose operation was released while it ran, and which then completed
    /// - When:
    ///    - the transfers are listed, and listed again
    /// - Then:
    ///    - the first list has it as a download, its `value` naming its local file at once; the second list is empty
    ///
    func testADownloadFileFinishingWithNoHandleIsListedOnce() async throws {
        let harness = try ReattachHarness(for: self)
        let files = try StagedFiles(for: self)
        let destination = harness.locals.url("video.mp4")
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        var operation: S3Operation<S3DownloadResult>? = client.downloadFile(path: .fromString("public/video.mp4"), local: destination)
        let transferID = try XCTUnwrap(operation).transferID
        let tag = TaskTag(transfer: TransferID(transferID), part: 0, attempt: 1)
        await coordinator.quiesce()
        operation = nil
        await coordinator.quiesce()
        let file = try files.stage(objectBytes(10))
        harness.transport.emit(.completed(tag, downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: file)))
        await coordinator.quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [transferID])
        let result = try await XCTUnwrap(listed.first).downloadOperation().value
        XCTAssertEqual(result.localURL, destination)
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }
}
