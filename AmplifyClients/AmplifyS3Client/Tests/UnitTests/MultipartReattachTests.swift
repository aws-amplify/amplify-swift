//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// A multipart upload an earlier launch saved, reattached on a fake transport with S3's calls scripted (§5.9, step 6):
/// ListParts checks its parts once a client binds, and HeadObject tells whether an upload S3 no longer has completed.
///
/// Each upload is of a file of three parts, 5 MiB, 5 MiB and 100 bytes, as upload `mpu-1`.
final class MultipartReattachTests: XCTestCase {

    private let id = "upload-1"
    private let partSize = MultipartFixture.partSize

    // MARK: - ListParts

    /// The parts are checked with ListParts only once a client binds, and S3's answer decides: an ETag the store lacks
    /// is S3's, and a stored part S3 lacks is sent again; then the upload completes with them all.
    ///
    /// - Given: an upload saved in progress with parts 1 and 3 stored, on a coordinator no client is bound to, whose S3
    ///   lists parts 1 and 2
    /// - When:
    ///    - it reattaches, then a client binds, and part 3's new task completes
    /// - Then:
    ///    - before the bind S3 got no call; after it, one ListParts of the upload, then part 3 alone is sent, from its
    ///      100 bytes; part 2's ETag is saved; CompleteMultipartUpload names part 1 and part 2 by S3's ETags and part 3
    ///      by its new one
    ///
    func testListPartsChecksThePartsOnlyOnceAClientBinds() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")]
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        scriptComplete(harness)
        let coordinator = harness.makeUnboundCoordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        XCTAssertEqual(harness.s3.operations, [])

        let client = try harness.makeClient()
        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.quiesce()
        XCTAssertEqual(harness.s3.inputs("ListParts", as: ListPartsInput.self).map(\.uploadId), ["mpu-1"])
        let tag = earlierTag(id, part: 3)
        XCTAssertEqual(harness.transport.madeTags, [tag])
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(harness.transport.madeRequests.first?.upload?.file)).count, 100)
        harness.transport.emit(.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-3b\""]))))
        await coordinator.quiesce()

        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.partNumber), [1, 2, 3])
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3b\""])
        // S3's ETag for part 2 is saved, then part 3's new one.
        let parts = await harness.store.writes.compactMap { write -> PartRecord? in
            guard case .part(let part, _) = write else {
                return nil
            }
            return part
        }
        XCTAssertEqual(parts.map(\.number), [2, 3])
        XCTAssertEqual(parts.map(\.eTag), ["\"etag-2\"", "\"etag-3b\""])
        harness.s3.assertConsumed()
        withExtendedLifetime(client) {}
    }

    /// A ListParts that S3 refuses is a check skipped: the stored parts stand, and the upload goes on from them.
    ///
    /// - Given: an upload saved in progress with all three parts stored, whose ListParts is refused with S3's 403
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - CompleteMultipartUpload names the three stored ETags, no part is sent, and the upload completes
    ///
    func testAFailedListPartsLeavesTheStoredParts() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\""), part(3, eTag: "\"etag-3\"")]
        )
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        scriptComplete(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3\""])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.s3.assertConsumed()
    }

    /// ListParts follows every page: each next page starts after the marker S3 gave, and the parts of every page are
    /// checked together.
    ///
    /// - Given: an upload saved in progress with no part stored, whose ListParts answers parts 1 and 2 on a page S3
    ///   says is truncated, with the marker "2", then part 3 on the last page
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - two ListParts were sent, the second after "2"; no part is sent, and CompleteMultipartUpload names S3's three
    ///      ETags
    ///
    func testListPartsFollowsEveryPage() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")])
        let firstPage = [listed(1, "\"etag-1\""), listed(2, "\"etag-2\"")]
        let lastPage = [listed(3, "\"etag-3\"")]
        harness.s3.once("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: true, nextPartNumberMarker: "2", parts: firstPage)
        }
        harness.s3.once("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: false, parts: lastPage)
        }
        scriptComplete(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        _ = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(harness.s3.inputs("ListParts", as: ListPartsInput.self).map(\.partNumberMarker), [nil, "2"])
        XCTAssertEqual(harness.transport.madeTags, [])
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3\""])
        harness.s3.assertConsumed()
    }

    /// A page that repeats the marker it was asked for ends the listing, so a reply that never ends can't keep the
    /// upload checking.
    ///
    /// - Given: an upload saved in progress with parts 1 and 2 stored, whose ListParts answers part 1 on a truncated
    ///   page with the marker "1", then the same page again
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - two ListParts were sent, both naming part 1; part 2, which they lack, and part 3 are sent
    ///
    func testListPartsStopsAtAPageThatRepeatsItsMarker() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")]
        )
        let page = [listed(1, "\"etag-1\"")]
        harness.s3.always("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: true, nextPartNumberMarker: "1", parts: page)
        }
        let client = try harness.makeClient()

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.s3.inputs("ListParts", as: ListPartsInput.self).map(\.partNumberMarker), [nil, "1"])
        XCTAssertEqual(Set(harness.transport.madeTags), [earlierTag(id, part: 2), earlierTag(id, part: 3)])
        harness.s3.assertConsumed()
    }

    /// A part whose adopted task completes while ListParts is in flight keeps its ETag: S3's answer, which it may have
    /// made before the part arrived, doesn't send the part again.
    ///
    /// - Given: an upload saved in progress with no part stored, whose session runs part 1's task, and whose ListParts
    ///   is held, then answers with no part
    /// - When:
    ///    - a client lists the transfers, part 1's task completes while ListParts is held, and then ListParts answers
    /// - Then:
    ///    - tasks are made for parts 2 and 3 alone
    ///
    func testAPartThatCompletesWhileListPartsIsInFlightIsNotSentAgain() async throws {
        let adopted = earlierTag(id, part: 1)
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [adopted.taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")])
        let listGate = Gate()
        let sent = Locked(false)
        harness.s3.once("ListParts") { (_: ListPartsInput) async -> ListPartsOutput in
            sent.update { $0 = true }
            await listGate.wait()
            return ListPartsOutput(isTruncated: false, parts: [])
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        _ = try await client.listTransfers()
        let listing = await waitUntil { sent.value }
        XCTAssertTrue(listing)

        harness.transport.emit(.completed(adopted, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-1\""]))))
        await coordinator.barrier()
        await listGate.open()
        await coordinator.quiesce()

        XCTAssertEqual(Set(harness.transport.madeTags), [earlierTag(id, part: 2), earlierTag(id, part: 3)])
    }

    /// A part's task the session still runs is adopted, and runs on while ListParts checks the others; its end counts.
    ///
    /// - Given: an upload saved in progress with parts 1 and 2 stored, whose session runs part 3's attempt 2, and whose
    ///   S3 lists parts 1 and 2
    /// - When:
    ///    - a client lists the transfers, and then part 3's task completes
    /// - Then:
    ///    - part 3's task was resumed and no task made; the upload completes, naming part 3 by that task's ETag
    ///
    func testAPartsTaskTheSessionStillRunsIsAdopted() async throws {
        let tag = earlierTag(id, part: 3, attempt: 2)
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")]
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        scriptComplete(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.resumedTags, [tag])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.transport.emit(.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-3\""]))))
        _ = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"etag-2\"", "\"etag-3\""])
        harness.s3.assertConsumed()
    }

    /// An adopted part's task sends the copy its attempt was given, which for an attempt that presigned its URL again
    /// is an earlier attempt's: when that URL expires too, the new attempt sends that copy, which then goes.
    ///
    /// - Given: an upload saved in progress with parts 1 and 2 stored, whose session runs part 3's attempt 2, which
    ///   presigned attempt 1's URL again, so attempt 1's copy is the one staged
    /// - When:
    ///    - a client lists the transfers, attempt 2's task gets S3's 403 "Request has expired", and attempt 3's task
    ///      completes
    /// - Then:
    ///    - attempt 3's task sends attempt 1's copy; the upload completes, with no abort, and no part copy is left
    ///
    func testAnAdoptedPartsNewURLSendsTheCopyItsAttemptWasGiven() async throws {
        let tag = earlierTag(id, part: 3, attempt: 2)
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")]
        )
        let staging = StagingDirectory(scope: .test, baseDirectory: harness.baseDirectory)
        try staging.create()
        let copy = staging.partFile(for: earlierTag(id, part: 3, attempt: 1))
        try Data(count: 100).write(to: copy)
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        scriptComplete(harness)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        await coordinator.quiesce()
        harness.transport.emit(.completed(tag, uploadFailed(403, code: "AccessDenied", message: "Request has expired")))
        await coordinator.quiesce()

        let next = earlierTag(id, part: 3, attempt: 3)
        XCTAssertEqual(harness.transport.madeTags, [next])
        XCTAssertEqual(harness.transport.madeRequests.first?.upload?.file, copy)
        harness.transport.emit(.completed(next, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-3\""]))))
        _ = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        XCTAssertEqual(staging.partCopies(), [])
        harness.s3.assertConsumed()
    }

    /// The late end of an earlier launch's part task that the session neither listed nor reported before the link is
    /// stale, though the part's restart repeats its attempt: their `taskIdentifier`s differ.
    ///
    /// - Given: an upload saved in progress with parts 1 and 3 stored, whose S3 lists both, and whose part 2's attempt
    ///   1 task finished without reporting its end, on a session that holds its listing, which then doesn't name it
    /// - When:
    ///    - the transfers are listed, part 2's restart, its attempt 1, is made, and then the earlier task's progress
    ///      and its 200 with the ETag "old" are reported, with its identifier
    /// - Then:
    ///    - neither changes the upload: its progress stays, no Complete is sent, and no task is cancelled; the
    ///      restart's own 200 then completes it, and CompleteMultipartUpload names part 2 by the restart's ETag
    ///
    func testAnEarlierLaunchsPartEndingAfterTheLinkDoesNotTakeTheRestartsPlace() async throws {
        let tag = earlierTag(id, part: 2)
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate, earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(3, eTag: "\"etag-3\"")]
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (3, "\"etag-3\"", 100)])
        scriptComplete(harness)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let listing = Task { try await client.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)
        harness.transport.finishWithoutReporting(tag)
        await listGate.open()
        let listed = try await listing.value
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        let made = await waitUntil { harness.transport.madeTags == [tag] }
        XCTAssertTrue(made, "Part 2's restart should repeat attempt 1: \(harness.transport.madeTags)")
        await coordinator.quiesce()
        let before = operation.handle.snapshot
        let earlier = try XCTUnwrap(harness.transport.earlierLaunchTasks.first)

        harness.transport.emit(.progress(tag, bytes: partSize, total: partSize, task: earlier.identifier))
        harness.transport.emit(.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"old\""])), task: earlier.identifier))
        await coordinator.quiesce()

        XCTAssertEqual(operation.handle.snapshot, before)
        XCTAssertFalse(harness.s3.operations.contains("CompleteMultipartUpload"))
        XCTAssertEqual(harness.transport.cancelledTags, [])
        harness.transport.emit(.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"new\""]))))
        _ = try await boundedValue(of: operation)
        let completed = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completed.first?.multipartUpload?.parts?.map(\.eTag), ["\"etag-1\"", "\"new\"", "\"etag-3\""])
        harness.s3.assertConsumed()
    }

    /// A paused multipart upload is checked, stays paused, and resumes with the part S3 lacks.
    ///
    /// - Given: an upload saved paused with parts 1 and 2 stored, whose S3 lists both
    /// - When:
    ///    - a client lists the transfers, then the upload is resumed, and part 3's task completes
    /// - Then:
    ///    - it was listed paused after one ListParts, with no task; the resume sends part 3 alone, and it completes
    ///
    func testAPausedMultipartUploadStaysPausedAndResumes() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, state: .paused, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")]
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        scriptComplete(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.s3.operations, ["ListParts"])
        XCTAssertEqual(harness.transport.madeTags, [])
        operation.resume()
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [earlierTag(id, part: 3)])
        harness.transport.emit(.completed(earlierTag(id, part: 3), .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-3\""]))))
        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.size, 2 * partSize + 100)
        harness.s3.assertConsumed()
    }

    /// A paused multipart upload whose parts S3 all has completes as it is checked, with no resume.
    ///
    /// - Given: an upload saved paused with its three parts stored, whose S3 lists all three
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - after one ListParts, CompleteMultipartUpload names the three, and the operation completes; no task was made
    ///
    func testAPausedMultipartUploadWhosePartsS3AllHasCompletes() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, state: .paused, partSize: partSize, uploadId: "mpu-1")],
            parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\""), part(3, eTag: "\"etag-3\"")]
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize), (3, "\"etag-3\"", 100)])
        scriptComplete(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(harness.s3.operations, ["ListParts", "CompleteMultipartUpload"])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.s3.assertConsumed()
    }

    // MARK: - An upload S3 no longer has

    /// When S3 has no such upload, an object the upload made is taken as its result: its ETag is the one its stored
    /// parts make, it has the file's size, and S3 made it after the upload started. Nothing is aborted.
    ///
    /// - Given: an upload saved in progress, started at the reference date, with its three parts' ETags, whose ListParts
    ///   gets S3's 404 `NoSuchUpload`, and whose object has their multipart ETag, the file's size and a date 10 s after
    ///   the start
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - after ListParts, one HeadObject of the key; the upload completes with the object's ETag and version ID and
    ///      the record's size, content type and metadata; no abort was sent, and the record went
    ///
    func testAnUploadS3NoLongerHasCompletesIfItsObjectIsTheUploads() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, key: "public/video.mov", partSize: partSize, uploadId: "mpu-1")],
            parts: (1 ... 3).map { part($0, eTag: MultipartFixture.hexETag($0)) }
        )
        scriptNoSuchUpload(harness)
        let size = Int(2 * partSize + 100)
        let eTag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(contentLength: size, eTag: eTag, lastModified: Date(timeIntervalSinceReferenceDate: 10), versionId: "version-9")
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item, S3Item(
            path: "public/video.mov",
            size: 2 * partSize + 100,
            eTag: eTag,
            contentType: "image/jpeg",
            metadata: ["camera": "X100"],
            versionID: "version-9"
        ))
        XCTAssertEqual(harness.s3.operations, ["ListParts", "HeadObject"])
        XCTAssertEqual(harness.s3.inputs("HeadObject", as: HeadObjectInput.self).map(\.key), ["public/video.mov"])
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 7 completed", "delete"])
        harness.s3.assertConsumed()
    }

    /// A ListParts that times out is sent again after its backoff. When S3 then has no such upload, HeadObject finds
    /// the object of the Complete whose answer was lost, and the upload completes with it: no Complete and no abort are
    /// sent.
    ///
    /// - Given: an upload saved in progress with its three parts' ETags, whose first ListParts times out and whose next
    ///   gets S3's 404 `NoSuchUpload`, and whose object has the parts' multipart ETag
    /// - When:
    ///    - a client lists the transfers, and the clock passes ListParts' backoff
    /// - Then:
    ///    - the wake sleeps until 0.25 s, the backoff's end, with one ListParts sent; then a second ListParts goes, and
    ///      a HeadObject; the upload completes with the object's ETag
    ///
    func testAListPartsTimeoutIsSentAgainAndFindsALostComplete() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, key: "public/video.mov", partSize: partSize, uploadId: "mpu-1")],
            parts: (1 ... 3).map { part($0, eTag: MultipartFixture.hexETag($0)) }
        )
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw URLError(.timedOut)
        }
        scriptNoSuchUpload(harness)
        let eTag = scriptOwnObject(harness)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        let clock = harness.coordinators.clock
        let armed = await waitUntil { clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed, "The wake should sleep until ListParts' backoff ends: \(clock.deadlines)")
        XCTAssertEqual(harness.s3.operations, ["ListParts"])
        clock.advance(to: seconds(0.25))

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, eTag)
        XCTAssertEqual(harness.s3.operations, ["ListParts", "ListParts", "HeadObject"])
        harness.s3.assertConsumed()
    }

    /// After a ListParts S3 refused, as without `s3:ListMultipartUploadParts`, a Complete that S3 answers with
    /// `NoSuchUpload` goes to HeadObject: the upload completes if the object is its own, and fails with `.notFound`
    /// otherwise. Neither sends an abort.
    ///
    /// - Given: two uploads saved in progress with their three parts' ETags, whose ListParts gets S3's 403 and whose
    ///   Complete gets its 404 `NoSuchUpload`; the first's object has the parts' multipart ETag, the second's another
    ///   ETag of three parts
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - each sends ListParts, the Complete and HeadObject; the first completes with its object's ETag, the second
    ///      fails with `.notFound`, S3's `NoSuchUpload`; S3 got no abort
    ///
    func testACompletesNoSuchUploadAfterARefusedListPartsIsConfirmed() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let ids = ["upload-1", "upload-2"]
        await harness.seed(
            try ids.enumerated().map { index, id in
                try .upload(id, of: local, key: "public/\(id).mov", partSize: partSize, uploadId: "mpu-\(index + 1)", created: 0)
            },
            parts: ids.flatMap { id in (1 ... 3).map { part($0, eTag: MultipartFixture.hexETag($0), of: id) } }
        )
        harness.s3.always("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        harness.s3.always("CompleteMultipartUpload") { (_: CompleteMultipartUploadInput) -> CompleteMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        let size = Int(2 * partSize + 100)
        let ownETag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""
        harness.s3.always("HeadObject") { (input: HeadObjectInput) -> HeadObjectOutput in
            let eTag = input.key == "public/upload-1.mov" ? ownETag : "\"0123456789abcdef0123456789abcdef-3\""
            return HeadObjectOutput(contentLength: size, eTag: eTag, lastModified: Date(timeIntervalSinceReferenceDate: 10))
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let first = try XCTUnwrap(listed.first { $0.transferID == "upload-1" })
        let second = try XCTUnwrap(listed.first { $0.transferID == "upload-2" })
        let result = try await boundedValue(of: first.uploadOperation())
        XCTAssertEqual(result.item.eTag, ownETag)
        let error = try await uploadFailure(of: second.uploadOperation())
        XCTAssertEqual(error.caseName, "notFound")
        XCTAssertEqual(error.s3ErrorCode, "NoSuchUpload")
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.s3.operations.count(where: { $0 == "CompleteMultipartUpload" }), 2)
        XCTAssertEqual(harness.s3.operations.count(where: { $0 == "HeadObject" }), 2)
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        harness.s3.assertConsumed()
    }

    /// An offline relaunch sends no Complete until ListParts gets through: past its budget, a ListParts that finds no
    /// network connection is sent again every 10 to 20 s, and the upload waits meanwhile, with nothing aborted.
    ///
    /// - Given: an upload saved in progress with its three parts' ETags, whose ListParts finds no network connection 12
    ///   times, past the 10 attempts of the connectivity budget, and then lists every part
    /// - When:
    ///    - a client lists the transfers, and the clock passes each of ListParts' backoffs
    /// - Then:
    ///    - the upload waits through 13 ListParts, the last 3 after 15 s each with a jitter of one half; then one
    ///      CompleteMultipartUpload goes, and the upload completes; S3 got no abort
    ///
    func testAnOfflineRelaunchSendsNoCompleteUntilListPartsGetsThrough() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: (1 ... 3).map { part($0, eTag: "\"etag-\($0)\"") }
        )
        let calls = Locked(0)
        let parts = (1 ... 3).map { listed($0, "\"etag-\($0)\"") }
        harness.s3.always("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            calls.update { $0 += 1 }
            guard calls.value > 12 else {
                throw URLError(.notConnectedToInternet)
            }
            return ListPartsOutput(isTruncated: false, parts: parts)
        }
        scriptComplete(harness)
        let client = try harness.makeClient()
        let transfers = try await client.listTransfers()
        let operation = try XCTUnwrap(transfers.first).uploadOperation()
        let clock = harness.coordinators.clock

        var waits: [UInt64] = []
        for sent in 1 ... 12 {
            let armed = await waitUntil { harness.s3.operations.count == sent && clock.deadlines.count == 1 }
            XCTAssertTrue(armed, "ListParts \(sent): \(harness.s3.operations), \(clock.deadlines)")
            let deadline = try XCTUnwrap(clock.deadlines.first)
            waits.append(deadline - clock.now())
            XCTAssertEqual(operation.state, .waiting)
            clock.advance(to: deadline)
        }

        let result = try await boundedValue(of: operation)
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        XCTAssertEqual(Array(waits.suffix(3)), Array(repeating: seconds(15), count: 3))
        XCTAssertEqual(harness.s3.operations, Array(repeating: "ListParts", count: 13) + ["CompleteMultipartUpload"])
        harness.s3.assertConsumed()
    }

    /// When S3 has no such upload and no object the upload made, the upload fails with S3's `NoSuchUpload`, and
    /// nothing is aborted: an object of another number of parts, an earlier upload's object of as many parts, a later
    /// upload's of as many parts and the file's size, as another device's, none, or any while a part's ETag isn't
    /// stored, since the object's ETag must be the one the stored part ETags make.
    ///
    /// - Given: five uploads saved in progress, each whose ListParts gets S3's 404 `NoSuchUpload`, the first four with
    ///   their three parts' ETags and the last with parts 1 and 2's; the first's object has an ETag of 13 parts, the
    ///   second's an ETag of 3 parts and the file's size but a date an hour before the upload started, the third has no
    ///   object, the fourth's has the file's size and another ETag of 3 parts, made 10 s after the start, and the
    ///   last's the ETag its three parts would make
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - each fails with `.notFound`, the upload no longer existing, with S3's status and code; S3 got no abort
    ///
    func testAnUploadS3NoLongerHasFailsIfNoObjectIsTheUploads() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let keys = ["a", "b", "c", "d", "e"]
        await harness.seed(
            try keys.enumerated().map { index, key in
                try .upload(
                    "upload-\(index + 1)",
                    of: local,
                    key: "public/\(key).mov",
                    partSize: partSize,
                    uploadId: "mpu-\(index + 1)",
                    created: TimeInterval(index + 1)
                )
            },
            parts: (1 ... 5).flatMap { upload in
                (1 ... (upload == 5 ? 2 : 3)).map { part($0, eTag: MultipartFixture.hexETag($0), of: "upload-\(upload)") }
            }
        )
        harness.s3.always("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
        let size = Int(2 * partSize + 100)
        let partsETag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""
        harness.s3.always("HeadObject") { (input: HeadObjectInput) -> HeadObjectOutput in
            switch input.key {
            case "public/a.mov":
                return HeadObjectOutput(contentLength: size, eTag: "\"abc-13\"", lastModified: Date(timeIntervalSinceReferenceDate: 10))
            case "public/b.mov":
                return HeadObjectOutput(contentLength: size, eTag: partsETag, lastModified: Date(timeIntervalSinceReferenceDate: -3_600))
            case "public/d.mov":
                let other = "\"0123456789abcdef0123456789abcdef-3\""
                return HeadObjectOutput(contentLength: size, eTag: other, lastModified: Date(timeIntervalSinceReferenceDate: 14))
            case "public/e.mov":
                return HeadObjectOutput(contentLength: size, eTag: partsETag, lastModified: Date(timeIntervalSinceReferenceDate: 15))
            default:
                throw TransferResponseFailure(statusCode: 404, s3ErrorCode: nil)
            }
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.count, 5)
        for transfer in listed {
            let error = try await uploadFailure(of: transfer.uploadOperation())
            assertS3Error(error, ExpectedS3Error(
                caseName: "notFound",
                description: "The multipart upload no longer exists. S3 returned HTTP 404 NoSuchUpload.",
                suggestion: "Start the upload again.",
                statusCode: 404,
                s3ErrorCode: "NoSuchUpload"
            ))
        }
        await client.coordinator().quiesce()
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.uploadId), [nil, nil, nil, nil, nil])
    }

    /// A paused multipart upload S3 no longer has fails as it is checked, with no resume, when S3 has no object of it.
    ///
    /// - Given: an upload saved paused, whose ListParts gets S3's 404 `NoSuchUpload`, and whose HeadObject gets a 404
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - it fails with `.notFound`, and S3 got no abort
    ///
    func testAPausedMultipartUploadS3NoLongerHasFails() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload(id, of: local, state: .paused, partSize: partSize, uploadId: "mpu-1")])
        scriptNoSuchUpload(harness)
        harness.s3.once("HeadObject") { (_: HeadObjectInput) -> HeadObjectOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: nil)
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "notFound")
        XCTAssertEqual(error.s3ErrorCode, "NoSuchUpload")
        XCTAssertEqual(harness.s3.operations, ["ListParts", "HeadObject"])
        harness.s3.assertConsumed()
    }

    // MARK: - With no upload ID

    /// A rebuilt upload with no upload ID sends CreateMultipartUpload again with its record's request: its content type,
    /// metadata and server-side encryption; and its parts go through S3 Transfer Acceleration, as it asked.
    ///
    /// - Given: an SSE-KMS upload with the key `key-1`, accelerated, saved in progress with a part size and no upload ID
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - CreateMultipartUpload asks for `aws:kms` with `key-1`, `image/jpeg` and the metadata; each of the three
    ///      parts' tasks is a PUT of an accelerated URL
    ///
    func testAnUploadWithNoUploadIDCreatesItAgainWithItsRecordsRequest() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        var record = try TransferRecord.upload(id, of: local, partSize: partSize)
        record.serverSideEncryption = .awsKMS(keyID: "key-1")
        record.useAccelerateEndpoint = true
        await harness.seed([record])
        harness.s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-2")
        }
        let client = try harness.makeClient()

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()

        let created = try XCTUnwrap(harness.s3.inputs("CreateMultipartUpload", as: CreateMultipartUploadInput.self).first)
        XCTAssertEqual(created.key, "public/photo.jpg")
        XCTAssertEqual(created.serverSideEncryption, .awsKms)
        XCTAssertEqual(created.ssekmsKeyId, "key-1")
        XCTAssertEqual(created.contentType, "image/jpeg")
        XCTAssertEqual(created.metadata, ["camera": "X100"])
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 3).map { earlierTag(id, part: $0) }))
        let hosts = harness.transport.madeRequests.map { $0.upload?.request.url?.host }
        XCTAssertEqual(hosts, Array(repeating: "my-app-bucket.s3-accelerate.amazonaws.com", count: 3))
        harness.s3.assertConsumed()
    }

    /// A cancel of a rebuilt upload whose CreateMultipartUpload waits for a client's context ends it at once, cancelled:
    /// the Create was never sent, so no upload is made or aborted.
    ///
    /// - Given: an upload saved paused before its Create, with a part size and no upload ID, listed by a client that is
    ///   then closed
    /// - When:
    ///    - it is resumed, which asks for the Create, and then cancelled
    /// - Then:
    ///    - after the resume one effect waits for a context; after the cancel none does, its `value` throws
    ///      `.cancelled`, and S3 got no call
    ///
    func testACancelWhileTheCreateWaitsForAContextEndsTheUpload() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload(id, of: local, state: .paused, partSize: partSize)])
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let listed = try await client.listTransfers()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        await client.close()

        operation.resume()
        await coordinator.quiesce()
        var waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 1)
        operation.cancel()

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        await coordinator.quiesce()
        waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 0)
        XCTAssertEqual(harness.s3.operations, [])
    }

    // MARK: - With no client's context

    /// A rebuilt upload that fails while no open client is bound or registered keeps its abort, which waits for a
    /// context once the upload has finished, and is sent once a client binds; the result is then listed once.
    ///
    /// - Given: an upload saved in progress, on a coordinator no client is bound to, whose session runs part 1's task
    /// - When:
    ///    - it reattaches, part 1's task ends with S3's 403 `AccessDenied`, and then a client binds, and the transfers
    ///      are listed twice
    /// - Then:
    ///    - before the bind, one effect waits for a context, the abort, as ListParts was dropped with the upload; after
    ///      it, AbortMultipartUpload of `mpu-1` is sent, the record loses its upload ID, and only the first list has
    ///      the upload, failed with `.accessDenied`
    ///
    func testAnAbortWaitsForAContextOnceTheUploadHasFinished() async throws {
        let adopted = earlierTag(id, part: 1)
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [adopted.taskDescription]))
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed([try .upload(id, of: local, partSize: partSize, uploadId: "mpu-1")])
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
        let coordinator = harness.makeUnboundCoordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        harness.transport.emit(.completed(adopted, uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        await coordinator.quiesce()

        let waiting = await coordinator.effectsWaitingForContext
        XCTAssertEqual(waiting, 1)
        XCTAssertEqual(harness.s3.operations, [])
        let client = try harness.makeClient()
        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.quiesce()
        XCTAssertEqual(harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).map(\.uploadId), ["mpu-1"])
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.last?.uploadId, nil)
        XCTAssertEqual(upserts.last?.delivered, false)
        let listed = try await coordinator.listTransfers()
        XCTAssertEqual(listed.map(\.transferID), [id])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "accessDenied")
        let again = try await coordinator.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
        withExtendedLifetime(client) {}
    }

    // MARK: - The local file

    /// A multipart upload whose file changed since it started fails with `.localFile` when a part's copy next reads
    /// it, and is aborted.
    ///
    /// - Given: an upload saved in progress with parts 1 and 2 stored, whose S3 lists both, and whose file was written
    ///   to since
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - part 3's copy fails it with `.localFile`, a changed file; no part's task was made, and the upload is aborted
    ///
    func testAMultipartUploadWhoseFileChangedFailsWithLocalFile() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let record = try TransferRecord.upload(id, of: local, partSize: partSize, uploadId: "mpu-1")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: local.path)
        await harness.seed([record], parts: [part(1, eTag: "\"etag-1\""), part(2, eTag: "\"etag-2\"")])
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload changed after the upload started.",
            suggestion: "Start the upload again once nothing is writing to the file."
        ))
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).map(\.uploadId), ["mpu-1"])
        harness.s3.assertConsumed()
    }

    // MARK: - The stall watchdog

    /// An adopted part's task is watched for a stall only once it has sent some of its body: one that has sent bytes
    /// and then sends nothing for the client's stall timeout fails its upload, while one that has sent nothing, which
    /// URLSession may still hold back, gets no stall deadline.
    ///
    /// - Given: two uploads saved in progress with parts 1 and 2 stored, whose session runs each one's part 3 attempt
    ///   2, which had sent 50 of its 100 bytes in the first and none in the second; S3 lists parts 1 and 2 of each, and
    ///   the client has a 60 s stall timeout
    /// - When:
    ///    - the client lists the transfers at 0 s, and the clock reaches 50 s, where the first's window opens, then
    ///      60 s, and then 120 s
    /// - Then:
    ///    - the first counts its part's 50 bytes, and fails with `.transfer`, reason `.stall`; at 120 s the second is in
    ///      progress with no deadline, its part's task neither cancelled nor made again, and only the first's upload
    ///      was aborted
    ///
    func testAnAdoptedPartIsWatchedForAStallOnlyOnceItHasSentBytes() async throws {
        let watched = earlierTag(id, part: 3, attempt: 2)
        let heldBack = earlierTag("upload-2", part: 3, attempt: 2)
        let transport = FakeTransport(earlierTasks: [watched.taskDescription, heldBack.taskDescription], bytesSent: { $0 == watched ? 50 : 0 })
        let harness = try ReattachHarness(for: self, transport: transport)
        let video = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        let clip = try harness.locals.file("clip.mov", size: 2 * partSize + 100)
        await harness.seed(
            [
                try .upload(id, of: video, key: "public/video.mov", partSize: partSize, uploadId: "mpu-1"),
                try .upload("upload-2", of: clip, key: "public/clip.mov", partSize: partSize, uploadId: "mpu-2")
            ],
            parts: [1, 2].flatMap { [part($0, eTag: "\"etag-\($0)\""), part($0, eTag: "\"etag-\($0)\"", of: "upload-2")] }
        )
        scriptListParts(harness, [(1, "\"etag-1\"", partSize), (2, "\"etag-2\"", partSize)])
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        let coordinator = client.coordinator()
        let clock = harness.coordinators.clock

        let listed = try await client.listTransfers()
        await coordinator.quiesce()
        let first = try XCTUnwrap(listed.first { $0.transferID == id }).uploadOperation()
        let second = try XCTUnwrap(listed.first { $0.transferID == "upload-2" }).uploadOperation()
        XCTAssertEqual(Set(harness.transport.resumedTags), [watched, heldBack])
        XCTAssertEqual(first.handle.snapshot.transferredBytes, 2 * partSize + 50)
        let opening = await coordinator.wakeDeadline
        XCTAssertEqual(opening, seconds(50))
        clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)
        clock.advance(to: seconds(60))
        let error = try await uploadFailure(of: first)
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)

        // The wake for the first's stopped task, bounded at 90 s, goes once it ticks.
        clock.advance(to: seconds(120))
        let unarmed = await waitFor { await coordinator.wakeDeadline == nil }
        XCTAssertTrue(unarmed)
        await coordinator.quiesce()
        XCTAssertEqual(second.state, .inProgress)
        XCTAssertEqual(harness.transport.cancelledTags, [watched])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).map(\.uploadId), ["mpu-1"])
    }

    // MARK: - Helpers

    private func part(_ number: Int, eTag: String, of transfer: String? = nil) -> PartRecord {
        PartRecord(transferID: TransferID(transfer ?? id), number: number, size: number == 3 ? 100 : partSize, eTag: eTag)
    }

    /// Answers the next HeadObject with the object an upload of the fixture's three hex-ETag parts makes, of the file's
    /// size, dated 10 s after the start; returns its ETag.
    private func scriptOwnObject(_ harness: ReattachHarness) -> String {
        let size = Int(2 * partSize + 100)
        let eTag = "\"\(MultipartFixture.multipartETag((1 ... 3).map(MultipartFixture.hexETag)))\""
        harness.s3.once("HeadObject") { (_: HeadObjectInput) in
            HeadObjectOutput(contentLength: size, eTag: eTag, lastModified: Date(timeIntervalSinceReferenceDate: 10), versionId: "version-9")
        }
        return eTag
    }

    /// Part `number` as ListParts lists it, of its size in the fixture's plan.
    private func listed(_ number: Int, _ eTag: String) -> S3ClientTypes.Part {
        S3ClientTypes.Part(eTag: eTag, partNumber: number, size: Int(number == 3 ? 100 : partSize))
    }

    /// Answers every ListParts with `parts`, as numbers, ETags and sizes, on one page.
    private func scriptListParts(_ harness: ReattachHarness, _ parts: [(Int, String, Int64)]) {
        harness.s3.always("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(
                isTruncated: false,
                parts: parts.map { S3ClientTypes.Part(eTag: $0.1, partNumber: $0.0, size: Int($0.2)) }
            )
        }
    }

    private func scriptNoSuchUpload(_ harness: ReattachHarness) {
        harness.s3.once("ListParts") { (_: ListPartsInput) -> ListPartsOutput in
            throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
        }
    }

    private func scriptComplete(_ harness: ReattachHarness) {
        harness.s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            CompleteMultipartUploadOutput(bucket: input.bucket, eTag: "\"etag-mpu\"", key: input.key)
        }
    }
}
