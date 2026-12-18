//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// What a multipart upload saves in its bucket's transfer store (D15): the upload ID and each part's ETag as they
/// arrive, and a failed or cancelled upload's record, upload ID and all, until its abort clears (T4).
final class MultipartUploadPersistenceTests: XCTestCase {

    private let mebibyte: Int64 = 1_024 * 1_024

    private let cancelled = ExpectedS3Error(
        caseName: "cancelled",
        description: "The upload was cancelled.",
        suggestion: "Start the upload again."
    )

    /// The record is written once the key is known, again with the upload ID once S3 creates the upload, and each
    /// part's ETag as S3 takes the part, each at the next revision; once the handle has the object, the record goes.
    ///
    /// - Given: a store that records its writes, and a local file of 5 MiB and 1 byte
    /// - When:
    ///    - it is uploaded as `video/quicktime` with the metadata `camera: X100`, its part 2 completes, then part 1, and
    ///      the Complete returns an ETag and a version ID
    /// - Then:
    ///    - the store was written, in order: the record waiting at revision 1, without an upload ID; again at 2, with
    ///      `mpu-1`; part 2 at 3 and part 1 at 4, each with its size and ETag; the completed record at 5, with the
    ///      object's ETag and version ID; then the delete. Every record is an `uploadFile` of the key and the local
    ///      file, with its size and modification date, the content type, the metadata and the part size, 5 MiB
    ///
    func testTheUploadIdAndEachPartsETagAreSavedAsTheyArrive() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.scriptComplete(eTag: "\"etag-mpu\"", versionID: "version-1")
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: local.path)

        let operation = harness.client.uploadFile(
            path: .fromString("public/video.mov"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100"], contentType: "video/quicktime")
        )
        await harness.coordinator.quiesce()
        harness.upload(2, of: operation)
        await harness.coordinator.quiesce()
        harness.upload(1, of: operation)
        _ = try await boundedValue(of: operation)
        await harness.coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 waiting", "part 2 3", "part 1 4", "upsert 5 completed", "delete"])
        let records = await store.upserts
        for record in records {
            XCTAssertEqual(record.id.stringValue, operation.transferID)
            XCTAssertEqual(record.kind, .uploadFile)
            XCTAssertEqual(record.key, "public/video.mov")
            XCTAssertEqual(record.source, local)
            XCTAssertEqual(record.size, 5 * mebibyte + 1)
            XCTAssertEqual(record.sourceModificationDate, modified)
            XCTAssertEqual(record.contentType, "video/quicktime")
            XCTAssertEqual(record.metadata, ["camera": "X100"])
            XCTAssertEqual(record.partSize, 5 * mebibyte)
            XCTAssertFalse(record.delivered)
            XCTAssertNil(record.lastError)
        }
        XCTAssertEqual(records.map(\.uploadId), [nil, "mpu-1", "mpu-1"])
        XCTAssertEqual(records.map(\.eTag), [nil, nil, "\"etag-mpu\""])
        XCTAssertEqual(records.map(\.versionID), [nil, nil, "version-1"])
        let parts = await store.writes.compactMap { write -> PartRecord? in
            guard case .part(let part, _) = write else {
                return nil
            }
            return part
        }
        XCTAssertEqual(parts, [
            PartRecord(transferID: TransferID(operation.transferID), number: 2, size: 1, eTag: "\"etag-2\""),
            PartRecord(transferID: TransferID(operation.transferID), number: 1, size: 5 * mebibyte, eTag: "\"etag-1\"")
        ])
        harness.s3.assertConsumed()
    }

    /// A cancelled upload's record is kept, with its upload ID and marked delivered once the handle has the result,
    /// until its abort clears, and is deleted then.
    ///
    /// - Given: a store that records its writes, and an upload of two parts whose tasks run, whose
    ///   AbortMultipartUpload is held
    /// - When:
    ///    - its operation is cancelled, and later the abort returns
    /// - Then:
    ///    - the value throws `.cancelled`; before the abort returns, the store saved the cancel at revision 3, the
    ///      terminal record at 4, and at 5 the same record marked delivered, each with `mpu-1`, and deleted nothing; once
    ///      it returns, the record is deleted, and the store holds nothing
    ///
    func testACancelledUploadsRecordIsKeptUntilItsAbortClears() async throws {
        let gate = Gate()
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.scriptAbort(after: gate)
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        let marked = await waitFor { await store.log.count == 5 }
        XCTAssertTrue(marked)
        let aborting = await waitUntil { harness.calls("AbortMultipartUpload") == 1 }
        XCTAssertTrue(aborting)
        await harness.coordinator.barrier()

        let kept = await store.log
        XCTAssertEqual(kept, ["upsert 1 waiting", "upsert 2 waiting", "upsert 3 cancelled", "upsert 4 cancelled", "upsert 5 cancelled"])
        let records = await store.upserts
        XCTAssertEqual(records.map(\.uploadId), [nil, "mpu-1", "mpu-1", "mpu-1", "mpu-1"])
        XCTAssertEqual(records.map(\.delivered), [false, false, false, false, true])
        XCTAssertEqual(records.last?.lastError?.caseName, "cancelled")
        await gate.open()
        await harness.coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log.last, "delete")
        let left = try await store.load()
        XCTAssertEqual(left, [])
        harness.s3.assertConsumed()
    }

    /// A record whose abort fails keeps its upload ID, marked delivered, for a later launch's cleanup to abort it, and
    /// the coordinator lets the transfer go.
    ///
    /// - Given: a store that records its writes, and an upload of two parts whose tasks run, whose AbortMultipartUpload
    ///   throws S3's 503 `SlowDown`, which a later try may get past
    /// - When:
    ///    - its operation is cancelled
    /// - Then:
    ///    - the value throws `.cancelled`; the store's last write is the cancelled record marked delivered, with
    ///      `mpu-1`, which a load returns as still to be aborted; nothing was deleted, and the coordinator holds no
    ///      transfer
    ///
    func testARecordWhoseAbortFailsKeepsItsUploadId() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        }
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 waiting", "upsert 3 cancelled", "upsert 4 cancelled", "upsert 5 cancelled"])
        let left = try await store.load()
        XCTAssertEqual(left.count, 1)
        let record = try XCTUnwrap(left.first?.record)
        XCTAssertEqual(record.state, .cancelled)
        XCTAssertEqual(record.uploadId, "mpu-1")
        XCTAssertTrue(record.delivered)
        XCTAssertTrue(record.hasPendingAbort)
        let count = await harness.coordinator.transferCount
        XCTAssertEqual(count, 0)
        harness.s3.assertConsumed()
    }

    /// An abort S3 refuses with 403 `AccessDenied`, as without `s3:AbortMultipartUpload`, would be refused again, so
    /// the record lets go of the upload as after a cleared abort: the delivered record goes, and no later launch's
    /// cleanup sends the abort again.
    ///
    /// - Given: a store that records its writes, and an upload of two parts whose tasks run, whose AbortMultipartUpload
    ///   throws S3's 403 `AccessDenied`
    /// - When:
    ///    - its operation is cancelled
    /// - Then:
    ///    - the value throws `.cancelled`; S3 got one abort; the store's last write is a delete, and it holds nothing
    ///
    func testARecordWhoseAbortS3RefusesGoes() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        await harness.coordinator.quiesce()

        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        let log = await store.log
        XCTAssertEqual(log.last, "delete")
        let left = try await store.load()
        XCTAssertEqual(left, [])
        harness.s3.assertConsumed()
    }

    /// An abort S3 answers with 404 `NoSuchUpload`, as when an earlier try of it, or the bucket's lifecycle rule, already
    /// aborted the upload, clears the abort: the delivered record is deleted, as after an abort S3 makes.
    ///
    /// - Given: a store that records its writes, and an upload of two parts whose tasks run, whose AbortMultipartUpload
    ///   is held and then throws S3's 404 `NoSuchUpload`
    /// - When:
    ///    - its operation is cancelled, and the abort is let go
    /// - Then:
    ///    - the value throws `.cancelled`; the cancelled record is saved marked delivered, with `mpu-1`, then deleted,
    ///      and the store holds nothing
    ///
    func testAnAbortThatFindsNoUploadClearsIt() async throws {
        let gate = Gate()
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            await gate.wait()
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        operation.cancel()
        assertS3Error(try await uploadFailure(of: operation), cancelled)
        let marked = await waitFor { await store.log.count == 5 }
        XCTAssertTrue(marked)
        let records = await store.upserts
        XCTAssertEqual(records.last?.uploadId, "mpu-1")
        XCTAssertEqual(records.last?.delivered, true)
        await gate.open()
        await harness.coordinator.quiesce()

        let log = await store.log
        XCTAssertEqual(log.last, "delete")
        let left = try await store.load()
        XCTAssertEqual(left, [])
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// An upload no handle got the result of keeps its terminal record for `listTransfers`; once its abort clears, the
    /// record loses the upload's ID, so a later launch doesn't abort it again.
    ///
    /// - Given: a store that records its writes, and an upload of two parts whose tasks run, whose operation is released
    /// - When:
    ///    - part 1's task gets S3's 403 `AccessDenied`, and the abort returns
    /// - Then:
    ///    - the store saved the failure at revisions 3 and 4 with `mpu-1`, then at 5 without an upload ID; it holds that
    ///      record, failed, undelivered, with `.accessDenied` and S3's status and code
    ///
    func testAnUndeliveredRecordLosesItsUploadIdOnceTheAbortClears() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store)
        harness.scriptCreate()
        harness.scriptAbort()
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 1)
        let id = TransferID(harness.client.uploadFile(path: .fromString("public/video.mov"), local: local).transferID)
        await harness.coordinator.quiesce()

        let denied = uploadFailed(403, code: "AccessDenied", message: "Access Denied")
        harness.transport.emit(.completed(TaskTag(transfer: id, part: 1, attempt: 1), denied))
        await harness.quiesce()

        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 waiting", "upsert 3 failed", "upsert 4 failed", "upsert 5 failed"])
        let records = await store.upserts
        XCTAssertEqual(records.map(\.uploadId), [nil, "mpu-1", "mpu-1", "mpu-1", nil])
        let left = try await store.load()
        let record = try XCTUnwrap(left.first?.record)
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(record.state, .failed)
        XCTAssertFalse(record.delivered)
        XCTAssertNil(record.uploadId)
        XCTAssertEqual(record.lastError?.caseName, "accessDenied")
        XCTAssertEqual(record.lastError?.statusCode, 403)
        XCTAssertEqual(record.lastError?.s3ErrorCode, "AccessDenied")
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }
}
