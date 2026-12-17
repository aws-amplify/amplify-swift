//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// `uploadData` on a fake transport and a manual clock, with S3's multipart calls scripted, in a base directory of its
/// own: the bytes it stages on the blocking-I/O queue, a step at a time, the upload of the staged file that follows,
/// which routes as `uploadFile`'s and takes its options, its records, its progress, and the staged file it deletes on
/// every terminal path.
final class UploadDataTests: XCTestCase {

    private let mebibyte = 1_024 * 1_024

    // MARK: - Staging and the route

    /// The bytes are staged to the transfer's own file, and data of the threshold's size goes up with one PUT of it.
    ///
    /// - Given: a client whose threshold is 100 bytes, and 100 bytes of data
    /// - When:
    ///    - it uploads them to `public/notes.txt` as `text/plain`, and the PUT's task completes with an `ETag`
    /// - Then:
    ///    - the one task is a PUT, with `Content-Type: text/plain`, of `<transferID>.data` in the scope's staging
    ///      directory, which holds the bytes; the item has the key, 100 bytes, the `ETag` and the content type; once
    ///      the result is delivered the staging directory is empty, and no S3 call was made
    ///
    func testDataOfTheThresholdsSizeIsStagedThenUploadedWithOnePut() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let bytes = objectBytes(100)

        let operation = harness.client.uploadData(
            path: .fromString("public/notes.txt"),
            data: bytes,
            options: S3UploadDataOptions(contentType: "text/plain")
        )
        await harness.coordinator.quiesce()

        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        XCTAssertEqual(staged.lastPathComponent, "\(operation.transferID).data")
        XCTAssertEqual(harness.stagedFiles, [staged.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
        let (request, file) = try XCTUnwrap(harness.requests[operation.tag()]?.upload)
        XCTAssertEqual(file, staged)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "text/plain")
        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: operation)
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(result.item, S3Item(path: "public/notes.txt", size: 100, eTag: "\"etag-1\"", contentType: "text/plain"))
        XCTAssertEqual(harness.stagedFiles, [])
        XCTAssertEqual(harness.s3.operations, [])
    }

    /// Data over the threshold is a multipart upload of the staged file, whose parts are copies of its slices, and its
    /// records are `uploadData`'s, naming the staged file.
    ///
    /// - Given: a client whose threshold is 100 bytes, a store that records its writes, and 5 MiB and 100 bytes of data
    ///   in a pattern whose period divides no mebibyte, so that a slice cut at a wrong offset shows
    /// - When:
    ///    - it uploads them, and both parts' tasks complete
    /// - Then:
    ///    - S3 got a Create, then a Complete of parts 1 and 2; while they run, the staging directory holds the staged
    ///      file and the two copies, part 1's of the first 5 MiB and part 2's of the last 100 bytes; every record is an
    ///      `uploadData` one whose source is the staged file, with every byte and the 5 MiB part size; once the result
    ///      is delivered the staging directory is empty, and the item has every byte
    ///
    func testDataOverTheThresholdIsAMultipartUploadOfTheStagedFile() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = offsetPattern(5 * mebibyte + 100)

        let operation = harness.client.uploadData(path: .fromString("public/video.mov"), data: bytes)
        await harness.coordinator.quiesce()

        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        let first = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        let second = try XCTUnwrap(harness.requests[operation.partTag(2)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: first), bytes.prefix(5 * mebibyte))
        XCTAssertEqual(try Data(contentsOf: second), bytes.suffix(100))
        XCTAssertEqual(harness.stagedFiles, [staged, first, second].map(\.lastPathComponent).sorted())
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let result = try await boundedValue(of: operation)
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.s3.operations, ["CreateMultipartUpload", "CompleteMultipartUpload"])
        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1, 2])
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        for record in records {
            XCTAssertEqual(record.kind, .uploadData)
            XCTAssertEqual(record.source, staged)
            XCTAssertEqual(record.size, Int64(bytes.count))
            XCTAssertEqual(record.partSize, Int64(5 * mebibyte))
        }
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    /// The client's part size reaches a multipart upload of the staged file, as it reaches `uploadFile`'s.
    ///
    /// - Given: a client whose threshold is 100 bytes and whose part size is 6 MiB, a store that records its writes,
    ///   and 12 MiB of data in a pattern whose period divides no mebibyte
    /// - When:
    ///    - it uploads them, and both parts' tasks complete
    /// - Then:
    ///    - part 1's copy holds the first 6 MiB and part 2's the last 6 MiB; the Complete names parts 1 and 2; every
    ///      record has the 6 MiB part size; the item has every byte
    ///
    func testTheClientsPartSizeReachesTheParts() async throws {
        let store = RecordingTransferStore()
        let partSize = 6 * mebibyte
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(multipartUploadThreshold: 100, multipartUploadPartSize: Int64(partSize)),
            store: store
        )
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = offsetPattern(2 * partSize)

        let operation = harness.client.uploadData(path: .fromString("public/video.mov"), data: bytes)
        await harness.coordinator.quiesce()

        let first = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        let second = try XCTUnwrap(harness.requests[operation.partTag(2)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: first), bytes.prefix(partSize))
        XCTAssertEqual(try Data(contentsOf: second), bytes.suffix(partSize))
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let result = try await boundedValue(of: operation)
        await harness.quiesce()

        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1, 2])
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(Set(records.map(\.partSize)), [Int64(partSize)])
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        harness.s3.assertConsumed()
    }

    /// Data with server-side encryption is a multipart upload whatever its size: at or below the threshold, one part of
    /// the staged file (D19's one-part route).
    ///
    /// - Given: a client whose threshold is 100 bytes, and 10 bytes of data
    /// - When:
    ///    - it uploads them with `.aes256`, and the part's task completes
    /// - Then:
    ///    - the Create asks for `AES256`; the one task is part 1's, a copy of the 10 bytes; the Complete names part 1;
    ///      once the result is delivered the staging directory is empty
    ///
    func testDataWithEncryptionIsOnePartOfTheStagedFile() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = objectBytes(10)

        let operation = harness.client.uploadData(
            path: .fromString("public/secret.txt"),
            data: bytes,
            options: S3UploadDataOptions(serverSideEncryption: .aes256)
        )
        await harness.coordinator.quiesce()

        let create = try XCTUnwrap(harness.s3.inputs("CreateMultipartUpload", as: CreateMultipartUploadInput.self).first)
        XCTAssertEqual(create.serverSideEncryption, .aes256)
        XCTAssertEqual(harness.madeTags(of: operation), [operation.partTag(1)])
        let copy = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        harness.upload(1, of: operation)
        let result = try await boundedValue(of: operation)
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1])
        XCTAssertEqual(result.item.size, 10)
        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    // MARK: - The blocking-I/O queue

    /// The bytes are written on the coordinator's blocking-I/O queue, a dispatch queue, never on the cooperative pool.
    ///
    /// - Given: a client, and a test that holds the coordinator's blocking-I/O queue
    /// - When:
    ///    - it uploads 64 bytes, and later the test lets the queue go
    /// - Then:
    ///    - while the queue is held, the coordinator still applies inputs, the write is in flight, the upload waits at 0
    ///      of 64 bytes, no file is staged and no task is made; once it's let go, the staged file holds the bytes and
    ///      the PUT's task, made from it, runs
    ///
    func testTheBytesAreWrittenOnTheBlockingIOQueue() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let coordinator = harness.coordinator
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        let bytes = objectBytes(64)

        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: bytes)
        await coordinator.barrier()
        let inFlight = await coordinator.effectCount
        XCTAssertEqual(inFlight, 1)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 64, state: .waiting))
        XCTAssertEqual(harness.stagedFiles, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        held.signal()
        await coordinator.quiesce()

        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        XCTAssertEqual(harness.requests[operation.tag()]?.upload?.file, staged)
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// The bytes are written a step at a time, each a work item of its own on the blocking-I/O queue, so the bucket's
    /// other file work runs between steps. Before each step the staging asks whether its machine still wants it, and
    /// one it no longer wants stops there and leaves no file.
    ///
    /// - Given: transfers whose machines want their staging for every ask, for one ask, and for none, and 10 bytes,
    ///   written in steps of 4
    /// - When:
    ///    - the coordinator stages the bytes for each, and the second ask queues work on the blocking-I/O queue
    /// - Then:
    ///    - wanted for every ask, it asks 3 times, before steps of 4, 4 and 2 bytes, the queued work finds the first
    ///      step's 4 bytes, and the file holds the 10; wanted for one, it asks twice, the queued work finds 4 bytes, and
    ///      it stops; wanted for none, it asks once and writes nothing; the last two come back `.cancelled`, with no
    ///      file left
    ///
    func testTheBytesAreWrittenInStepsThatStopOnceNoLongerWanted() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let coordinator = harness.coordinator
        let bytes = objectBytes(10)

        for (wanted, asks, found) in [(Int.max, 3, [4]), (1, 2, [4]), (0, 1, [])] {
            let id = TransferID.new()
            let file = harness.staging.dataFile(for: id)
            let sizes = Locked<[Int]>([])
            let machine = StagingMachine(id: id, wanted: wanted) { ask in
                guard ask == 2 else {
                    return
                }
                coordinator.blockingIO.queue.async {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
                    sizes.update { $0.append(attributes?[.size] as? Int ?? 0) }
                }
            }
            let handle = TransferHandle<S3UploadResult>(id: id, initial: machine.progress, control: coordinator.control)
            coordinator.inbox.yield(.submit(TransferRequest(
                id: id,
                machine: machine,
                handle: handle,
                operation: nil,
                context: harness.client.core.context,
                isPersisted: false
            )))
            await coordinator.barrier()

            let outcome = await TransferCoordinator.stage(bytes, of: id, in: harness.staging, on: coordinator, stepSize: 4)
            await coordinator.blockingIO.flush()

            XCTAssertEqual(machine.asks.value, asks, "wanted for \(wanted)")
            XCTAssertEqual(sizes.value, found, "wanted for \(wanted)")
            switch outcome {
            case .dataStaged(let staged, let stagedFile) where wanted == .max:
                XCTAssertEqual(staged, id)
                XCTAssertEqual(stagedFile, file)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
                try FileManager.default.removeItem(at: file)
            case .stageFailed(let failed, let error) where wanted < .max:
                XCTAssertEqual(failed, id)
                XCTAssertEqual((error as? S3Error)?.caseName, "cancelled", "\(error)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "wanted for \(wanted)")
            default:
                XCTFail("Unexpected \(outcome) when wanted for \(wanted)")
            }
            coordinator.inbox.yield(.command(id, .cancel, sender: handle))
            await harness.quiesce()
            withExtendedLifetime(handle) {}
        }
    }

    /// The coordinator's staging writes in steps of the parts' copies' 8 MiB when it is given no step: a larger write
    /// would hold the bucket's file queue longer, and one of 2 GiB or more would fail.
    ///
    /// - Given: a transfer whose staging is wanted for every ask, and 8 MiB and 1 byte
    /// - When:
    ///    - the coordinator stages them with its default step
    /// - Then:
    ///    - it asks twice, once before each step, and the file holds the bytes
    ///
    func testTheCoordinatorStagesInStepsOfEightMebibytes() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let coordinator = harness.coordinator
        let bytes = offsetPattern(8 * mebibyte + 1)
        let machine = StagingMachine(id: .new(), wanted: .max) { _ in }
        let handle = await submit(machine, to: harness)

        let outcome = await TransferCoordinator.stage(bytes, of: machine.id, in: harness.staging, on: coordinator)

        XCTAssertEqual(machine.asks.value, 2)
        guard case .dataStaged(_, let file) = outcome else {
            return XCTFail("Expected the bytes staged: \(outcome)")
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        coordinator.inbox.yield(.command(machine.id, .cancel, sender: handle))
        await harness.quiesce()
        withExtendedLifetime(handle) {}
    }

    /// A staged file that comes back to a transfer that has ended, as when a cancel lands during the write's last
    /// step, is deleted, since nothing takes it.
    ///
    /// - Given: a transfer that was cancelled before its bytes were staged, and a file of 10 bytes in its data file's
    ///   place
    /// - When:
    ///    - the staging's result comes back with that file
    /// - Then:
    ///    - once the blocking-I/O queue has run, the file is gone and the staging directory is empty
    ///
    func testAStagedFileThatComesBackToAnEndedTransferIsDeleted() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let coordinator = harness.coordinator
        let machine = StagingMachine(id: .new(), wanted: 0) { _ in }
        let handle = await submit(machine, to: harness)
        coordinator.inbox.yield(.command(machine.id, .cancel, sender: handle))
        await harness.quiesce()
        let file = harness.staging.dataFile(for: machine.id)
        try FileManager.default.createDirectory(at: harness.staging.url, withIntermediateDirectories: true)
        try objectBytes(10).write(to: file)

        coordinator.inbox.yield(.effect(EffectResult(id: EffectID(rawValue: .max), outcome: .dataStaged(machine.id, file))))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(harness.stagedFiles, [])
        withExtendedLifetime(handle) {}
    }

    /// A write that fails, here in a staging directory the app can't write in, fails the upload with `.localFile`,
    /// whose texts name no path, with the file system's error underneath. Nothing is saved or sent; the key resolved
    /// before the write.
    ///
    /// - Given: a client whose store records its writes and whose identity ID provider counts its calls, and a staging
    ///   directory with mode `0500`
    /// - When:
    ///    - it uploads 10 bytes to an identity path
    /// - Then:
    ///    - the value throws `.localFile`, saying the data could not be written to the staging directory, suggesting
    ///      to start again, with POSIX's `EACCES` underneath; neither text holds the base directory's path; the final
    ///      snapshot is 0 of 10 bytes, failed; the provider was called once, before the write; no task was made, the
    ///      store was never written, and the directory holds nothing
    ///
    func testAWriteThatFailsFailsWithLocalFile() async throws {
        let store = RecordingTransferStore()
        let calls = Locked(0)
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(
                identityIDProvider: {
                    calls.update { $0 += 1 }
                    return "identity-1"
                },
                multipartUploadThreshold: 100
            ),
            store: store
        )
        let staging = harness.staging.url
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: staging.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
        }

        let operation = harness.client.uploadData(path: .fromIdentityID { "private/\($0)/notes.txt" }, data: objectBytes(10))
        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()

        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "The data to upload could not be written to the transfer's staging directory.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual((error.underlyingError as? POSIXError)?.code, .EACCES, "\(error)")
        XCTAssertFalse(error.errorDescription.contains(harness.baseDirectory.path))
        XCTAssertFalse(error.recoverySuggestion.contains(harness.baseDirectory.path))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 10, state: .failed))
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    // MARK: - The record and progress

    /// A paused upload keeps its staged file, which its records name: `uploadData` records of the key, with the staged
    /// file's size and modification date. Its resume sends the staged file again, and once it completes, the file and
    /// the record go.
    ///
    /// - Given: a store that records its writes, and 100 bytes of data
    /// - When:
    ///    - the bytes are uploaded to `public/notes.txt` as `text/plain` with the metadata `camera: X100`, the upload is
    ///      paused and resumed, and its second task completes
    /// - Then:
    ///    - while paused, the staged file still holds the bytes; the second task sends it too; the store was written,
    ///      in order: waiting, paused, waiting and completed, at revisions 1 to 4, then the delete; every record is an
    ///      `uploadData` one of the key whose source is the staged file, with its size and modification date, the
    ///      content type and the metadata, and no part size; the store and the staging directory then hold nothing
    ///
    func testAPausedUploadKeepsItsStagedFileWhichItsRecordsName() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        let bytes = objectBytes(100)
        let operation = harness.client.uploadData(
            path: .fromString("public/notes.txt"),
            data: bytes,
            options: S3UploadDataOptions(metadata: ["camera": "X100"], contentType: "text/plain")
        )
        await harness.coordinator.quiesce()
        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        let attributes = try UploadSource.inspect(staged)

        operation.pause()
        await harness.quiesce()
        // So a removal the pause queued would have run.
        await harness.coordinator.blockingIO.flush()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        operation.resume()
        await harness.quiesce()
        XCTAssertEqual(harness.requests[operation.tag(2)]?.upload?.file, staged)
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\""])))
        _ = try await boundedValue(of: operation)
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 waiting", "upsert 4 completed", "delete"])
        let records = await store.upserts
        for record in records {
            XCTAssertEqual(record.kind, .uploadData)
            XCTAssertEqual(record.key, "public/notes.txt")
            XCTAssertEqual(record.source, staged)
            XCTAssertEqual(record.size, 100)
            XCTAssertEqual(record.sourceModificationDate, attributes.modificationDate)
            XCTAssertEqual(record.contentType, "text/plain")
            XCTAssertEqual(record.metadata, ["camera": "X100"])
            XCTAssertNil(record.partSize)
        }
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// Progress counts out of the data's count from the first snapshot, before the bytes are written.
    ///
    /// - Given: a client with the default threshold, 1,000 bytes of data, and a test that holds the coordinator's
    ///   blocking-I/O queue
    /// - When:
    ///    - they are uploaded, the queue is let go, and the PUT's task reports 400 bytes, then completes
    /// - Then:
    ///    - the snapshots are 0 of 1,000, waiting, as `uploadData` returns; 0 of 1,000 in progress once the task runs;
    ///      400 of 1,000; and 1,000 of 1,000 completed
    ///
    func testProgressCountsOutOfTheDatasCountFromTheFirstSnapshot() async throws {
        let harness = try MultipartUploadHarness(for: self, options: .uploads())
        let held = DispatchSemaphore(value: 0)
        harness.coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }

        let operation = harness.client.uploadData(path: .fromString("public/video.mp4"), data: objectBytes(1_000))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 1_000, state: .waiting))
        held.signal()
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 1_000))
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 400, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag\""])))
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    // MARK: - The options

    /// The bucket and acceleration come from `uploadData`'s options, as `uploadFile`'s do: each upload is presigned for
    /// its bucket's host and runs on that bucket's coordinator. A `fromOutputs` name that `buckets` doesn't have fails
    /// the operation before it returns, out of the data's count.
    ///
    /// - Given: a client without acceleration whose `buckets` has "archive", `my-archive` in `ap-south-1`
    /// - When:
    ///    - it uploads 10 bytes to `fromBucketInfo` `my-other-bucket` in `us-west-2` with acceleration, to `fromOutputs`
    ///      "archive", and to `fromOutputs` "photos"
    /// - Then:
    ///    - the first two PUTs are for `my-other-bucket.s3-accelerate.amazonaws.com` and
    ///      `my-archive.s3.ap-south-1.amazonaws.com`, each of a file in its own bucket's staging directory, on its own
    ///      bucket's coordinator, of the two built; the third had already failed when it returned, with a snapshot of 0
    ///      of 10 bytes, failed, and `.validation` naming the missing bucket
    ///
    func testTheBucketAndAccelerationComeFromTheOptions() async throws {
        let harness = try MultipartUploadHarness(
            for: self,
            configuration: AmplifyS3ClientConfiguration(
                region: "us-east-1",
                bucket: "my-app-bucket",
                buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "ap-south-1")]
            )
        )
        let path = S3Path.fromString("public/notes.txt")
        let other = S3BucketInfo(bucketName: "my-other-bucket", region: "us-west-2")
        let fromInfo = harness.client.uploadData(
            path: path,
            data: objectBytes(10),
            options: S3UploadDataOptions(bucket: .fromBucketInfo(other), useAccelerateEndpoint: true)
        )
        let fromOutputs = harness.client.uploadData(path: path, data: objectBytes(10), options: S3UploadDataOptions(bucket: .fromOutputs(name: "archive")))
        let unknown = harness.client.uploadData(path: path, data: objectBytes(10), options: S3UploadDataOptions(bucket: .fromOutputs(name: "photos")))
        XCTAssertEqual(unknown.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 10, state: .failed))
        let scopes = [TransferScope(bucket: "my-other-bucket", region: "us-west-2"), TransferScope(bucket: "my-archive", region: "ap-south-1")]
        XCTAssertEqual(harness.coordinators.registry.coordinatorCount, 2)
        for scope in scopes {
            await harness.client.coordinator(for: scope).quiesce()
        }

        let uploads = [(fromInfo, "my-other-bucket.s3-accelerate.amazonaws.com"), (fromOutputs, "my-archive.s3.ap-south-1.amazonaws.com")]
        for ((operation, host), scope) in zip(uploads, scopes) {
            let (request, file) = try XCTUnwrap(harness.requests[operation.tag()]?.upload, host)
            XCTAssertEqual(request.url?.host, host)
            let staging = StagingDirectory(scope: scope, baseDirectory: harness.baseDirectory)
            XCTAssertEqual(file, staging.dataFile(for: TransferID(operation.transferID)), host)
            let count = await harness.client.coordinator(for: scope).transferCount
            XCTAssertEqual(count, 1, host)
        }
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        unknown.cancel()
        assertValidation(
            try await uploadFailure(of: unknown),
            "No bucket named \"photos\" is in AmplifyS3ClientConfiguration.buckets.",
            suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
        )
    }

    /// `uploadData`'s own stall timeout wins over the client's, as `uploadFile`'s does: a PUT of its staged file that
    /// has sent bytes, then nothing for that long, fails with `.transfer`, reason `.stall`, and the staged file goes.
    ///
    /// - Given: a client with a 60 s stall timeout, and an upload of 10 bytes with a stall timeout of 20 s, whose PUT
    ///   runs from 0 s and reports its first 4 bytes sent then
    /// - When:
    ///    - the clock reaches 10 s, where the watchdog's window opens, then 20 s
    /// - Then:
    ///    - the wake sleeps until 10 s, then 20 s; the value throws `.transfer` naming 20 seconds, with reason
    ///      `.stall`; the task was cancelled, and the staging directory is then empty
    ///
    func testTheUploadsStallTimeoutWinsOverTheClients() async throws {
        let harness = try MultipartUploadHarness(for: self, options: .uploads(threshold: 100, stallTimeout: 60))
        let coordinator = harness.coordinator
        let operation = harness.client.uploadData(
            path: .fromString("public/notes.txt"),
            data: objectBytes(10),
            options: S3UploadDataOptions(progressStallTimeout: .seconds(20))
        )
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 4, total: 10))
        await coordinator.quiesce()
        let wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(10))

        harness.clock.advance(to: seconds(10))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(20) }
        XCTAssertTrue(windowOpened)
        harness.clock.advance(to: seconds(20))
        let error = try await uploadFailure(of: operation)
        await harness.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual(error.errorDescription, "The upload made no progress for 20 seconds, so it was stopped.")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// A presign whose credentials provider fails for a reason that may pass is retried after a backoff, as
    /// `uploadFile`'s is, and the staged bytes stay for the next attempt.
    ///
    /// - Given: a client whose credentials provider throws `CredentialsError.unknown` once, then succeeds, on a manual
    ///   clock with a jitter of one half
    /// - When:
    ///    - it uploads 10 bytes
    /// - Then:
    ///    - no task is made and the upload waits until 0.25 s, the first backoff, with its staged file holding the
    ///      bytes; then it presigns again and its task, a PUT of the staged file, completes with 200; the provider was
    ///      asked twice, and the staged file is gone once the result is delivered
    ///
    func testAPresignWhoseCredentialsFailForAPassingReasonKeepsTheStagedBytes() async throws {
        let credentials = ScriptedCredentialsProvider([CredentialsError.unknown("The refresh failed.", "Retry later.")])
        let harness = try MultipartUploadHarness(for: self, credentialsProvider: credentials)
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        guard armed else {
            operation.cancel()
            return XCTFail("The retry should wait until 0.25 s: \(harness.clock.deadlines), \(operation.state)")
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.state, .waiting)
        await harness.coordinator.blockingIO.flush()
        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        XCTAssertEqual(try Data(contentsOf: staged), objectBytes(10))

        harness.clock.advance(to: seconds(0.25))
        let resumed = await waitUntil { harness.transport.resumedTags == [operation.tag(2)] }
        XCTAssertTrue(resumed, "\(harness.transport.resumedTags)")
        XCTAssertEqual(harness.requests[operation.tag(2)]?.upload?.file, staged)
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: operation)
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(credentials.calls, 2)
        XCTAssertEqual(harness.stagedFiles, [])
    }

    // MARK: - Checks before anything is written

    /// A stall timeout that isn't valid fails `uploadData` before it returns, as it fails `uploadFile`, at 0 of the
    /// data's count, and nothing is written.
    ///
    /// - Given: a client, and a store that records its writes
    /// - When:
    ///    - it uploads 10 bytes with a stall timeout of `.seconds(0)`, and 10 with `.seconds(.nan)`, and cancels each
    /// - Then:
    ///    - each had failed when it returned, at 0 of 10 bytes, and no coordinator was built; the values throw
    ///      `.validation` naming the timeout, with the upload's suggestion; no task was made, the store was never
    ///      written, and the staging directory doesn't exist
    ///
    func testAStallTimeoutThatIsNotValidFailsBeforeAnythingIsWritten() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        let suggestion = "Pass .seconds(_:) with a positive number of seconds, .disabled to turn the stall timeout off "
            + "for this upload, or nil to use the client's."
        let timeouts: [(S3StallTimeout, String)] = [(.seconds(0), "0.0"), (.seconds(.nan), "nan")]

        let operations = timeouts.map { timeout, _ in
            harness.client.uploadData(
                path: .fromString("public/notes.txt"),
                data: objectBytes(10),
                options: S3UploadDataOptions(progressStallTimeout: timeout)
            )
        }
        operations.forEach { $0.cancel() }

        assertFailedWhenTheyReturned(operations, of: 10, in: harness)
        for (operation, (_, text)) in zip(operations, timeouts) {
            assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
                caseName: "validation",
                description: "progressStallTimeout is \(text) seconds; it must be finite and greater than 0.",
                suggestion: suggestion
            ))
        }
        await assertNothingWritten(in: harness, store: store)
    }

    /// A key that is not valid, and needs no identity ID to tell, fails `uploadData` before it returns, with the error
    /// `key(for:)` throws for it, and nothing is written: no coordinator is built, and no file is staged.
    ///
    /// - Given: a client without an identity ID provider, and a store that records its writes
    /// - When:
    ///    - it uploads 10 bytes each to an empty path, to "/notes.txt", to a path of 1,025 bytes and to an identity
    ///      path, and cancels each
    /// - Then:
    ///    - each had failed when it returned, at 0 of 10 bytes, and stays so; no coordinator was built; the values
    ///      throw `.validation` "The path is empty.", `.validation` "The path starts with \"/\".", `.validation` for
    ///      the length and `.configuration` for the missing provider, each with the texts `key(for:)` throws; no task
    ///      was made, the store was never written, and the staging directory doesn't exist
    ///
    func testAKeyThatIsInvalidWithoutResolvingFailsBeforeAnythingIsWritten() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        let paths: [S3Path] = [
            .fromString(""),
            .fromString("/notes.txt"),
            .fromString(String(repeating: "a", count: 1_025)),
            .fromIdentityID { "private/\($0)/notes.txt" }
        ]

        let operations = paths.map { harness.client.uploadData(path: $0, data: objectBytes(10)) }
        operations.forEach { $0.cancel() }

        assertFailedWhenTheyReturned(operations, of: 10, in: harness)
        let expected = [
            ("validation", "The path is empty."),
            ("validation", "The path starts with \"/\"."),
            ("validation", "The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes."),
            ("configuration", "S3Path.fromIdentityID needs an identity ID provider, and this client has none.")
        ]
        for ((operation, path), (caseName, description)) in zip(zip(operations, paths), expected) {
            let error = try await uploadFailure(of: operation)
            let thrown = try await keyError(of: path, in: harness)
            assertS3Error(error, ExpectedS3Error(caseName: caseName, description: description, suggestion: thrown.recoverySuggestion))
            XCTAssertEqual(thrown.errorDescription, description)
        }
        let empty = try await uploadFailure(of: operations[0])
        XCTAssertEqual(empty.recoverySuggestion, "Pass the object's key, such as \"public/photo.jpg\".")
        await assertNothingWritten(in: harness, store: store)
    }

    /// The key check before anything is written is `uploadData`'s alone: `uploadFile`, which writes nothing before its
    /// key is resolved, checks its file first, as before.
    ///
    /// - Given: a client without an identity ID provider
    /// - When:
    ///    - it uploads a file that doesn't exist to an empty path
    /// - Then:
    ///    - the operation is still waiting when it returns, and a coordinator was built for it; the value throws the
    ///      missing file's `.localFile`
    ///
    func testUploadFileStillChecksItsFileBeforeItsKey() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let missing = harness.baseDirectory.appendingPathComponent("missing.txt", isDirectory: false)

        let operation = harness.client.uploadFile(path: .fromString(""), local: missing)

        XCTAssertEqual(operation.handle.snapshot.state, .waiting)
        XCTAssertEqual(harness.coordinators.registry.coordinatorCount, 1)
        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload is missing.",
            suggestion: "Check that the file exists, then start the upload again."
        ))
    }

    /// An identity path whose key is not valid fails before anything is written: the key is resolved, and checked,
    /// before the bytes are written, so nothing is staged or saved.
    ///
    /// - Given: a client whose identity ID provider answers "identity-1" and counts its calls, and a store that records
    ///   its writes
    /// - When:
    ///    - it uploads 10 bytes to an identity path that resolves to an empty key, and 10 to one that resolves to
    ///      "/identity-1/notes.txt"
    /// - Then:
    ///    - the values throw `.validation`, "The path is empty." and "The path starts with \"/\"."; the provider was
    ///      called twice; no task was made, the store was never written, and the staging directory doesn't exist
    ///
    func testAnIdentityPathsKeyThatIsNotValidFailsBeforeAnythingIsWritten() async throws {
        let store = RecordingTransferStore()
        let calls = Locked(0)
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(
                identityIDProvider: {
                    calls.update { $0 += 1 }
                    return "identity-1"
                },
                multipartUploadThreshold: 100
            ),
            store: store
        )
        let empty = harness.client.uploadData(path: .fromIdentityID { _ in "" }, data: objectBytes(10))
        let leading = harness.client.uploadData(path: .fromIdentityID { "/\($0)/notes.txt" }, data: objectBytes(10))

        let errors = try await [uploadFailure(of: empty), uploadFailure(of: leading)]
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(errors.map(\.caseName), ["validation", "validation"])
        XCTAssertEqual(errors.map(\.errorDescription), ["The path is empty.", "The path starts with \"/\"."])
        XCTAssertEqual(calls.value, 2)
        await assertNothingWritten(in: harness, store: store)
    }

    /// An identity path's key resolves before any byte is written, as V2 resolves it, and once: the upload of the
    /// staged file sends to that key, and saves it, whatever the identity ID provider answers afterwards.
    ///
    /// - Given: a client whose threshold is 100 bytes, an identity ID provider that answers "identity-a" and counts its
    ///   calls, a store that records its writes, and a test that holds the coordinator's blocking-I/O queue
    /// - When:
    ///    - 10 bytes are uploaded to `private/<identity ID>/notes.txt`; once the provider has been asked, it answers
    ///      "identity-b" from then on; the queue is let go and the PUT completes; then the same, from "identity-a",
    ///      with 150 bytes, whose one part completes
    /// - Then:
    ///    - while the queue is held, the provider has been asked once and nothing is staged; the PUT is presigned for
    ///      `private/identity-a/notes.txt`, and every record and the item have that key; the multipart upload's Create,
    ///      its records and its item have it too; the provider was asked once for each upload
    ///
    func testAnIdentityPathsKeyResolvesBeforeTheBytesAreWritten() async throws {
        let store = RecordingTransferStore()
        let identity = Locked("identity-a")
        let calls = Locked(0)
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(
                identityIDProvider: {
                    calls.update { $0 += 1 }
                    return identity.value
                },
                multipartUploadThreshold: 100
            ),
            store: store
        )
        harness.scriptCreate()
        harness.scriptComplete()
        let path = S3Path.fromIdentityID { "private/\($0)/notes.txt" }
        let key = "private/identity-a/notes.txt"

        let single = try await uploadWhileTheQueueIsHeld(10, to: path, in: harness, asking: identity, calls: calls, upTo: 1)
        let request = try XCTUnwrap(harness.requests[single.tag()]?.upload?.request)
        XCTAssertEqual(request.url?.path, "/" + key)
        harness.transport.emit(.completed(single.tag(), uploaded(headers: ["ETag": "\"etag-1\""])))
        let singleResult = try await boundedValue(of: single)
        let multipart = try await uploadWhileTheQueueIsHeld(150, to: path, in: harness, asking: identity, calls: calls, upTo: 2)
        let create = try XCTUnwrap(harness.s3.inputs("CreateMultipartUpload", as: CreateMultipartUploadInput.self).first)
        XCTAssertEqual(create.key, key)
        harness.upload(1, of: multipart)
        let multipartResult = try await boundedValue(of: multipart)
        await harness.quiesce()

        XCTAssertEqual([singleResult.item.path, multipartResult.item.path], [key, key])
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(Set(records.map(\.key)), [key])
        XCTAssertEqual(calls.value, 2)
    }

    // MARK: - The staged file on every terminal path

    /// A failed upload deletes its staged file once its result is delivered.
    ///
    /// - Given: a running upload of 10 bytes, whose staged file is there
    /// - When:
    ///    - its task completes with 403 `AccessDenied`
    /// - Then:
    ///    - the value throws `.accessDenied`, and the staging directory is then empty
    ///
    func testAFailedUploadDeletesItsStagedFile() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let operation = harness.client.uploadData(path: .fromString("public/denied.txt"), data: objectBytes(10))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.stagedFiles, ["\(operation.transferID).data"])

        harness.transport.emit(.completed(operation.tag(), uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// An upload that fails once its bytes are written but before its first record, so with nothing saved, still
    /// deletes its staged file: a multipart upload's metadata names are checked once the staged file is inspected.
    ///
    /// - Given: a client whose threshold is 100 bytes, and a store that records its writes
    /// - When:
    ///    - it uploads 150 bytes with the metadata name "camera model", whose space an HTTP header's name can't hold
    /// - Then:
    ///    - the value throws the header check's `.validation`; no task was made, no S3 call was made and the store was
    ///      never written; the staging directory, which the write made, is then empty
    ///
    func testAnUploadThatFailsBeforeItsFirstRecordStillDeletesItsStagedFile() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        let operation = harness.client.uploadData(
            path: .fromString("public/notes.txt"),
            data: objectBytes(150),
            options: S3UploadDataOptions(metadata: ["camera model": "X100"])
        )

        let error = try await uploadFailure(of: operation)
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        assertS3Error(error, ExpectedS3Error(
            caseName: "validation",
            description: "A metadata name has the character U+0020, which an HTTP header's name can't hold, and a "
                + "multipart upload sends its metadata as headers.",
            suggestion: "Use metadata names of ASCII letters, digits and hyphens, such as \"camera-model\"."
        ))
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.staging.url.path))
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// The client's file has texts of its own: a paused upload whose staged file went, as when the app deletes its
    /// Application Support folder, fails on resume as missing, and only starting again can help.
    ///
    /// - Given: a paused upload of 10 bytes, whose PUT's task had run
    /// - When:
    ///    - its staged file is deleted, and it is resumed
    /// - Then:
    ///    - the check of the staged file before the resumed attempt finds it gone, so no new task is made, and the
    ///      value throws `.localFile`, "The client's copy of the data to upload is missing.", "Start the upload again."
    ///
    func testAPausedUploadWhoseStagedFileWentFailsOnResumeAsTheClientsCopy() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        await harness.coordinator.quiesce()
        operation.pause()
        await harness.quiesce()
        XCTAssertEqual(operation.state, .paused)

        try FileManager.default.removeItem(at: harness.staging.dataFile(for: TransferID(operation.transferID)))
        operation.resume()

        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "localFile",
            description: "The client's copy of the data to upload is missing.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
    }

    /// A cancelled upload deletes its staged file, whether it was one PUT or a multipart upload, whose parts' copies go
    /// too.
    ///
    /// - Given: a client whose threshold is 100 bytes, and two running uploads: one PUT of 10 bytes, and a multipart
    ///   upload of 101 bytes whose part 1 runs
    /// - When:
    ///    - each is cancelled
    /// - Then:
    ///    - each value throws `.cancelled`; the multipart upload was aborted; the staging directory is then empty
    ///
    func testACancelledUploadDeletesItsStagedFile() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let single = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let multipart = harness.client.uploadData(path: .fromString("public/video.mov"), data: objectBytes(101))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags.count, 2)
        XCTAssertEqual(harness.stagedFiles.count, 3)

        for operation in [single, multipart] {
            operation.cancel()
            let error = try await uploadFailure(of: operation)
            XCTAssertEqual(error.caseName, "cancelled")
        }
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// A paused multipart upload of the staged file waits for the end of each part task it stopped, as `uploadFile`'s
    /// does (T6), so that end reaches the upload, which can then send the part again.
    ///
    /// - Given: a multipart upload of 101 bytes, over the threshold of 100, whose part 1's task runs
    /// - When:
    ///    - it is paused, so the task is cancelled and reports its end; then it is resumed; then it is cancelled
    /// - Then:
    ///    - it shows paused; the resume makes part 1's second attempt's task at once, with no wait for the first's end;
    ///      the cancel aborts the upload
    ///
    func testAPausedMultipartUploadTakesTheEndOfItsStoppedPartTask() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let operation = harness.client.uploadData(path: .fromString("public/video.mov"), data: objectBytes(101))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.madeTags(of: operation), [operation.partTag(1)])

        operation.pause()
        await harness.quiesce()
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await harness.quiesce()

        XCTAssertEqual(harness.madeTags(of: operation), [operation.partTag(1), operation.partTag(1, 2)])
        operation.cancel()
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
    }

    /// A cancel while the bytes are written ends the upload at once; the write stops before its next step, and a file
    /// it made goes.
    ///
    /// - Given: an upload of 64 bytes whose write waits for the held blocking-I/O queue
    /// - When:
    ///    - it is cancelled, and then the queue is let go
    /// - Then:
    ///    - the value throws `.cancelled` before the write, with a final snapshot of 0 of 64 bytes, cancelled; once the
    ///      queue has run, no task was made and the staging directory is empty
    ///
    func testACancelWhileTheBytesAreWrittenStillDeletesTheirFile() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let coordinator = harness.coordinator
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(64))
        // Once the key has resolved and the write waits.
        let writing = await waitFor { await coordinator.wantsStaging(for: TransferID(operation.transferID)) }
        XCTAssertTrue(writing)

        operation.cancel()
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 64, state: .cancelled))
        XCTAssertEqual(harness.stagedFiles, [])
        held.signal()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// The staged file of an upload whose PUT's task is being made stays until the task is made, though the upload has
    /// ended: a background session raises for an upload of a missing file. Then the task is cancelled, and the file
    /// goes.
    ///
    /// - Given: an upload of 10 bytes whose task is held while it is made
    /// - When:
    ///    - it is cancelled, and then the task is let go
    /// - Then:
    ///    - the value throws `.cancelled` while the staged file is still there; once the task is made, it is cancelled,
    ///      the staged file is gone, and the coordinator holds no starting file and no removal
    ///
    func testAStagedFileStaysUntilTheTaskBeingMadeFromItIsMade() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(taskGate: gate))
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let held = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(held)
        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))

        operation.cancel()
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        await harness.coordinator.barrier()
        await harness.coordinator.blockingIO.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        await gate.open()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
        let starting = await harness.coordinator.startingUploadFiles
        XCTAssertEqual(starting, [:])
        let deferred = await harness.coordinator.deferredRemovals
        XCTAssertEqual(deferred, [])
    }

    /// A pause and a resume while the PUT's task is being made leave two tasks being made from the staged file, and the
    /// coordinator holds the file for each, so a cancel deletes it only once both are made.
    ///
    /// - Given: an upload of 10 bytes whose tasks are held while they are made
    /// - When:
    ///    - it is paused and resumed while its first task is being made, so a second one is made too; then it is
    ///      cancelled, and the tasks are let go
    /// - Then:
    ///    - two tasks wait, and the coordinator holds the staged file for both; after the cancel the file is still
    ///      there and its removal waits; once both are made, both are cancelled, the file is gone, and the coordinator
    ///      holds no starting file and no removal
    ///
    func testAStagedFileThatTwoTasksAreBeingMadeFromStaysUntilBothAreMade() async throws {
        let gate = Gate()
        let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(taskGate: gate))
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let first = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(first)
        operation.pause()
        await harness.coordinator.barrier()
        operation.resume()
        let second = await waitUntil { harness.transport.waitingTaskCount == 2 }
        XCTAssertTrue(second)
        let staged = harness.staging.dataFile(for: TransferID(operation.transferID))
        let starting = await harness.coordinator.startingUploadFiles
        XCTAssertEqual(starting, [operation.tag(1): staged, operation.tag(2): staged])

        operation.cancel()
        let error = try await uploadFailure(of: operation)
        // Not quiesce(): the two tasks' effects wait for the gate.
        await harness.coordinator.barrier()
        await harness.coordinator.blockingIO.flush()
        XCTAssertEqual(error.caseName, "cancelled")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        let waiting = await harness.coordinator.deferredRemovals
        XCTAssertEqual(waiting, [staged])
        await gate.open()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(Set(harness.transport.cancelledTags), [operation.tag(1), operation.tag(2)])
        let left = await harness.coordinator.startingUploadFiles
        XCTAssertEqual(left, [:])
        let deferred = await harness.coordinator.deferredRemovals
        XCTAssertEqual(deferred, [])
    }

    /// A staged file two tasks are being made from, as a pause and a resume can leave two attempts of one upload, is
    /// released only once the last of them is made or refused.
    ///
    /// - Given: a coordinator making two tasks from one staged file, whose removal was asked for meanwhile
    /// - When:
    ///    - the session refuses the first task, then the second
    /// - Then:
    ///    - the file is not released after the first, and is after the second; the coordinator then holds no starting
    ///      file and no removal
    ///
    func testAStagedFileTwoTasksAreMadeFromIsReleasedAfterTheLast() async {
        let coordinator = CoordinatorHarness().makeCoordinator()
        let file = URL(fileURLWithPath: "/tmp/staging/upload-1.data")
        let tags = [1, 2].map { TaskTag(transfer: TransferID("upload-1"), part: 0, attempt: $0) }
        await coordinator.startUploadTasks(tags, from: file)
        await coordinator.removeFile(file)

        let first = await coordinator.releaseStartingFile(of: .taskFailed(tags[0], FixtureError()))
        let second = await coordinator.releaseStartingFile(of: .taskFailed(tags[1], FixtureError()))

        XCTAssertNil(first)
        XCTAssertEqual(second, file)
        let starting = await coordinator.startingUploadFiles
        XCTAssertEqual(starting, [:])
        let deferred = await coordinator.deferredRemovals
        XCTAssertEqual(deferred, [])
    }

    /// A store that can't save the upload leaves it running in memory, and its staged file still goes once it ends.
    ///
    /// - Given: a store that fails every record write
    /// - When:
    ///    - 100 bytes are uploaded, and the PUT's task completes
    /// - Then:
    ///    - the value is the object; the store was given the first record, which failed, and the writer's delete, and
    ///      nothing after; it holds nothing, and the staging directory is empty
    ///
    func testAStoreFailureLeavesTheUploadInMemoryAndItsStagedFileStillGoes() async throws {
        let store = RecordingTransferStore(failing: { _ in true })
        let harness = try MultipartUploadHarness(for: self, store: store)
        let operation = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(100))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.stagedFiles, ["\(operation.transferID).data"])

        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: operation)
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "delete"])
        let left = try await store.load()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// An upload whose operation is gone runs on, since it is persisted; once it ends its staged file goes, and its
    /// terminal record stays, undelivered, for `listTransfers`.
    ///
    /// - Given: a running upload of 10 bytes whose operation is released, and a store that records its writes
    /// - When:
    ///    - its task completes with 200 and an `ETag`
    /// - Then:
    ///    - its task was not cancelled; the store keeps its completed record, undelivered, of the staged file; the
    ///      staging directory is empty, and the coordinator holds no transfer
    ///
    func testAnUploadWhoseOperationIsReleasedStillDeletesItsStagedFile() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        var operation: S3Operation<S3UploadResult>? = harness.client.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
        let id = try TransferID(XCTUnwrap(operation).transferID)
        let tag = try XCTUnwrap(operation).tag()
        await harness.coordinator.quiesce()

        operation = nil
        await harness.coordinator.quiesce()
        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.cancelledTags, [])
        let saved = try await store.load()
        XCTAssertEqual(saved.count, 1)
        let record = try XCTUnwrap(saved.first?.record)
        XCTAssertEqual(record.state, .completed)
        XCTAssertFalse(record.delivered)
        XCTAssertEqual(record.kind, .uploadData)
        XCTAssertEqual(record.source, harness.staging.dataFile(for: id))
        XCTAssertEqual(harness.stagedFiles, [])
        let count = await harness.coordinator.transferCount
        XCTAssertEqual(count, 0)
    }

    /// A paused upload that ends while its coordinator drains keeps its staged file: the drain drops the terminal
    /// record, so the store keeps the paused record that names the file, and the next client can resume the upload
    /// from it (T3). A paused upload the drain leaves as it is keeps its file too.
    ///
    /// - Given: a client the test releases, a store that records its writes, a session whose invalidation waits for the
    ///   test, and an upload of 10 bytes to `public/notes.txt` whose PUT ran and which was paused, its paused record
    ///   saved
    /// - When:
    ///    - its operation is released, then its client, so the coordinator drains; then the upload is resumed, or
    ///      cancelled, or neither; then the session's invalidation is let through
    /// - Then:
    ///    - after a resume or a cancel the coordinator holds no transfer; the coordinator drains and leaves the
    ///      registry; the staged file still holds the 10 bytes; the store was written only the waiting and paused
    ///      records, and holds the paused `uploadData` record, whose source is the staged file; only the first PUT's
    ///      task was made
    ///
    func testAPausedUploadEndedWhileItsCoordinatorDrainsKeepsItsStagedFile() async throws {
        for command: TransferCommand? in [.resume, .cancel, nil] {
            let name = command.map { "\($0)" } ?? "no command"
            let gate = Gate()
            let store = RecordingTransferStore()
            let harness = try MultipartUploadHarness(for: self, transport: FakeTransport(invalidationGate: gate), store: store)
            var client: AmplifyS3Client? = try harness.makeReleasableClient()
            var operation = client?.uploadData(path: .fromString("public/notes.txt"), data: objectBytes(10))
            // Only through this client, whose release then drains the coordinator.
            let coordinator = try XCTUnwrap(client).coordinator()
            let id = try TransferID(XCTUnwrap(operation).transferID)
            let tag = try XCTUnwrap(operation).tag()
            await coordinator.quiesce()
            operation?.pause()
            await coordinator.quiesce()
            await coordinator.quiesce()
            let paused = await store.log
            XCTAssertEqual(paused, ["upsert 1 waiting", "upsert 2 paused"], name)

            operation = nil
            client = nil
            if let command {
                coordinator.control.send(command, for: id, from: CommandSender())
                let ended = await waitFor { await coordinator.transferCount == 0 }
                XCTAssertTrue(ended, name)
            }
            await gate.open()
            let drained = await waitUntil { harness.coordinators.registry.coordinatorCount == 0 }
            XCTAssertTrue(drained, name)
            await coordinator.blockingIO.flush()

            let staged = harness.staging.dataFile(for: id)
            XCTAssertEqual(try? Data(contentsOf: staged), objectBytes(10), name)
            let log = await store.log
            XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused"], name)
            let left = try await store.load()
            XCTAssertEqual(left.count, 1, name)
            let record = try XCTUnwrap(left.first?.record, name)
            XCTAssertEqual(record.state, .paused, name)
            XCTAssertEqual(record.kind, .uploadData, name)
            XCTAssertEqual(record.source, staged, name)
            XCTAssertEqual(harness.transport.madeTags, [tag], name)
        }
    }
}

private extension UploadDataTests {
    /// Fails unless each of `operations` had failed by the time it returned, at 0 of `count` bytes, and no coordinator
    /// was built for them. Call it before anything reads `harness.coordinator`, which builds one.
    func assertFailedWhenTheyReturned(
        _ operations: [S3Operation<S3UploadResult>],
        of count: Int64,
        in harness: MultipartUploadHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for operation in operations {
            let failed = S3TransferProgress(transferredBytes: 0, totalBytes: count, state: .failed)
            XCTAssertEqual(operation.handle.snapshot, failed, file: file, line: line)
        }
        XCTAssertEqual(harness.coordinators.registry.coordinatorCount, 0, file: file, line: line)
    }

    /// Fails unless no task was made, `store` was never written, and the staging directory doesn't exist.
    func assertNothingWritten(
        in harness: MultipartUploadHarness,
        store: RecordingTransferStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertEqual(harness.transport.madeTags, [], file: file, line: line)
        let writes = await store.writes
        XCTAssertEqual(writes, [], file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.staging.url.path), file: file, line: line)
    }

    /// Uploads `count` bytes to `path` while the coordinator's blocking-I/O queue is held, with `identity` answering
    /// "identity-a"; fails unless the provider has been asked `asked` times in all meanwhile and nothing of the upload
    /// is staged. Then `identity` answers "identity-b", the queue goes, and the coordinator settles.
    func uploadWhileTheQueueIsHeld(
        _ count: Int,
        to path: S3Path,
        in harness: MultipartUploadHarness,
        asking identity: Locked<String>,
        calls: Locked<Int>,
        upTo asked: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> S3Operation<S3UploadResult> {
        identity.update { $0 = "identity-a" }
        let held = DispatchSemaphore(value: 0)
        harness.coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        let operation = harness.client.uploadData(path: path, data: objectBytes(count))
        let resolved = await waitUntil(timeout: 5) { calls.value == asked }
        XCTAssertTrue(resolved, "The provider wasn't asked while the write waited", file: file, line: line)
        XCTAssertEqual(harness.stagedFiles.filter { $0.hasPrefix(operation.transferID) }, [], file: file, line: line)
        identity.update { $0 = "identity-b" }
        held.signal()
        await harness.coordinator.quiesce()
        return operation
    }

    /// Submits the transfer `machine` drives, not persisted, to `harness.coordinator`, and returns its handle once the
    /// coordinator has it, for the test to keep.
    func submit(_ machine: StagingMachine, to harness: MultipartUploadHarness) async -> TransferHandle<S3UploadResult> {
        let coordinator = harness.coordinator
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.inbox.yield(.submit(TransferRequest(
            id: machine.id,
            machine: machine,
            handle: handle,
            operation: nil,
            context: harness.client.core.context,
            isPersisted: false
        )))
        await coordinator.barrier()
        return handle
    }

    /// What `key(for:)` throws for `path` on a resolver of `harness.client`'s; fails the test if it returns a key.
    func keyError(of path: S3Path, in harness: MultipartUploadHarness) async throws -> S3Error {
        var resolver = harness.client.core.context.pathResolver()
        do {
            let key = try await resolver.key(for: path)
            XCTFail("Expected key(for:) to throw, not to return \(key)")
            throw FixtureError()
        } catch let error as S3Error {
            return error
        }
    }
}

private extension MultipartUploadHarness {
    /// A client on the harness's registry, transport, clock, store, base directory and scripted S3, built as `client`
    /// is, which the test can release. A test that uses it leaves `coordinator` and `quiesce()` alone: they lease a
    /// coordinator for `client`, which would then never drain.
    func makeReleasableClient(options: AmplifyS3ClientOptions = .uploads(threshold: 100)) throws -> AmplifyS3Client {
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = baseDirectory
        let s3 = s3
        dependencies.serviceClientOverride = { _ in s3 }
        return try AmplifyS3Client.test(options: options, dependencies: dependencies)
    }
}

/// A sender for a command the test sends as the app's handle would.
private final class CommandSender: Sendable {}

private extension TransferCoordinator {
    /// Notes tasks being made from `file`, as `.startTask` does for each upload task.
    func startUploadTasks(_ tags: [TaskTag], from file: URL) {
        for tag in tags {
            startingUploadFiles[tag] = file
        }
    }
}

/// A transfer whose staging is wanted for its first `wanted` asks, which it counts, and which `onAsk` sees by number,
/// from 1; it finishes cancelled when cancelled.
private struct StagingMachine: TransferMachine {
    let id: TransferID
    let wanted: Int
    let onAsk: @Sendable (Int) -> Void
    let asks = Locked(0)
    var finished = false

    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: finished ? .cancelled : .waiting)
    }

    var deadline: UInt64? {
        nil
    }

    var wantsStaging: Bool {
        var ask = 0
        asks.update {
            $0 += 1
            ask = $0
        }
        onAsk(ask)
        return ask <= wanted
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        guard case .command(.cancel) = event, !finished else {
            return []
        }
        finished = true
        return [.finish(.failure(UploadMachine.cancelled))]
    }
}
