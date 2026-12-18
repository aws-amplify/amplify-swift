//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// Startup cleanup's sweep of the bucket's staging directory (§5.9), on a fake transport, with S3's calls scripted: it
/// deletes what no transfer needs, checked against the transfers as they stand once the directory is listed, and
/// touches no other bucket's directory.
final class StartupCleanupSweepTests: XCTestCase {

    /// The sweep keeps the staged files of the live transfers, and deletes every other entry: the files of no transfer,
    /// those an earlier launch left of a result kept for `listTransfers`, which needs none, as one reattach can't
    /// resume, those of a record the coordinator neither runs nor keeps, as one that only waits for its abort, and
    /// entries whose names aren't a staged file's.
    ///
    /// - Given: a store holding a paused upload, a completed upload no handle got, a delivered cancelled multipart
    ///   upload whose abort S3 fails, and an `uploadData` upload the coordinator can't resume, its record having lost
    ///   its file's size; a staged file of each of the first two in the bucket's staging directory and the paused
    ///   upload's link to its file, a part copy and a part's link of the cancelled upload, the `uploadData` upload's
    ///   copy of its data and a response of it, and beside them a part copy, a data file, a download and an upload's
    ///   link of no transfer, `notes.txt`, `.DS_Store`, a part copy's name without its attempt, and a directory
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - only the paused upload's files are left
    ///
    func testTheSweepDeletesOnlyWhatNoTransferNeeds() async throws {
        let harness = try ReattachHarness(for: self)
        let photo = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let video = try harness.locals.file("video.mov", holding: objectBytes(100))
        let data = try stage("unresumable.data", in: harness.staging)
        var unresumable = try TransferRecord.upload("unresumable", of: data, kind: .uploadData, created: 4)
        unresumable.size = nil
        await harness.seed([
            try TransferRecord.upload("paused", of: photo, state: .paused, created: 1),
            try TransferRecord.upload("finished", of: photo, created: 2).finished(.completed),
            try TransferRecord.cancelledMultipart("aborting", of: video).markedDelivered(),
            unresumable
        ])
        harness.s3.failsEveryAbort()
        let kept = ["paused.0.1.response", "paused.0.1.upload"]
        let deleted = [
            "finished.0.1.response", "aborting.1.1.part", "aborting.1.1.upload", "unresumable.data", "unresumable.0.1.response", "ghost.1.1.part",
            "ghost.data", "ghost.0.2.download", "ghost.0.1.upload", "notes.txt", ".DS_Store", "ghost.1.part"
        ]
        for name in kept + deleted where name != "unresumable.data" {
            try stage(name, in: harness.staging)
        }
        try FileManager.default.createDirectory(at: harness.staging.url.appendingPathComponent("leftovers"), withIntermediateDirectories: false)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(entries(of: harness.staging), kept.sorted())
    }

    /// A finished record's staged copy is never read again, so the sweep deletes it whatever the record waits for: one
    /// whose abort keeps failing keeps its record, upload ID and all, but not its files.
    ///
    /// - Given: a delivered cancelled multipart `uploadData` upload's record, written now, still to be aborted with
    ///   `mpu-1`, whose file to upload is its staged copy of its data; that copy and a part copy of it staged; and S3
    ///   failing every abort with a 503
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - the staging directory is empty; S3 got one abort of `mpu-1`; the store still holds the record, unwritten,
    ///      with `mpu-1`
    ///
    func testAFinishedRecordStillToBeAbortedKeepsNoStagedCopy() async throws {
        let harness = try ReattachHarness(for: self)
        let data = try stage("aborting.data", in: harness.staging)
        try stage("aborting.1.1.part", in: harness.staging)
        let record = try TransferRecord.upload("aborting", of: data, kind: .uploadData, partSize: MultipartFixture.partSize, uploadId: "mpu-1")
            .finished(.cancelled, error: UploadMachine.cancelled)
            .markedDelivered()
            .written(ago: 0)
        await harness.seed([record])
        harness.s3.failsEveryAbort()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(entries(of: harness.staging), [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let stored = await harness.store.stored
        XCTAssertEqual(stored, [record])
    }

    /// A coordinator that can't take its staging directory's lock stages nothing, so no file of it is left unlocked for
    /// another process's sweep to delete: an `uploadData` transfer fails as when its bytes can't be written.
    ///
    /// - Given: a directory where the bucket's staging lock file goes, so the lock file can't be opened
    /// - When:
    ///    - a client uploads 100 bytes with `uploadData`
    /// - Then:
    ///    - it fails with `.localFile`, saying the data could not be written to the staging directory, with POSIX's
    ///      `EISDIR` underneath; no task was made, S3 got no call, and nothing was staged
    ///
    func testAnUploadWhoseStagingDirectoryCantBeLockedFails() async throws {
        let harness = try ReattachHarness(for: self)
        try FileManager.default.createDirectory(at: harness.staging.lockFile, withIntermediateDirectories: true)
        let client = try harness.makeClient()

        let operation = client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(100))

        let error = try await uploadFailure(of: operation)
        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "The data to upload could not be written to the transfer's staging directory.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual((error.underlyingError as? POSIXError)?.code, .EISDIR, "\(String(describing: error.underlyingError))")
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(entries(of: harness.staging), [])
    }

    /// The sweep also deletes the copy across volumes that a killed download left beside its local file, for each
    /// download the store holds, and nothing else there.
    ///
    /// - Given: a download saved in progress to `video.mp4`, which is there from before; beside it the hidden copy its
    ///   move across volumes makes, holding 10 bytes, and a hidden `.ghost.download` of no transfer
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - the download's copy is gone; `video.mp4` and `.ghost.download` stay
    ///
    func testACopyAKilledDownloadLeftBesideItsLocalFileIsDeleted() async throws {
        let harness = try ReattachHarness(for: self)
        let video = try harness.locals.file("video.mp4", holding: objectBytes(100))
        await harness.seed([TransferRecord.download("download-1", to: video, eTag: "\"etag-1\"")])
        let copy = DownloadDestination.crossVolumeCopy(of: TransferID("download-1"), beside: video)
        try objectBytes(10).write(to: copy)
        let ghost = video.deletingLastPathComponent().appendingPathComponent(".ghost.download", isDirectory: false)
        try objectBytes(10).write(to: ghost)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertFalse(exists(copy))
        XCTAssertTrue(exists(video))
        XCTAssertTrue(exists(ghost))
    }

    /// A coordinator of another process, whose store keeps its records in memory since this one holds the store's file,
    /// stages its files in the same directory, holding the directory's lock: while it does, the sweep deletes nothing,
    /// and once it has let go, a later coordinator's sweep deletes what no transfer needs.
    ///
    /// - Given: in one base directory, a client of the bucket's store and a client whose store is memory-only, as one
    ///   of another process, whose `uploadData` transfer has staged its bytes and runs its PUT; and a staged file of no
    ///   transfer
    /// - When:
    ///    - the first client lists the transfers; the other upload's PUT then completes, its client is closed, and its
    ///      coordinator drains; then the first client is closed and its coordinator drains, and a new client lists the
    ///      transfers
    /// - Then:
    ///    - the first sweep leaves both files, and says why, and the other upload completes from its staged bytes; the
    ///      later sweep deletes the file of no transfer
    ///
    func testTheSweepLeavesTheFilesOfAnotherProcessesCoordinator() async throws {
        let logs = RecordingLogSink.shared
        let persistent = try ReattachHarness(for: self)
        let otherHarness = CoordinatorHarness { _, _ in InMemoryTransferStore(mode: .memoryOnly) }
        var otherDependencies = otherHarness.dependencies
        otherDependencies.baseDirectory = persistent.baseDirectory
        var other: AmplifyS3Client? = try AmplifyS3Client.test(dependencies: otherDependencies)
        let operation = try XCTUnwrap(other).uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let made = await waitUntil { otherHarness.transport.madeTags.count == 1 }
        XCTAssertTrue(made)
        let staged = persistent.staging.dataFile(for: TransferID(operation.transferID))
        XCTAssertTrue(exists(staged))
        let orphan = try stage("ghost.data", in: persistent.staging)
        let before = logs.recorded.count

        var client: AmplifyS3Client? = try persistent.makeClient()
        let coordinator = try XCTUnwrap(client).coordinator()
        _ = try await XCTUnwrap(client).listTransfers()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertTrue(exists(staged))
        XCTAssertTrue(exists(orphan))
        XCTAssertTrue(logs.recorded.dropFirst(before).contains { $0.hasSuffix("leaves the 2 entries of its staging directory alone: another "
                + "coordinator of its bucket, as one of another process, may be using them, or the directory could not be locked.") })
        let tag = try XCTUnwrap(otherHarness.transport.madeTags.first)
        otherHarness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        await other?.close()
        other = nil
        let otherDrained = await waitUntil { otherHarness.registry.coordinatorCount == 0 }
        XCTAssertTrue(otherDrained)
        await client?.close()
        client = nil
        let drained = await waitUntil { persistent.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)

        let later = try persistent.makeClient()
        _ = try await later.listTransfers()
        await later.coordinator().quiesce()
        await later.coordinator().blockingIO.flush()

        XCTAssertFalse(exists(orphan))
    }

    /// A sweep that can't take the directory's lock, so can't tell whether another coordinator uses the directory,
    /// deletes nothing, and its log says why.
    ///
    /// - Given: a directory where the bucket's staging lock file goes, so the lock file can't be opened, and a staged
    ///   file of no transfer
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - the file stays, and the coordinator logs that it leaves the directory's one entry alone, naming the lock
    ///
    func testTheSweepLeavesItsDirectoryAloneWhileItCantBeLocked() async throws {
        let logs = RecordingLogSink.shared
        let harness = try ReattachHarness(for: self)
        try FileManager.default.createDirectory(at: harness.staging.lockFile, withIntermediateDirectories: true)
        let orphan = try stage("ghost.data", in: harness.staging)
        let before = logs.recorded.count
        let client = try harness.makeClient()

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()
        await client.coordinator().blockingIO.flush()

        XCTAssertTrue(exists(orphan))
        XCTAssertTrue(logs.recorded.dropFirst(before).contains { $0.hasSuffix("leaves the 1 entries of its staging directory alone: "
                + "another coordinator of its bucket, as one of another process, may be using them, or the directory could not be "
                + "locked.") })
    }

    /// A coordinator of another process holds the directory's lock for its multipart uploads' part copies too, so the
    /// sweep leaves them, and the upload completes from them.
    ///
    /// - Given: in one base directory, a client of the bucket's store and a client whose store is memory-only, as one
    ///   of another process, whose multipart upload has copied its one part to the staging directory and runs the
    ///   part's task
    /// - When:
    ///    - the first client lists the transfers; then the part's task completes
    /// - Then:
    ///    - the sweep leaves the part's copy, and says why; the other upload completes
    ///
    func testTheSweepLeavesThePartCopiesOfAnotherProcessesMultipartUpload() async throws {
        let logs = RecordingLogSink.shared
        let persistent = try ReattachHarness(for: self)
        let otherHarness = CoordinatorHarness { _, _ in InMemoryTransferStore(mode: .memoryOnly) }
        let otherS3 = ScriptedS3ServiceClient()
        otherS3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-1")
        }
        otherS3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        var otherDependencies = otherHarness.dependencies
        otherDependencies.baseDirectory = persistent.baseDirectory
        otherDependencies.serviceClientOverride = { _ in otherS3 }
        let other = try AmplifyS3Client.test(options: .uploads(threshold: 100), dependencies: otherDependencies)
        let local = try persistent.locals.file("video.mov", holding: objectBytes(200))
        let operation = other.uploadFile(path: .fromString("public/video.mov"), local: local)
        let made = await waitUntil { otherHarness.transport.madeTags.count == 1 }
        XCTAssertTrue(made)
        let tag = try XCTUnwrap(otherHarness.transport.madeTags.first)
        let copy = persistent.staging.partFile(for: tag)
        XCTAssertTrue(exists(copy))
        let before = logs.recorded.count

        let client = try persistent.makeClient()
        _ = try await client.listTransfers()
        await client.coordinator().quiesce()
        await client.coordinator().blockingIO.flush()

        XCTAssertTrue(exists(copy))
        XCTAssertTrue(logs.recorded.dropFirst(before).contains { $0.hasSuffix("leaves the 1 entries of its staging directory alone: another "
                + "coordinator of its bucket, as one of another process, may be using them, or the directory could not be locked.") })
        otherHarness.transport.emit(.completed(tag, MultipartFixture.uploaded(1)))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
    }

    /// The sweep lists its own bucket's staging directory only: another bucket's files stay, whatever they are.
    ///
    /// - Given: in one base directory, the bucket's staging directory and another bucket's, each with a file of no
    ///   transfer
    /// - When:
    ///    - the bucket's coordinator reattaches and cleans up
    /// - Then:
    ///    - the bucket's file is gone, and the other bucket's stays
    ///
    func testTheSweepLeavesAnotherBucketsStagingDirectoryAlone() async throws {
        let harness = try ReattachHarness(for: self)
        let other = StagingDirectory(scope: TransferScope(bucket: "other-bucket", region: "us-east-1"), baseDirectory: harness.baseDirectory)
        XCTAssertNotEqual(other.url, harness.staging.url)
        let ours = try stage("ghost.1.1.part", in: harness.staging)
        let theirs = try stage("ghost.1.1.part", in: other)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertFalse(exists(ours))
        XCTAssertTrue(exists(theirs))
    }

    /// The live transfers are checked once the directory is listed, so a transfer submitted while the listing runs
    /// keeps its staged file, and runs as any other: the cleanup doesn't fail it.
    ///
    /// - Given: a coordinator no client is bound to, linked to an empty store; a staged response and an upload's link
    ///   of transfer `later`, and the same of no transfer; and the blocking-I/O queue held
    /// - When:
    ///    - a client binds, which starts the cleanup, whose listing waits for the queue; `later` is submitted; then the
    ///      queue goes on, and `later`'s task completes
    /// - Then:
    ///    - the files of no transfer are gone, and `later`'s stay; `later` completes
    ///
    func testATransferSubmittedDuringTheSweepKeepsItsFileAndRuns() async throws {
        let harness = try ReattachHarness(for: self)
        let coordinator = harness.makeUnboundCoordinator()
        await coordinator.finishReattach()
        let laterFile = try stage("later.0.1.response", in: harness.staging)
        let laterLink = try stage("later.0.1.upload", in: harness.staging)
        let orphan = try stage("ghost.0.1.response", in: harness.staging)
        let orphanLink = try stage("ghost.0.1.upload", in: harness.staging)
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        coordinator.blockingIO.queue.async { hold.wait() }
        let client = try harness.makeClient()

        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.barrier()
        let machine = TestTransferMachine(id: TransferID("later"), log: harness.coordinators.log)
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: handle, context: client.core.context)
        await coordinator.barrier()
        hold.signal()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertFalse(exists(orphan))
        XCTAssertFalse(exists(orphanLink))
        XCTAssertTrue(exists(laterFile))
        XCTAssertTrue(exists(laterLink))
        harness.transport.emit(.completed(TaskTag(transfer: machine.id, part: 0, attempt: 1), uploaded()))
        let result = try await boundedValue(of: S3Operation(handle: handle))
        XCTAssertEqual(result.item.path, "public/test.txt")
    }

    /// A staged file a task is being made from stays while the task is made, even once its transfer has gone: its
    /// removal waits for the task, which the session would otherwise refuse for a missing file.
    ///
    /// - Given: a coordinator no client is bound to, linked to an empty store, whose `uploadData` transfer's task is
    ///   being made, held, from its staged data; the transfer is then cancelled, so it is gone; and a staged file of no
    ///   transfer
    /// - When:
    ///    - a client binds, which starts the cleanup, and once the sweep is through, the task is made
    /// - Then:
    ///    - after the sweep, the file of no transfer is gone and the staged data stays; the task is made from it, not
    ///      refused, and then the staged data goes; the cancelled record, which its operation got, is deleted
    ///
    func testAFileATaskIsBeingMadeFromIsKept() async throws {
        let taskGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(taskGate: taskGate))
        let coordinator = harness.makeUnboundCoordinator()
        await coordinator.finishReattach()
        let client = try harness.makeClient()
        let id = TransferID("upload-1")
        let machine = UploadDataMachine(
            id: id,
            path: .fromString("public/data.bin"),
            data: objectBytes(10),
            request: UploadMachine.Request(
                target: MultipartFixture.target,
                contentType: UploadMachine.defaultContentType,
                metadata: [:],
                accelerate: false,
                serverSideEncryption: nil
            ),
            multipartUploadThreshold: 100,
            multipartUploadPartSize: MultipartFixture.partSize
        )
        let handle = TransferHandle<S3UploadResult>(id: id, initial: machine.progress, control: coordinator.control)
        let operation = S3Operation(handle: handle)
        coordinator.inbox.yield(.submit(TransferRequest(
            id: id,
            machine: machine,
            handle: handle,
            operation: operation,
            context: client.core.context,
            isPersisted: true
        )))
        let making = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(making)
        handle.send(.cancel)
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        let staged = harness.staging.dataFile(for: id)
        XCTAssertTrue(exists(staged))
        let orphan = try stage("ghost.data", in: harness.staging)

        coordinator.inbox.yield(.bind(client.core.context))
        let swept = await waitUntil { !exists(orphan) }

        XCTAssertTrue(swept)
        XCTAssertTrue(exists(staged))
        await taskGate.open()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.transport.madeTags, [TaskTag(transfer: id, part: 0, attempt: 1)])
        XCTAssertFalse(exists(staged))
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes, ["upload-1"])
    }
}
