//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// Startup cleanup (§5.9) of the unfinished transfers a store holds, on a fake transport and a manual clock, with S3's
/// calls scripted: a transfer that had not run for 7 days fails instead of starting over, and an upload whose file is
/// missing or changed fails, paused ones included, while a transfer that can go on is never failed or aborted. The
/// earlier launch is a seeded store and the first session's tasks; the clock's time is the reference date.
final class StartupCleanupTransferTests: XCTestCase {

    private let partSize = MultipartFixture.partSize
    private let eightDays: TimeInterval = 8 * 86_400

    // MARK: - Transfers that had not run for 7 days

    /// A single-part upload that had not run for more than 7 days, with no task left, fails as it is linked, instead of
    /// starting over: it never gets to check its file.
    ///
    /// - Given: an upload saved in progress 7 days and a millisecond ago, with no task left, whose file is gone since
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it is listed, and fails with `.transfer`, saying it had not run for 7 days, with nothing underneath, not with
    ///      `.localFile`; no task was made and S3 got no call; its record is saved failed, then deleted by the list
    ///
    func testAStaleUploadFailsInsteadOfStartingOver() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload("upload-1", of: local).written(ago: sevenDays + 0.001)])
        try FileManager.default.removeItem(at: local)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        assertS3Error(error, ExpectedS3Error(
            caseName: "transfer",
            description: "The upload had not run for more than 7 days, so it was stopped.",
            suggestion: "Start the upload again."
        ))
        XCTAssertNil(error.underlyingError)
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, [])
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 failed", "delete"])
    }

    /// A multipart upload with an upload ID is never failed for its age: however long ago it was saved, it is checked
    /// against S3's parts, as after any relaunch, and goes on with the part S3 lacks.
    ///
    /// - Given: a multipart upload of three parts saved in progress 8 days ago with its upload ID `mpu-1` and parts 1
    ///   and 2 stored, its file unchanged, with no task left, whose S3 lists parts 1 and 2 and confirms the Complete
    /// - When:
    ///    - the transfers are listed, and then part 3's task completes
    /// - Then:
    ///    - it is listed in progress, having made part 3's task alone; it completes with the Complete's ETag; S3 got
    ///      ListParts and CompleteMultipartUpload, and no abort
    ///
    func testAStaleMultipartUploadWithAnUploadIDGoesOnAfterListParts() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1").written(ago: eightDays)],
            parts: [part(id, 1), part(id, 2)]
        )
        let parts = s3Parts([1, 2])
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: parts) }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, part: 3)])
        harness.transport.emit(.completed(earlierTag(id, part: 3), uploaded(headers: ["ETag": "\"etag-3\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(harness.s3.operations, ["ListParts", "CompleteMultipartUpload"])
        harness.s3.assertConsumed()
    }

    /// A multipart upload with an upload ID that S3 no longer has isn't failed for its age either: HeadObject decides,
    /// as after any relaunch, and with no object of it the upload fails with S3's `NoSuchUpload`, with nothing aborted.
    ///
    /// - Given: a multipart upload saved in progress 8 days ago with its upload ID `mpu-1` and part 1 stored, with no
    ///   task left, whose ListParts gets S3's 404 `NoSuchUpload`, and whose HeadObject gets a 404
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it fails with `.notFound`, S3's code `NoSuchUpload`; no task was made; S3 got ListParts and HeadObject, and
    ///      no abort
    ///
    func testAStaleMultipartUploadS3NoLongerHasFailsAsHeadObjectDecides() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1").written(ago: eightDays)],
            parts: [part(id, 1)]
        )
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        harness.s3.once("HeadObject") { (_: HeadObjectInput) -> HeadObjectOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: nil)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "notFound")
        XCTAssertEqual(error.s3ErrorCode, "NoSuchUpload")
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, ["ListParts", "HeadObject"])
        harness.s3.assertConsumed()
    }

    /// A download that had not run for more than 7 days, with no task left, fails as it is linked, instead of asking
    /// for its bytes again.
    ///
    /// - Given: a download saved in progress 8 days ago, pinned to an ETag, with no task left
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it fails with `.transfer`, saying the download had not run for 7 days; no task was made
    ///
    func testAStaleDownloadFailsInsteadOfStartingOver() async throws {
        let harness = try ReattachHarness(for: self)
        await harness.seed([TransferRecord.download("download-1", to: harness.locals.url("video.mp4"), eTag: "\"etag-1\"").written(ago: eightDays)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await downloadFailure(of: try XCTUnwrap(listed.first).downloadOperation())
        assertS3Error(error, ExpectedS3Error(
            caseName: "transfer",
            description: "The download had not run for more than 7 days, so it was stopped.",
            suggestion: "Start the download again."
        ))
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// An upload whose earlier task still runs adopts it however long ago its record was written: a transfer with a
    /// task is never failed by age.
    ///
    /// - Given: an upload saved in progress 30 days ago, and a session that still runs its attempt 1's task
    /// - When:
    ///    - the transfers are listed, and then that task completes
    /// - Then:
    ///    - it is listed in progress; its task was resumed and no other made; it completes
    ///
    func testAStaleUploadThatAdoptsItsTaskIsNotFailed() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload(id, of: local).written(ago: 30 * 86_400)])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag(id)])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
    }

    /// A paused transfer can always be resumed, so it is never failed by age.
    ///
    /// - Given: an upload and a download saved paused 30 days ago, the upload's file unchanged
    /// - When:
    ///    - the transfers are listed, and the coordinator settles
    /// - Then:
    ///    - both are listed paused; no task was made, S3 got no call, and the store got no write
    ///
    func testAPausedTransferIsNeverFailedByAge() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let age: TimeInterval = 30 * 86_400
        await harness.seed([
            try TransferRecord.upload("upload-1", of: local, state: .paused, created: 1).written(ago: age),
            TransferRecord.download("download-1", to: harness.locals.url("video.mp4"), state: .paused, eTag: "\"etag-1\"", created: 2)
                .written(ago: age)
        ])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "download-1"])
        XCTAssertEqual(try listed[0].uploadOperation().state, .paused)
        XCTAssertEqual(try listed[1].downloadOperation().state, .paused)
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, [])
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
    }

    /// A transfer is stale only once its record was last written more than 7 days ago, by the clock's date: one written
    /// exactly 7 days ago starts over.
    ///
    /// - Given: three uploads saved in progress with no task left, last written 7 days less a millisecond, exactly 7
    ///   days, and 7 days and a millisecond before the clock's time
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the first two start over, each making its attempt 1's task once its file is checked; the third fails with
    ///      `.transfer` and makes none
    ///
    func testATransferIsStaleOnlyPastSevenDays() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let ages: [TimeInterval] = [sevenDays - 0.001, sevenDays, sevenDays + 0.001]
        await harness.seed(try ages.enumerated().map { index, age in
            try TransferRecord.upload("upload-\(index + 1)", of: local, created: TimeInterval(index)).written(ago: age)
        })
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(Set(harness.transport.madeTags), [earlierTag("upload-1"), earlierTag("upload-2")])
        let error = try await uploadFailure(of: try listed[2].uploadOperation())
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual(try listed[0].uploadOperation().state, .inProgress)
        XCTAssertEqual(try listed[1].uploadOperation().state, .inProgress)
    }

    /// A multipart upload that had not run for more than 7 days but has no upload ID, since it was creating it, has
    /// nothing in S3 to resume, so the age rule still applies, on a session that keeps an earlier launch's tasks too:
    /// it fails with nothing underneath, and nothing is aborted.
    ///
    /// - Given: a multipart upload saved in progress 8 days ago with no upload ID, with no task left, on a default
    ///   session and on one that keeps an earlier launch's tasks, as a background one does
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - on each, it fails with `.transfer`, saying it was stopped, with nothing underneath; S3 got no call
    ///
    func testAStaleMultipartUploadWithNoUploadIDHasNothingToAbort() async throws {
        for keeps in [false, true] {
            let harness = try ReattachHarness(for: self, transport: FakeTransport(keepsEarlierLaunchesTasks: keeps))
            let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
            await harness.seed([try TransferRecord.upload("upload-1", of: local, partSize: partSize).written(ago: eightDays)])
            let client = try harness.makeClient()

            let listed = try await client.listTransfers()

            let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
            assertS3Error(error, ExpectedS3Error(
                caseName: "transfer",
                description: "The upload had not run for more than 7 days, so it was stopped.",
                suggestion: "Start the upload again."
            ))
            XCTAssertNil(error.underlyingError, "\(keeps)")
            await client.coordinator().quiesce()
            XCTAssertEqual(harness.s3.operations, [], "\(keeps)")
        }
    }

    /// On a session that keeps an earlier launch's tasks, as the background session of iOS, tvOS and watchOS does, the
    /// end of an earlier task may come only after the session has stopped listing it, so a download or a single-part
    /// upload is never failed for its age there: one with no task listed starts over, as a recent one does, and the
    /// earlier task's late end, which shares the restart's tag, is dropped by its `taskIdentifier`.
    ///
    /// - Given: a session that keeps an earlier launch's tasks and holds its listing, and a download and a single-part
    ///   upload saved in progress 8 days ago, whose attempt 1's tasks finish without reporting their ends, so the
    ///   listing names neither
    /// - When:
    ///    - the transfers are listed, and the coordinator settles; then the earlier tasks' 200s are reported, with their
    ///      identifiers, the download's with a staged file and the upload's with the ETag "old"; then the restarts'
    ///      tasks complete
    /// - Then:
    ///    - both are listed in progress, having made their attempt 1's tasks again; the late ends change neither, and
    ///      cancel no task; the download then completes into its file from its restart's bytes, and the upload with its
    ///      restart's ETag
    ///
    func testAStaleTransferOnABackgroundSessionStartsOverThoughItsEarlierTaskEndsLate() async throws {
        let listGate = Gate()
        let earlier = [earlierTag("download-1"), earlierTag("upload-1")]
        let transport = FakeTransport(listGate: listGate, earlierTasks: earlier.map(\.taskDescription), keepsEarlierLaunchesTasks: true)
        let harness = try ReattachHarness(for: self, transport: transport)
        let photo = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let video = harness.locals.url("video.mp4")
        await harness.seed([
            TransferRecord.download("download-1", to: video, eTag: "\"etag-1\"", created: 1).written(ago: eightDays),
            try TransferRecord.upload("upload-1", of: photo, created: 2).written(ago: eightDays)
        ])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)
        earlier.forEach(harness.transport.finishWithoutReporting)
        await listGate.open()
        let listed = try await listing.value
        await coordinator.quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["download-1", "upload-1"])
        let download = try listed[0].downloadOperation()
        let upload = try listed[1].uploadOperation()
        XCTAssertEqual(download.state, .inProgress)
        XCTAssertEqual(upload.state, .inProgress)
        XCTAssertEqual(Set(harness.transport.madeTags), Set(earlier))
        let before = (download.handle.snapshot, upload.handle.snapshot)
        let identifiers = harness.transport.earlierLaunchTasks.map(\.identifier)
        let headers = ["ETag": "\"etag-1\"", "Content-Length": "10"]
        let late = try StagedFiles(for: self).stage(Data(repeating: 7, count: 10))
        harness.transport.emit(.completed(earlier[0], downloaded(headers: headers, file: late), task: identifiers[0]))
        harness.transport.emit(.completed(earlier[1], uploaded(headers: ["ETag": "\"old\""]), task: identifiers[1]))
        await coordinator.quiesce()
        XCTAssertEqual(download.handle.snapshot, before.0)
        XCTAssertEqual(upload.handle.snapshot, before.1)
        XCTAssertEqual(harness.transport.cancelledTags, [])

        let staged = try StagedFiles(for: self).stage(objectBytes(10))
        harness.transport.emit(.completed(earlier[0], downloaded(headers: headers, file: staged)))
        harness.transport.emit(.completed(earlier[1], uploaded(headers: ["ETag": "\"etag-new\""])))
        let downloadResult = try await boundedValue(of: download)
        XCTAssertEqual(downloadResult.localURL, video)
        XCTAssertEqual(try Data(contentsOf: video), objectBytes(10))
        let uploadResult = try await boundedValue(of: upload)
        XCTAssertEqual(uploadResult.item.eTag, "\"etag-new\"")
    }

    /// A multipart upload with an upload ID is never failed by age, so one whose every part's ETag is stored, which
    /// needs only its Complete, is checked against S3, as after any relaunch, and completes.
    ///
    /// - Given: a multipart upload saved in progress 8 days ago with its upload ID `mpu-1` and its three parts stored,
    ///   with no task left, whose S3 lists the three parts
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - after one ListParts, CompleteMultipartUpload names the three, and the upload completes; no abort was sent
    ///
    func testAStaleMultipartUploadWithEveryPartStoredCompletes() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1", created: -eightDays).written(ago: eightDays)],
            parts: [part(id, 1), part(id, 2), part(id, 3)]
        )
        let parts = [1, 2, 3].map { (number: Int) in
            S3ClientTypes.Part(eTag: "\"etag-\(number)\"", partNumber: number, size: Int(number == 3 ? 100 : partSize))
        }
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: parts) }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.partNumber), [1, 2, 3])
        XCTAssertEqual(harness.s3.operations, ["ListParts", "CompleteMultipartUpload"])
        harness.s3.assertConsumed()
    }

    /// A multipart upload with an upload ID whose Complete S3 took before the app was gone isn't failed by age either:
    /// S3 no longer has the upload, and HeadObject finds the object it made, which completes it.
    ///
    /// - Given: a multipart upload saved in progress 8 days ago with `mpu-1` and its three parts stored, with no task
    ///   left, whose ListParts gets S3's 404 `NoSuchUpload`, and whose object has the multipart ETag of those parts and
    ///   the file's size
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - after ListParts, one HeadObject; the upload completes with the object's ETag; no abort was sent
    ///
    func testAStaleMultipartUploadS3CompletedIsTakenAsCompleted() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1", created: -eightDays).written(ago: eightDays)],
            parts: (1 ... 3).map { hexPart(id, $0) }
        )
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        let size = Int(2 * partSize + 100)
        let made = Date(timeIntervalSinceReferenceDate: -eightDays + 10)
        let eTag = partsETag
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(contentLength: size, eTag: eTag, lastModified: made)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, partsETag)
        XCTAssertEqual(harness.s3.operations, ["ListParts", "HeadObject"])
        harness.s3.assertConsumed()
    }

    /// A part's write dates the multipart upload's record: `updatedAt` stays the record's last write.
    ///
    /// - Given: a multipart upload saved in progress 6 days ago, with its upload ID `mpu-1` and part 1 stored, whose S3
    ///   lists part 1
    /// - When:
    ///    - the transfers are listed, which saves the record as the upload goes on; an hour later part 2's task
    ///      completes
    /// - Then:
    ///    - part 2's write dates the stored record an hour into the launch
    ///
    func testAPartsWriteDatesItsRecord() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 3 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1").written(ago: 6 * 86_400)],
            parts: [part(id, 1)]
        )
        let listedParts = Self.listedParts([1])
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: listedParts) }
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        await client.coordinator().quiesce()
        XCTAssertTrue(harness.transport.madeTags.contains(earlierTag(id, part: 2)), "\(harness.transport.madeTags)")

        harness.coordinators.clock.advance(by: 3_600 * 1_000_000_000)
        harness.transport.emit(.completed(earlierTag(id, part: 2), MultipartFixture.uploaded(2)))
        await client.coordinator().quiesce()

        let stored = await harness.store.stored
        XCTAssertEqual(stored.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 3_600)])
    }

    /// A transfer that starts over after a relaunch is saved as it does, so its age counts from that launch: one
    /// restarted 2 days before the next launch isn't stale there, however long ago it was first written.
    ///
    /// - Given: a download saved in progress 6 days before the first launch, pinned to an ETag, with no task left
    /// - When:
    ///    - the first launch lists the transfers; then the next launch, 2 days later, whose session has none of the
    ///      first's tasks, lists them
    /// - Then:
    ///    - the first launch saves the record, waiting, dated then, and makes the download's task; the next launch
    ///      starts it over too, making its task, and doesn't fail it
    ///
    func testATransferThatStartsOverAfterARelaunchIsSavedAndNotStaleLater() async throws {
        let store = RecordingTransferStore()
        let first = try ReattachHarness(for: self, store: store)
        await first.seed([TransferRecord.download("download-1", to: first.locals.url("video.mp4"), eTag: "\"etag-1\"").written(ago: 6 * 86_400)])
        let clientA = try first.makeClient()
        _ = try await clientA.listTransfers()
        await clientA.coordinator().quiesce()
        XCTAssertEqual(first.transport.madeTags.count, 1)
        let log = await store.log
        XCTAssertEqual(log, ["upsert 4 waiting"])
        let stored = await store.stored
        XCTAssertEqual(stored.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 0)])

        let second = try ReattachHarness(for: self, store: store)
        second.coordinators.clock.advance(by: UInt64(2 * 86_400) * 1_000_000_000)
        let clientB = try second.makeClient()
        let listed = try await clientB.listTransfers()
        await clientB.coordinator().quiesce()

        XCTAssertEqual(second.transport.madeTags.count, 1)
        XCTAssertNotEqual(try XCTUnwrap(listed.first).downloadOperation().state, .failed)
        withExtendedLifetime(clientA) {}
    }

    // MARK: - Uploads whose local file is missing or changed

    /// An upload whose local file changed fails with `.localFile` as the store is cleaned up, paused ones included,
    /// without waiting for a resume; a multipart upload is aborted, its record keeping its upload ID until the abort
    /// clears. Another file put in the file's place, of its size and modification date, is a changed file too.
    ///
    /// - Given: a single-part upload saved paused whose file has grown since, a multipart upload saved paused with its
    ///   upload ID `mpu-1` whose file has a new modification date since, whose ListParts S3 answers with no part and
    ///   whose abort S3 confirms, and a single-part upload saved paused whose file another of the same size and
    ///   modification date, so another inode number, has replaced
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then the transfers are listed
    /// - Then:
    ///    - all three fail naming a changed file; no task was made; S3 got the abort of `mpu-1`; the multipart
    ///      upload's record is saved failed with `mpu-1`, then without it
    ///
    func testAPausedUploadWhoseFileChangedFails() async throws {
        let harness = try ReattachHarness(for: self)
        let photo = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let video = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let replaced = try harness.locals.file("replaced.jpg", holding: objectBytes(100))
        let replacement = try harness.locals.file("replaced.jpg.new", holding: objectBytes(100))
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        for url in [replaced, replacement] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        await harness.seed([
            try TransferRecord.upload("upload-1", of: photo, state: .paused, created: 1),
            try TransferRecord.upload("upload-2", of: video, state: .paused, partSize: partSize, uploadId: "mpu-1", created: 2),
            try TransferRecord.upload("upload-3", of: replaced, state: .paused, created: 3)
        ])
        try objectBytes(120).write(to: photo)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: video.path)
        XCTAssertEqual(rename(replacement.path, replaced.path), 0, "\(errno)")
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: []) }
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2", "upload-3"])
        let changed = ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload changed after the upload started.",
            suggestion: "Start the upload again once nothing is writing to the file."
        )
        for transfer in listed {
            assertS3Error(try await uploadFailure(of: transfer.uploadOperation()), changed)
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let multipart = await harness.store.upserts.filter { $0.id == TransferID("upload-2") }
        XCTAssertEqual(multipart.map(\.state), [.failed, .failed])
        XCTAssertEqual(multipart.map(\.uploadId), ["mpu-1", nil])
    }

    /// A paused `uploadFile` upload whose file is missing, as one on a drive that isn't connected, or one iCloud
    /// evicted, isn't failed as the store is cleaned up: it stays paused with its parts, and once its file is back, its
    /// resume goes on.
    ///
    /// - Given: a multipart upload of three parts saved paused with its upload ID `mpu-1` and part 1 stored, whose file
    ///   was moved away since, keeping its size and date, as an ejected drive's; S3 lists part 1 and confirms the
    ///   Complete
    /// - When:
    ///    - the transfers are listed, and the coordinator settles; then the file is moved back, the upload resumed, and
    ///      parts 2 and 3's tasks complete
    /// - Then:
    ///    - it is listed paused, having made no task; S3 got only ListParts, and the store no write; after the resume,
    ///      it makes parts 2 and 3's tasks and completes with the Complete's ETag; no abort was sent
    ///
    func testAPausedUploadWhoseFileIsMissingWaitsForItsResume() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, state: .paused, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(id, 1)]
        )
        let away = local.deletingLastPathComponent().appendingPathComponent("video.away", isDirectory: false)
        try FileManager.default.moveItem(at: local, to: away)
        let parts = s3Parts([1])
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: parts) }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.operations, ["ListParts"])
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
        try FileManager.default.moveItem(at: away, to: local)
        operation.resume()
        await client.coordinator().quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), [earlierTag(id, part: 2), earlierTag(id, part: 3)])
        harness.transport.emit(.completed(earlierTag(id, part: 2), MultipartFixture.uploaded(2)))
        harness.transport.emit(.completed(earlierTag(id, part: 3), MultipartFixture.uploaded(3)))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        harness.s3.assertConsumed()
    }

    /// A paused upload whose file is still missing when it is resumed fails then, with `.localFile`, and only then is a
    /// multipart upload's abort sent.
    ///
    /// - Given: a single-part upload and a multipart upload, with its upload ID `mpu-2` and part 1 stored, saved
    ///   paused, whose files are gone since; S3 lists the multipart upload's part 1 and confirms its abort
    /// - When:
    ///    - the transfers are listed, and the coordinator settles; then both are resumed
    /// - Then:
    ///    - both are listed paused, the store got no write, and S3 no abort; after the resume, each fails naming a
    ///      missing file, no task was made, and S3 then got the abort of `mpu-2`
    ///
    func testAPausedUploadWhoseFileIsStillMissingAtItsResumeFails() async throws {
        let harness = try ReattachHarness(for: self)
        let photo = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let video = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [
                try TransferRecord.upload("upload-1", of: photo, state: .paused, created: 1),
                try TransferRecord.upload("upload-2", of: video, state: .paused, partSize: partSize, uploadId: "mpu-2", created: 2)
            ],
            parts: [part("upload-2", 1)]
        )
        try FileManager.default.removeItem(at: photo)
        try FileManager.default.removeItem(at: video)
        let parts = s3Parts([1])
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: parts) }
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2"])
        let operations = try listed.map { try $0.uploadOperation() }
        XCTAssertEqual(operations.map(\.state), [.paused, .paused])
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
        XCTAssertEqual(harness.s3.abortedUploadIds, [])
        operations.forEach { $0.resume() }
        let missing = ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload is missing.",
            suggestion: "Check that the file exists, then start the upload again."
        )
        for operation in operations {
            assertS3Error(try await uploadFailure(of: operation), missing)
        }
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-2"])
    }

    /// A running upload whose file changed fails, and the task it adopted is cancelled.
    ///
    /// - Given: an upload saved in progress whose session still runs its attempt 1's task, and whose file has a new
    ///   modification date since
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it fails naming a changed file; its task was resumed at the link, then cancelled
    ///
    func testARunningUploadWhoseFileChangedFailsAndItsTaskIsCancelled() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload(id, of: local)])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: local.path)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.errorDescription, "The file to upload changed after the upload started.")
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag(id)])
        XCTAssertEqual(harness.transport.earlierLaunchTasks.map(\.wasCancelled), [true])
    }

    /// A resumable upload is never aborted: a paused multipart upload whose file is as it was stays paused, however old,
    /// and resumes.
    ///
    /// - Given: a multipart upload saved paused 30 days ago with its upload ID `mpu-1` and parts 1 and 2 stored, its file
    ///   unchanged, whose S3 lists both parts
    /// - When:
    ///    - the transfers are listed, then the upload is resumed, and part 3's task completes
    /// - Then:
    ///    - it is listed paused after one ListParts, and S3 got no abort; the resume sends part 3 alone, and it completes
    ///
    func testAResumableUploadIsNeverAborted() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, state: .paused, partSize: partSize, uploadId: "mpu-1").written(ago: 30 * 86_400)],
            parts: [part(id, 1), part(id, 2)]
        )
        let parts = [1, 2].map { (number: Int) in
            S3ClientTypes.Part(eTag: "\"etag-\(number)\"", partNumber: number, size: Int(MultipartFixture.partSize))
        }
        harness.s3.always("ListParts") { (_: ListPartsInput) in ListPartsOutput(isTruncated: false, parts: parts) }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.s3.operations, ["ListParts"])
        operation.resume()
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, part: 3)])
        harness.transport.emit(.completed(earlierTag(id, part: 3), uploaded(headers: ["ETag": "\"etag-3\""])))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        harness.s3.assertConsumed()
    }

    /// The check reads a file's size and date without opening it, and fails an upload only for a file that is missing or
    /// changed: one the app can't open now, as while the device's lock keeps it closed, is left to the upload's own
    /// check, when it next reads the file, unless it changed.
    ///
    /// - Given: two uploads saved paused whose files can't be opened, their permissions taken away: one has the record's
    ///   size and date, and the other has grown since
    /// - When:
    ///    - the transfers are listed, and the coordinator settles
    /// - Then:
    ///    - the first is still paused, unwritten; the second fails naming a changed file
    ///
    func testAnUploadWhoseFileCantBeOpenedNowFailsOnlyIfItChanged() async throws {
        let harness = try ReattachHarness(for: self)
        let unchanged = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let changed = try harness.locals.file("video.jpg", holding: objectBytes(100))
        await harness.seed([
            try TransferRecord.upload("upload-1", of: unchanged, state: .paused, created: 1),
            try TransferRecord.upload("upload-2", of: changed, state: .paused, created: 2)
        ])
        try objectBytes(120).write(to: changed)
        for file in [unchanged, changed] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            XCTAssertThrowsError(try UploadSource.inspect(file))
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(try listed[0].uploadOperation().state, .paused)
        let error = try await uploadFailure(of: listed[1].uploadOperation())
        XCTAssertEqual(error.errorDescription, "The file to upload changed after the upload started.")
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.id), [TransferID("upload-2")])
    }

    /// A file the check can't reach now, as one in a folder the app may not search, is left to the upload's own check,
    /// when it next reads the file: the check fails an upload only for a file that is missing or changed.
    ///
    /// - Given: an upload saved paused whose file is in a folder whose permissions are taken away, so reading the
    ///   file's attributes fails with `EACCES`
    /// - When:
    ///    - the transfers are listed, and the coordinator settles
    /// - Then:
    ///    - it is still paused, and the store got no write
    ///
    func testAnUploadWhoseFileCantBeReachedNowIsLeftToItsOwnCheck() async throws {
        let harness = try ReattachHarness(for: self)
        let folder = harness.locals.directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let local = folder.appendingPathComponent("photo.jpg", isDirectory: false)
        try objectBytes(100).write(to: local)
        await harness.seed([try TransferRecord.upload("upload-1", of: local, state: .paused)])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        XCTAssertThrowsError(try UploadSource.attributes(of: local)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(try XCTUnwrap(listed.first).uploadOperation().state, .paused)
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [])
    }

    /// An `uploadData` upload found in the store whose staged copy of its data is missing or changed fails with the
    /// texts of the client's copy, which the app never had, as its own check would: not those of an app's file. A
    /// missing copy fails even while paused, since the client's own copy can't come back, as an app's file on a drive
    /// that isn't connected may.
    ///
    /// - Given: two `uploadData` uploads saved paused, one whose staged copy is gone since, and one whose copy has grown
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then the transfers are listed
    /// - Then:
    ///    - the first fails saying the client's copy of the data is missing, and the second that it changed; no task was
    ///      made
    ///
    func testAnUploadDataWhoseStagedCopyIsMissingOrChangedFails() async throws {
        let harness = try ReattachHarness(for: self)
        let missing = try stage("upload-1.data", in: harness.staging)
        let changed = try stage("upload-2.data", in: harness.staging)
        await harness.seed([
            try TransferRecord.upload("upload-1", of: missing, state: .paused, kind: .uploadData, created: 1),
            try TransferRecord.upload("upload-2", of: changed, state: .paused, kind: .uploadData, created: 2)
        ])
        try FileManager.default.removeItem(at: missing)
        try objectBytes(20).write(to: changed)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2"])
        assertS3Error(try await uploadFailure(of: listed[0].uploadOperation()), ExpectedS3Error(
            caseName: "localFile",
            description: "The client's copy of the data to upload is missing.",
            suggestion: "Start the upload again."
        ))
        assertS3Error(try await uploadFailure(of: listed[1].uploadOperation()), ExpectedS3Error(
            caseName: "localFile",
            description: "The client's copy of the data to upload changed after the upload started.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A multipart upload whose file is gone still completes if S3 has every part, which needs no file: the check's
    /// failure waits for ListParts, which decides, though the check's result comes first. So does one whose every
    /// part's ETag is stored, and one whose store lacks a part S3 lists.
    ///
    /// - Given: two multipart uploads saved in progress, `mpu-1` with its three parts stored and `mpu-2` with parts 1
    ///   and 2, whose files are both gone since, and whose ListParts S3 holds, then answers with all three parts
    /// - When:
    ///    - the transfers are listed, and S3 answers ListParts once the check's result is applied
    /// - Then:
    ///    - each completes, its CompleteMultipartUpload naming its three parts; no abort was sent
    ///
    func testAMultipartUploadS3HasEveryPartOfCompletesThoughItsFileIsGone() async throws {
        let harness = try ReattachHarness(for: self)
        let video = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let movie = try harness.locals.file("movie.mov", size: 2 * partSize + 100)
        await harness.seed(
            [
                try TransferRecord.upload("upload-1", of: video, key: "public/video.mov", partSize: partSize, uploadId: "mpu-1", created: 1),
                try TransferRecord.upload("upload-2", of: movie, key: "public/movie.mov", partSize: partSize, uploadId: "mpu-2", created: 2)
            ],
            parts: [part("upload-1", 1), part("upload-1", 2), part("upload-1", 3), part("upload-2", 1), part("upload-2", 2)]
        )
        try FileManager.default.removeItem(at: video)
        try FileManager.default.removeItem(at: movie)
        let listing = Gate()
        let parts = s3Parts([1, 2, 3])
        harness.s3.always("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            await listing.wait()
            return ListPartsOutput(isTruncated: false, parts: parts)
        }
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-\(input.uploadId ?? "")\"", key: input.key)
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        // Once the check's result is applied, only the held ListParts are in flight.
        let checked = await waitFor { await coordinator.effectCount == 2 }
        XCTAssertTrue(checked)
        await listing.open()

        let first = try await boundedValue(of: listed[0].uploadOperation())
        let second = try await boundedValue(of: listed[1].uploadOperation())
        XCTAssertEqual([first.item.eTag, second.item.eTag], ["\"etag-mpu-1\"", "\"etag-mpu-2\""])
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.map { $0.multipartUpload?.parts?.map(\.partNumber) }, [[1, 2, 3], [1, 2, 3]])
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
    }

    /// A multipart upload whose file is gone, and whose Complete S3 took before the app was gone, is taken as completed
    /// though the check's result comes first: S3 no longer has the upload, and HeadObject finds the object it made.
    ///
    /// - Given: a multipart upload saved in progress with `mpu-1` and its three parts stored, whose file is gone since,
    ///   whose ListParts S3 holds, then answers with its 404 `NoSuchUpload`, and whose object has the multipart ETag of
    ///   those parts and the file's size
    /// - When:
    ///    - the transfers are listed, and S3 answers ListParts once the check's result is applied
    /// - Then:
    ///    - after ListParts, one HeadObject; the upload completes with the object's ETag; no abort was sent
    ///
    func testAMultipartUploadS3CompletedIsTakenAsCompletedThoughItsFileIsGone() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: (1 ... 3).map { hexPart(id, $0) }
        )
        try FileManager.default.removeItem(at: local)
        let listing = Gate()
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            await listing.wait()
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        let size = Int(2 * partSize + 100)
        let eTag = partsETag
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(contentLength: size, eTag: eTag, lastModified: Date(timeIntervalSinceReferenceDate: 10))
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        let checked = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(checked)
        await listing.open()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, partsETag)
        XCTAssertEqual(harness.s3.operations, ["ListParts", "HeadObject"])
        harness.s3.assertConsumed()
    }

    /// A multipart upload whose file is gone, and which S3 lacks a part of, fails once ListParts answers, with its abort:
    /// sending that part would need the file. Until S3 answers, it hasn't failed.
    ///
    /// - Given: a multipart upload saved in progress with `mpu-1` and parts 1 and 2 stored, whose file is gone since,
    ///   whose ListParts S3 holds, then answers with parts 1 and 2, and whose abort S3 confirms
    /// - When:
    ///    - the transfers are listed, and S3 answers ListParts once the check's result is applied
    /// - Then:
    ///    - until S3 answers, the upload waits, and S3 got only the ListParts; then it fails naming a missing file, no
    ///      task was made, and S3 got the abort of `mpu-1`
    ///
    func testAMultipartUploadS3LacksAPartOfFailsOnceListPartsAnswers() async throws {
        let id = "upload-1"
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(id, 1), part(id, 2)]
        )
        try FileManager.default.removeItem(at: local)
        let listing = Gate()
        let parts = s3Parts([1, 2])
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            await listing.wait()
            return ListPartsOutput(isTruncated: false, parts: parts)
        }
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        let checked = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(checked)
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .waiting)
        XCTAssertEqual(harness.s3.operations, ["ListParts"])
        await listing.open()

        assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload is missing.",
            suggestion: "Check that the file exists, then start the upload again."
        ))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// The check drops a CreateMultipartUpload that waits for a client's context as it fails the upload, as a cancel
    /// does: the upload ends at once, and nothing is sent, so there is nothing to abort.
    ///
    /// - Given: a multipart upload saved paused with no upload ID, whose file has a new modification date since, on a
    ///   coordinator no client is bound to, linked; and the blocking-I/O queue held
    /// - When:
    ///    - a client binds, which starts the cleanup, whose check waits for the queue; the upload is listed; the client
    ///      is closed, and the upload resumed, so its Create waits for a context; then the queue goes on
    /// - Then:
    ///    - while the queue is held, one effect waits for a context; then the upload fails naming a changed file, no
    ///      effect waits, and S3 got no call
    ///
    func testTheCheckDropsACreateThatWaitsForAContext() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try TransferRecord.upload("upload-1", of: local, state: .paused, partSize: partSize)])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: local.path)
        let coordinator = harness.makeUnboundCoordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        coordinator.blockingIO.queue.async { hold.wait() }
        let client = try harness.makeClient()

        coordinator.inbox.yield(.bind(client.core.context))
        let listed = try await coordinator.listTransfers()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        await client.close()
        operation.resume()
        await coordinator.barrier()
        let waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 1)
        hold.signal()

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.errorDescription, "The file to upload changed after the upload started.")
        await coordinator.quiesce()
        let left = await coordinator.effectsWaitingForContext
        XCTAssertEqual(left, 0)
        XCTAssertEqual(harness.s3.operations, [])
    }

    // MARK: - Helpers

    /// The parts `numbers` as S3's ListParts lists them, each of the fixture's part size, with the ETag `"etag-<number>"`.
    private static func listedParts(_ numbers: [Int]) -> [S3ClientTypes.Part] {
        numbers.map { S3ClientTypes.Part(eTag: "\"etag-\($0)\"", partNumber: $0, size: Int(MultipartFixture.partSize)) }
    }

    /// The parts `numbers` of a file of two parts and 100 bytes, as S3's ListParts lists them, with the ETags `part`
    /// stores.
    private func s3Parts(_ numbers: [Int]) -> [S3ClientTypes.Part] {
        numbers.map { S3ClientTypes.Part(eTag: "\"etag-\($0)\"", partNumber: $0, size: Int($0 == 3 ? 100 : partSize)) }
    }

    /// Part `number` of upload `id`, stored with the ETag `"etag-<number>"`.
    private func part(_ id: String, _ number: Int) -> PartRecord {
        PartRecord(transferID: TransferID(id), number: number, size: number == 3 ? 100 : partSize, eTag: "\"etag-\(number)\"")
    }

    /// `part(id, number)` with `MultipartFixture.hexETag`'s ETag, from which S3 makes `partsETag`.
    private func hexPart(_ id: String, _ number: Int) -> PartRecord {
        PartRecord(transferID: TransferID(id), number: number, size: number == 3 ? 100 : partSize, eTag: MultipartFixture.hexETag(number))
    }

    /// The multipart ETag of three parts stored with `hexPart`, quoted, as S3 makes it.
    private let partsETag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""
}
