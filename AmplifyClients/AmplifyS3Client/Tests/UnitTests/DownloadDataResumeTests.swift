//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// How `downloadData` pauses and resumes: from the paused task's resume data when URLSession kept some, else by
/// downloading the range again from its first byte, since a download task keeps its bytes only in its resume data, with
/// `If-Match` on the version the first pause pinned; what it does when the object changed meanwhile; and pauses that
/// come while it presigns, waits to retry, or after its task finished.
final class DownloadDataResumeTests: XCTestCase {

    /// A paused download resumes from its resume data, without a new presign, and its value is the whole object.
    ///
    /// - Given: a download that has received 500 bytes of 1,000, on a transport whose tasks keep resume data and whose
    ///   responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is paused, then resumed; its second task reports the offset it resumed at, then the whole object, and
    ///      completes with 206, the same `ETag` and the whole object staged, as URLSession stages a resumed download
    /// - Then:
    ///    - the pause cancelled the first task for its resume data, with a snapshot of 500 of 1,000 bytes, paused; the
    ///      second task was made from that resume data; the value has all 1,000 bytes and the whole object's size
    ///
    func testAPausedDownloadResumesFromItsResumeData() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 500, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 500, totalBytes: 1_000, state: .paused))
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.count, 2)
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        harness.transport.emit(.progress(operation.tag(2), bytes: 500, total: 1_000))
        harness.transport.emit(.progress(operation.tag(2), bytes: 1_000, total: 1_000))
        let headers = ["Content-Length": "500", "Content-Range": "bytes 500-999/1000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(1_000))
        XCTAssertEqual(result.item.size, 1_000)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// A paused ranged download resumes from its resume data too, which URLSession keeps inside the range, and its
    /// total stays the range's size.
    ///
    /// - Given: a download of bytes 1,000 to 1,999 that has received 400 of them, on a transport whose tasks keep
    ///   resume data and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is paused and resumed; its second task reports 700 bytes of 1,000, the range's size, as URLSession
    ///      counts a resumed range, and completes with 206, the same `ETag` and the range's 1,000 bytes staged
    /// - Then:
    ///    - the second task was made from the resume data; the snapshots are 400 of 1,000 paused, 700 of 1,000 in
    ///      progress, then 1,000 of 1,000 completed; the value has the range's bytes, and the item the object's size
    ///
    func testAPausedRangedDownloadResumesFromItsResumeData() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 400, totalBytes: 1_000, state: .paused))
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        harness.transport.emit(.progress(operation.tag(2), bytes: 700, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 700, totalBytes: 1_000, state: .inProgress))
        let headers = ["Content-Range": "bytes 1400-1999/9000", "ETag": "\"etag-1\""]
        let bytes = Data(objectBytes(2_000).suffix(1_000))
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(bytes))))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes)
        XCTAssertEqual(result.item.size, 9_000)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// Without resume data a resumed download is presigned again and asks for its whole range, or its whole object,
    /// from the first byte, since the bytes it had received went with its task, and only for the version it paused on.
    ///
    /// - Given: two downloads, one of bytes 1,000 to 1,999 and one without a range, each part received, on a transport
    ///   whose tasks keep no resume data and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - each is paused and resumed
    /// - Then:
    ///    - each one's second task is a new download, with the same `Range` header as its first, or none; the first has
    ///      no `If-Match`, and the second `If-Match: "etag-1"`
    ///
    func testAResumeWithoutResumeDataDownloadsTheRangeAgainForThePausedVersion() async throws {
        let ranges: [(S3ByteRange?, String?)] = [(.closed(1_000 ... 1_999), "bytes=1000-1999"), (nil, nil)]
        for (range, expected) in ranges {
            let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { _ in "\"etag-1\"" }))
            let client = try harness.makeClient()
            let coordinator = client.coordinator()
            let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: range))
            await coordinator.quiesce()
            harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 1_000))

            operation.pause()
            await coordinator.quiesce()
            operation.resume()
            await coordinator.quiesce()

            let requests = harness.transport.madeRequests.compactMap(\.download)
            XCTAssertEqual(requests.count, 2, "\(String(describing: range))")
            XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Range") }, [expected, expected])
            XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-Match") }, [nil, "\"etag-1\""])
            XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        }
    }

    /// A result of another version than the paused one isn't taken: URLSession doesn't check the `ETag` of what a
    /// resume brings, and could have joined it to the paused bytes.
    ///
    /// - Given: a download paused on `ETag: "etag-1"` with resume data, and resumed from it
    /// - When:
    ///    - the task from the resume data completes with 206, `ETag: "etag-2"` and a staged file
    /// - Then:
    ///    - the file is deleted, and the next attempt is a new download with `If-Match: "etag-1"`, still in progress
    ///
    func testAResumedResultOfAnotherVersionIsNotTaken() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertNotNil(harness.transport.madeRequests.last?.resumeData)

        let headers = ["ETag": "\"etag-2\"", "Content-Range": "bytes 500-999/1000"]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// A second pause keeps the version the first pinned: a resumed response of another version, whose bytes URLSession
    /// joined to the kept ones, leaves resume data that is discarded, so the download asks for the pinned version
    /// again.
    ///
    /// - Given: a download paused at 500 bytes on `ETag: "etag-1"` with resume data, and resumed from it; the object has
    ///   changed, and S3, ignoring `If-Range`, answered the resume with `ETag: "etag-2"`
    /// - When:
    ///    - it is paused at 750 bytes and resumed; that download gets 412, and the one after completes with the new
    ///      version
    /// - Then:
    ///    - the third attempt is a new download with `If-Match: "etag-1"`, not one from the second pause's resume data,
    ///      which a task of attempt 0 that is never resumed discards; after its 412 the fourth has no `If-Match`, and
    ///      the value is the new version's bytes, with its `ETag`
    ///
    func testASecondPauseKeepsTheVersionTheFirstPinned() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { "\"etag-\($0.attempt == 1 ? 1 : 2)\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 500, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        harness.transport.emit(.progress(operation.tag(2), bytes: 750, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        harness.transport.emit(.completed(operation.tag(3), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        let headers = ["Content-Length": "1000", "ETag": "\"etag-2\""]
        harness.transport.emit(.completed(operation.tag(4), downloaded(headers: headers, file: try files.stage(objectBytes(1_000)))))
        let result = try await operation.value

        // The second pause's resume data, of both versions, is discarded with a task of attempt 0, never resumed.
        XCTAssertEqual(harness.transport.madeTags.map(\.attempt), [1, 2, 0, 3, 4])
        XCTAssertEqual(harness.transport.madeRequests.map(\.resumeData), [nil, resumeData("attempt 1"), resumeData("attempt 2"), nil, nil])
        XCTAssertFalse(harness.transport.resumedTags.contains(operation.tag(0)))
        let pins = harness.transport.madeRequests.compactMap(\.download).map { $0.value(forHTTPHeaderField: "If-Match") }
        XCTAssertEqual(pins, [nil, "\"etag-1\"", nil])
        XCTAssertEqual(result.data, objectBytes(1_000))
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// A pause of a task that has no response yet keeps the version an earlier pause pinned.
    ///
    /// - Given: a download paused on `ETag: "etag-1"` without resume data, and resumed, on a transport whose later
    ///   tasks have no response
    /// - When:
    ///    - its second download is paused and resumed
    /// - Then:
    ///    - the second and third downloads both have `If-Match: "etag-1"`
    ///
    func testAPauseBeforeAResponseKeepsThePinnedVersion() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { $0.attempt == 1 ? "\"etag-1\"" : nil }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()

        for _ in 1 ... 2 {
            operation.pause()
            await coordinator.quiesce()
            operation.resume()
            await coordinator.quiesce()
        }

        let pins = harness.transport.madeRequests.compactMap(\.download).map { $0.value(forHTTPHeaderField: "If-Match") }
        XCTAssertEqual(pins, [nil, "\"etag-1\"", "\"etag-1\""])
        XCTAssertEqual(harness.transport.resumedTags, (1 ... 3).map { operation.tag($0) })
    }

    /// A 412 on the paused version means the object changed: the download starts again from its first byte once,
    /// for the new version, and the next time fails with S3's 412.
    ///
    /// - Given: a download paused on `ETag: "etag-1"`, without resume data, and resumed
    /// - When:
    ///    - its `If-Match` download gets 412 `PreconditionFailed`; the download that follows is paused on
    ///      `ETag: "etag-2"` and resumed, and gets 412 too
    /// - Then:
    ///    - after the first 412 the next download has no `If-Match`; the second pins `"etag-2"`, and its 412 fails the
    ///      download with `.service` saying the object changed while it was being downloaded, and a failed snapshot
    ///
    func testAChangedObjectRestartsOnceThenFails() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { "\"etag-\($0.attempt < 3 ? 1 : 2)\"" }))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(4), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))

        do {
            _ = try await operation.value
            XCTFail("Expected the second 412 to fail the download")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "service",
                description: "The object changed while it was being downloaded. S3 returned HTTP 412 PreconditionFailed.",
                suggestion: "Start the download again.",
                statusCode: 412,
                s3ErrorCode: "PreconditionFailed"
            ))
        }
        let pins = harness.transport.madeRequests.compactMap(\.download).map { $0.value(forHTTPHeaderField: "If-Match") }
        XCTAssertEqual(pins, [nil, "\"etag-1\"", nil, "\"etag-2\""])
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A resume whose offset is past the end of what S3 has now, as when the object was replaced by a smaller one and
    /// S3 ignored `If-Range`, gets 416. The download falls back at once, uncounted, to a new download of the pinned
    /// version, so it starts over for the new one.
    ///
    /// - Given: a download paused at 500 bytes of 1,000 on `ETag: "etag-1"` with resume data, and resumed from it, on a
    ///   manual clock
    /// - When:
    ///    - the task from the resume data gets 416 `InvalidRange`; the new download with `If-Match` gets 412, and the
    ///      one after completes with the 200-byte replacement
    /// - Then:
    ///    - neither fallback waited for a backoff; the downloads' `If-Match` values are none, `"etag-1"` and none; the
    ///      value is the replacement's bytes, and no staged file is left
    ///
    func testAResumePastTheEndOfASmallerVersionStartsOverForIt() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 500, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))

        let invalidRange = S3Responses.errorXML(code: "InvalidRange", message: "The requested range is not satisfiable")
        let unsatisfiable = TaskResponse(statusCode: 416, headers: ["Content-Range": "bytes */200"], body: invalidRange, file: try files.stage(invalidRange))
        harness.transport.emit(.completed(operation.tag(2), .success(unsatisfiable)))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        let changed = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        harness.transport.emit(.completed(operation.tag(3), .success(TaskResponse(statusCode: 412, body: changed, file: try files.stage(changed)))))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(4))
        XCTAssertEqual(harness.clock.deadlines, [])
        let headers = ["Content-Length": "200", "ETag": "\"etag-2\""]
        harness.transport.emit(.completed(operation.tag(4), downloaded(headers: headers, file: try files.stage(objectBytes(200)))))
        let result = try await operation.value

        let pins = harness.transport.madeRequests.compactMap(\.download).map { $0.value(forHTTPHeaderField: "If-Match") }
        XCTAssertEqual(pins, [nil, "\"etag-1\"", nil])
        XCTAssertEqual(result.data, objectBytes(200))
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A resumed range that S3 answers with the whole object, as for an `If-Range` that names an old version, is
    /// cancelled at its first progress, uncounted, and the range is downloaded again for the pinned version.
    ///
    /// - Given: a download of bytes 1,000 to 1,999 paused at 400 of them on `ETag: "etag-1"` with resume data, and
    ///   resumed from it, on a manual clock
    /// - When:
    ///    - the task from the resume data reports 0 bytes of 9,000, the whole object's size
    /// - Then:
    ///    - that task is cancelled, and a new download asks for `bytes=1000-1999` with `If-Match: "etag-1"`, without a
    ///      backoff; the snapshot still shows 400 of 1,000
    ///
    func testAResumedRangeAnsweredWithTheWholeObjectIsCancelledAtOnce() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 400, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))

        harness.transport.emit(.progress(operation.tag(2), bytes: 0, total: 9_000))
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(1), operation.tag(2)])
        let request = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1000-1999")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        XCTAssertEqual(harness.clock.deadlines, [])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 400, totalBytes: 1_000, state: .inProgress))
    }

    /// A resumed range from an offset that S3 answers with the whole object is cancelled at its first progress too,
    /// since it reports more than the rest's size its earlier response gave, and the range is downloaded again for the
    /// pinned version.
    ///
    /// - Given: a download of `.from(4_000)` of a 10,000-byte object whose task reported 1,000 bytes of 6,000, paused
    ///   on `ETag: "etag-1"` with resume data, and resumed from it, on a manual clock
    /// - When:
    ///    - the task from the resume data reports 0 bytes of 10,000, the whole object's size
    /// - Then:
    ///    - that task is cancelled, and a new download asks for `bytes=4000-` with `If-Match: "etag-1"`, without a
    ///      backoff; the snapshot still shows 1,000 of 6,000
    ///
    func testAResumedRangeFromAnOffsetAnsweredWithTheWholeObjectIsCancelledAtOnce() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .from(4_000)))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 1_000, total: 6_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))

        harness.transport.emit(.progress(operation.tag(2), bytes: 0, total: 10_000))
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(1), operation.tag(2)])
        let request = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=4000-")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        XCTAssertEqual(harness.clock.deadlines, [])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 6_000, state: .inProgress))
    }

    /// Resume data a session refuses, such as data that isn't a property-list dictionary, makes the download start
    /// again at once, uncounted, with a new presign of its range for the paused version.
    ///
    /// - Given: a download of bytes 1,000 to 1,999 on a manual clock with a jitter of one half, on a transport whose
    ///   tasks give resume data that isn't a property list and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is paused and resumed, and the third attempt gets a 503
    /// - Then:
    ///    - the session refused the task from the resume data, and the third attempt is a new download of
    ///      `bytes=1000-1999` with `If-Match: "etag-1"`, which runs; after its 503 the download waits 0.25 s, the first
    ///      backoff, so the refused resume wasn't counted
    ///
    func testRefusedResumeDataStartsTheDownloadAgain() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { _ in Data("not a property list".utf8) },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(3)])
        let fallback = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(fallback.value(forHTTPHeaderField: "Range"), "bytes=1000-1999")
        XCTAssertEqual(fallback.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(3)])
        XCTAssertEqual(operation.state, .inProgress)
        let unavailable = TaskResponse(statusCode: 503, file: try files.stage(Data()))
        harness.transport.emit(.completed(operation.tag(3), .success(unavailable)))
        await coordinator.quiesce()
        let deadline = await coordinator.wakeDeadline
        XCTAssertEqual(deadline, seconds(0.25))
    }

    /// A task made from resume data that fails as the retry policy calls permanent, as one URLSession lost the file of
    /// does with `NSURLErrorUnsupportedURL`, makes the download start again at once, uncounted, with a new presign of
    /// its range for the paused version.
    ///
    /// - Given: a paused and resumed download of bytes 1,000 to 1,999, whose second task was made from resume data, on a
    ///   manual clock with a jitter of one half, on a transport whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - that task completes with `NSURLErrorUnsupportedURL`, and the third attempt with a 503
    /// - Then:
    ///    - the third attempt was a new download of `bytes=1000-1999` with `If-Match: "etag-1"`, started without a
    ///      backoff; after its 503 the download waits 0.25 s, the first backoff, so the failed resume wasn't counted
    ///
    func testAResumedTaskWhoseResumeDataIsUnusableStartsAgainUncounted() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(2), .failure(URLError(.unsupportedURL))))
        await coordinator.quiesce()
        let fallback = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(fallback.value(forHTTPHeaderField: "Range"), "bytes=1000-1999")
        XCTAssertEqual(fallback.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
        XCTAssertEqual(harness.clock.deadlines, [])
        let unavailable = TaskResponse(statusCode: 503, file: try files.stage(Data()))
        harness.transport.emit(.completed(operation.tag(3), .success(unavailable)))
        await coordinator.quiesce()

        let deadline = await coordinator.wakeDeadline
        XCTAssertEqual(deadline, seconds(0.25))
        XCTAssertEqual(operation.state, .waiting)
    }

    /// A network failure after bytes arrived is retried from the bytes URLSession kept in its error, after its backoff
    /// and counted, without a new presign.
    ///
    /// - Given: a download that has received 900 bytes of 1,000, on a manual clock with a jitter of one half
    /// - When:
    ///    - its task fails as a lost connection does, with resume data and its response's `ETag: "etag-1"`; the clock
    ///      moves to the first connectivity backoff's end, 0.375 s; the next task reports 1,000 bytes of 1,000 and
    ///      completes with 206, the same `ETag` and the whole object staged
    /// - Then:
    ///    - nothing was made before the wake; the second task was made from the error's resume data, with no second
    ///      presign; the value is the whole object, and the final snapshot 1,000 of 1,000
    ///
    func testANetworkFailureRetriesFromTheBytesURLSessionKept() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 900, total: 1_000))

        let lost = interrupted(.networkConnectionLost, resumeData: resumeData("failure 1"), eTag: "\"etag-1\"")
        harness.transport.emit(.completed(operation.tag(1), lost))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(2), on: coordinator)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("failure 1"))
        harness.transport.emit(.progress(operation.tag(2), bytes: 1_000, total: 1_000))
        let headers = ["Content-Length": "100", "Content-Range": "bytes 900-999/1000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(1_000))
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.download).count, 1)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// A resumed task's network failure keeps what URLSession kept in its error: the retry, after its backoff, is a
    /// task from that resume data, not a new download.
    ///
    /// - Given: a download paused at 250 bytes on `ETag: "etag-1"` with resume data, and resumed from it, on a manual
    ///   clock with a jitter of one half
    /// - When:
    ///    - the task from the resume data fails as an offline device does, with resume data of its own and no response
    /// - Then:
    ///    - the download waits 0.375 s, the first connectivity backoff, with nothing made; then the third task is made
    ///      from the failure's resume data, with no new presign
    ///
    func testAResumedTasksNetworkFailureKeepsThePausedBytes() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 250, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))

        harness.transport.emit(.completed(operation.tag(2), interrupted(.notConnectedToInternet, resumeData: resumeData("failure 2"))))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(3), on: coordinator)

        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2), operation.tag(3)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("failure 2"))
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.download).count, 1)
    }

    /// A resumed task's network failure without resume data is counted and retried after its backoff, as a new
    /// download of the pinned version.
    ///
    /// - Given: a download paused on `ETag: "etag-1"` with resume data, and resumed from it, on a manual clock with a
    ///   jitter of one half
    /// - When:
    ///    - the task from the resume data fails as an offline device does, with no resume data
    /// - Then:
    ///    - the download waits 0.375 s, the first connectivity backoff, with nothing made; then the third task is a
    ///      new download with `If-Match: "etag-1"`
    ///
    func testAResumedTasksNetworkFailureWithoutResumeDataIsCounted() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(2), .failure(URLError(.notConnectedToInternet))))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(3), on: coordinator)

        let request = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2), operation.tag(3)])
    }

    /// A failure's resume data pins its response's version, as a pause's does: a result of another version from it
    /// isn't taken.
    ///
    /// - Given: a download that was never paused, on a manual clock with a jitter of one half
    /// - When:
    ///    - its task fails as a lost connection does, with resume data and `ETag: "etag-1"`; after the backoff, the
    ///      task made from that data completes with 206, `ETag: "etag-2"` and a staged file
    /// - Then:
    ///    - the file is deleted, and the next attempt is a new download with `If-Match: "etag-1"`
    ///
    func testAFailedTasksResumeDataIsKeptForItsVersion() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        let lost = interrupted(.networkConnectionLost, resumeData: resumeData("failure 1"), eTag: "\"etag-1\"")
        harness.transport.emit(.completed(operation.tag(1), lost))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(2), on: coordinator)
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("failure 1"))

        let headers = ["ETag": "\"etag-2\"", "Content-Range": "bytes 500-999/1000"]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
    }

    /// A resumed range whose file doesn't hold exactly its bytes isn't taken, whatever offset URLSession resumed it at:
    /// the range is downloaded again for the pinned version.
    ///
    /// - Given: a download of `.closed(1_000 ... Int64.max)` of a 10,000-byte object whose task received 4,000 bytes,
    ///   paused on `ETag: "etag-1"` with resume data, and resumed from it
    /// - When:
    ///    - the task from the resume data completes with 206, the same `ETag` and `bytes 4000-9999/10000`, as if
    ///      URLSession had counted the resumed offset from byte 0, its staged file the range's first 4,000 bytes joined
    ///      to the object's from byte 4,000; the new download then completes with the range's 9,000 bytes
    /// - Then:
    ///    - the joined file is deleted; the third task is a new download of `bytes=1000-9223372036854775807` with
    ///      `If-Match: "etag-1"`; the value is the range's 9,000 bytes
    ///
    func testAResumedRangeJoinedFromTheWrongOffsetIsDownloadedAgain() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let object = objectBytes(10_000)
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... .max)))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 4_000, total: 9_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))

        let joined = try files.stage(object.subdata(in: 1_000 ..< 5_000) + object.subdata(in: 4_000 ..< 10_000))
        let headers = ["Content-Range": "bytes 4000-9999/10000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: joined)))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: joined.path))
        let request = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1000-9223372036854775807")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        let range = object.subdata(in: 1_000 ..< 10_000)
        let whole = ["Content-Range": "bytes 1000-9999/10000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(3), downloaded(206, headers: whole, file: try files.stage(range))))
        let result = try await operation.value

        XCTAssertEqual(result.data, range)
    }

    /// A resumed range from an offset whose file holds more than the rest of the object isn't taken either.
    ///
    /// - Given: a download of `.from(1_000)` of a 10,000-byte object, paused on `ETag: "etag-1"` with resume data, and
    ///   resumed from it
    /// - When:
    ///    - the task from the resume data completes with 206, the same `ETag` and `bytes 5000-9999/10000`, its staged
    ///      file 9,500 bytes
    /// - Then:
    ///    - the file is deleted, and the third task is a new download of `bytes=1000-` with `If-Match: "etag-1"`
    ///
    func testAResumedRangeFromAnOffsetWhoseFileIsTooLongIsDownloadedAgain() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .from(1_000)))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        let long = try files.stage(objectBytes(9_500))
        let headers = ["Content-Range": "bytes 5000-9999/10000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: long)))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: long.path))
        let request = try XCTUnwrap(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1000-")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(harness.transport.resumedTags.last, operation.tag(3))
    }

    /// A paused task's own result, which it finished before the pause could cancel it, is taken only if its file holds
    /// exactly the range (T7); one that doesn't is deleted, and the download stays paused.
    ///
    /// - Given: two downloads of bytes 1,000 to 1,999, each paused on `ETag: "etag-1"` with resume data and resumed
    ///   from it, whose second task then finished without URLSession having reported its completion
    /// - When:
    ///    - each is paused, which keeps no resume data, and the completion comes: 206, the same `ETag` and
    ///      `bytes 1400-1999/9000`, with a staged file of 1,100 bytes for the first and 1,000 for the second; the first
    ///      is then resumed
    /// - Then:
    ///    - the first stays paused and its file is deleted, and its resume is a new download with `If-Match: "etag-1"`;
    ///      the second's value is its file's 1,000 bytes
    ///
    func testAResumedTaskThatFinishedBeforeItsPauseIsTakenOnlyIfItHoldsTheRange() async throws {
        for (size, holds) in [(1_100, false), (1_000, true)] {
            let harness = CoordinatorHarness(transport: FakeTransport(
                resumeData: { resumeData("attempt \($0.attempt)") },
                responseETag: { _ in "\"etag-1\"" }
            ))
            let client = try harness.makeClient()
            let files = try StagedFiles(for: self)
            let coordinator = client.coordinator()
            let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
            await coordinator.quiesce()
            operation.pause()
            await coordinator.quiesce()
            operation.resume()
            await coordinator.quiesce()
            harness.transport.finishWithoutReporting(operation.tag(2))
            operation.pause()
            await coordinator.quiesce()
            XCTAssertEqual(operation.state, .paused)

            let file = try files.stage(objectBytes(size))
            let headers = ["Content-Range": "bytes 1400-1999/9000", "ETag": "\"etag-1\""]
            harness.transport.emit(.completed(operation.tag(2), downloaded(206, headers: headers, file: file)))
            guard holds else {
                await coordinator.quiesce()
                await coordinator.blockingIO.flush()
                XCTAssertEqual(operation.state, .paused)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                operation.resume()
                await coordinator.quiesce()
                XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
                continue
            }
            let result = try await operation.value
            XCTAssertEqual(result.data, objectBytes(size))
        }
    }

    /// A resumed download without a range that S3 answers with the whole new version of a changed object takes it as
    /// its one restart: URLSession writes a 200 to a fresh file, so the file holds only that version.
    ///
    /// - Given: a download without a range that has received 500 bytes of 1,000, paused on `ETag: "etag-1"` with
    ///   resume data, and resumed from it
    /// - When:
    ///    - the task from the resume data completes with 200, `ETag: "etag-2"`, a length of 800 and 800 bytes staged
    /// - Then:
    ///    - the value is the 800 bytes, with `ETag: "etag-2"`; two tasks were made, and no download was presigned
    ///      after the resume
    ///
    func testAResumedDownloadThatS3AnswersWithTheWholeNewVersionTakesIt() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { resumeData("attempt \($0.attempt)") },
            responseETag: { _ in "\"etag-1\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 500, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        let headers = ["Content-Length": "800", "ETag": "\"etag-2\""]
        harness.transport.emit(.completed(operation.tag(2), downloaded(headers: headers, file: try files.stage(objectBytes(800)))))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.download).count, 1)
        guard operation.state == .completed else {
            return XCTFail("Expected the new version to complete the download, not \(operation.state)")
        }
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(800))
        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
    }

    /// A whole new version on resume after the download already started over for a changed object isn't taken: the
    /// object changed again, so the download falls back, and the `If-Match` download's 412 fails it.
    ///
    /// - Given: a download whose first pause kept no resume data, whose `If-Match` download got 412, so it started
    ///   over, and which was then paused on `ETag: "etag-2"` with resume data and resumed from it
    /// - When:
    ///    - the task from the resume data completes with 200, `ETag: "etag-3"` and the object staged; the new
    ///      download, with `If-Match: "etag-2"`, gets 412
    /// - Then:
    ///    - the 200's file is deleted, and the download fails with `.service` saying the object changed while it was
    ///      being downloaded
    ///
    func testAResumedWholeNewVersionAfterARestartStillFallsBack() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(
            resumeData: { $0.attempt >= 3 ? resumeData("attempt \($0.attempt)") : nil },
            responseETag: { "\"etag-\($0.attempt < 3 ? 1 : 2)\"" }
        ))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 3"))

        let changed = try files.stage(objectBytes(1_000))
        harness.transport.emit(.completed(operation.tag(4), downloaded(headers: ["Content-Length": "1000", "ETag": "\"etag-3\""], file: changed)))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.last?.download?.value(forHTTPHeaderField: "If-Match"), "\"etag-2\"")
        harness.transport.emit(.completed(operation.tag(5), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))

        do {
            _ = try await operation.value
            XCTFail("Expected the second change to fail the download")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "service",
                description: "The object changed while it was being downloaded. S3 returned HTTP 412 PreconditionFailed.",
                suggestion: "Start the download again.",
                statusCode: 412,
                s3ErrorCode: "PreconditionFailed"
            ))
        }
        await coordinator.blockingIO.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: changed.path))
    }

    /// A task made from resume data whose presigned URL has expired gets a new presign at once.
    ///
    /// - Given: a paused and resumed download, whose second task was made from resume data, on a transport whose
    ///   responses have `ETag: "etag-1"`
    /// - When:
    ///    - that task completes with S3's 403 `AccessDenied` "Request has expired", and the third attempt with the
    ///      object
    /// - Then:
    ///    - the third attempt was a new download, started without a backoff, and the download succeeds with its bytes
    ///
    func testAResumedTasksExpiredURLIsPresignedAgain() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired")
        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 403, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        XCTAssertNotNil(harness.transport.madeRequests.last?.download)
        XCTAssertEqual(harness.clock.deadlines, [])
        harness.transport.emit(.completed(operation.tag(3), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A resume that comes before the paused task's resume data does resumes from that data once it comes.
    ///
    /// - Given: a running download, on a transport whose tasks keep resume data and whose responses have `ETag:
    ///   "etag-1"`
    /// - When:
    ///    - it is paused and at once resumed
    /// - Then:
    ///    - its second task was made from the first's resume data, and it is in progress
    ///
    func testAResumeBeforeTheResumeDataArrivesUsesIt() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()

        operation.pause()
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// A pause while a task is made from resume data cancels that task for its resume data once made, so the next
    /// resume continues from what it gave.
    ///
    /// - Given: a download paused with resume data, on a transport whose tasks give resume data of their own attempt
    ///   and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is resumed and paused back to back, so its second task is made from the resume data while it is paused;
    ///      later it is resumed
    /// - Then:
    ///    - after the pause two tasks were made, the second cancelled for its resume data and not resumed, and the
    ///      download is paused; the resume makes the third task from the second's resume data
    ///
    func testAPauseWhileATaskIsMadeFromResumeDataKeepsItsBytes() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()

        operation.resume()
        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1)])
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2), operation.tag(3)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 2"))
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(3)])
    }

    /// A pause and a resume while a task is made from resume data run that task once made, with no other.
    ///
    /// - Given: a download paused with resume data, on a transport whose tasks give resume data of their own attempt
    ///   and whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is resumed, paused and resumed back to back
    /// - Then:
    ///    - two tasks were made and both resumed, the second made from the first's resume data, and the download is in
    ///      progress
    ///
    func testAPauseAndResumeWhileATaskIsMadeFromResumeDataRunsIt() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        operation.pause()
        await coordinator.quiesce()

        operation.resume()
        operation.pause()
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// A cancel while a pause waits for its resume data cancels the download, and nothing more starts; the resume
    /// data that comes late is discarded.
    ///
    /// - Given: a running download, on a transport whose tasks keep resume data and whose responses have `ETag:
    ///   "etag-1"`
    /// - When:
    ///    - it is paused and at once cancelled
    /// - Then:
    ///    - the value throws `.cancelled`, with a cancelled final snapshot; no second attempt was made, only a task
    ///      from the late resume data, tagged attempt 0, which was cancelled and never resumed
    ///
    func testACancelWhilePausingCancels() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()

        operation.pause()
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
        await coordinator.quiesce()

        XCTAssertEqual(operation.handle.snapshot.state, .cancelled)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(), operation.tag(0)])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(), operation.tag(0)])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])
    }

    /// A paused download that is cancelled or released discards the resume data its pause kept, and so does one whose
    /// pause result comes after its cancel: the transport makes a task from the data, tagged attempt 0, that is
    /// cancelled and never resumed, so URLSession deletes the bytes the data kept.
    ///
    /// - Given: downloads paused with resume data, and one whose pause waits for the transport's gate
    /// - When:
    ///    - the first is cancelled, the second's operation is released, and the third is cancelled before the gate
    ///      opens
    /// - Then:
    ///    - for each, the last task made is one of attempt 0, from its resume data, cancelled and never resumed
    ///
    func testACancelledOrReleasedPausedDownloadDiscardsItsResumeData() async throws {
        for ending in ["cancel", "release", "late"] {
            let gate = Gate()
            let harness = CoordinatorHarness(transport: FakeTransport(
                pauseGate: ending == "late" ? gate : nil,
                resumeData: { resumeData("attempt \($0.attempt)") },
                responseETag: { _ in "\"etag-1\"" }
            ))
            let client = try harness.makeClient()
            let coordinator = client.coordinator()
            var operation: S3Operation<S3DownloadDataResult>? = client.downloadData(path: .fromString("public/video.mp4"))
            await coordinator.quiesce()
            let discard = try XCTUnwrap(operation).tag(0)

            operation?.pause()
            switch ending {
            case "cancel":
                await coordinator.quiesce()
                operation?.cancel()
            case "release":
                await coordinator.quiesce()
                operation = nil
            default:
                operation?.cancel()
                await coordinator.barrier()
                await gate.open()
            }
            await coordinator.quiesce()

            XCTAssertEqual(harness.transport.madeTags.last, discard, ending)
            XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"), ending)
            XCTAssertTrue(harness.transport.cancelledTags.contains(discard), ending)
            XCTAssertFalse(harness.transport.resumedTags.contains(discard), ending)
            withExtendedLifetime(operation) {}
        }
    }

    /// A download paused while its path resolves sends nothing until it is resumed.
    ///
    /// - Given: a client whose identity ID provider waits for a gate
    /// - When:
    ///    - it downloads an identity path and pauses it at once, then the gate opens, and later it is resumed
    /// - Then:
    ///    - the pause shows at once; once the path has resolved the download stays paused, with no task made; after
    ///      the resume its first attempt runs
    ///
    func testADownloadPausedWhileItsPathResolvesWaitsForItsResume() async throws {
        let harness = CoordinatorHarness()
        let gate = Gate()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                await gate.wait()
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )
        let coordinator = client.coordinator()

        let operation = client.downloadData(path: .fromIdentityID { "private/\($0)/video.mp4" })
        operation.pause()
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .paused)
        await gate.open()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.transport.madeTags, [])
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1)])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1)])
        XCTAssertEqual(harness.transport.madeRequests.first?.download?.url?.path, "/private/identity-1/video.mp4")
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// A pause while the presign waits for the credentials provider makes no task of the URL it brings, and the resume
    /// presigns again.
    ///
    /// - Given: a client whose credentials provider waits for a gate
    /// - When:
    ///    - a download is paused while its presign waits, then the gate opens, and later the download is resumed
    /// - Then:
    ///    - it shows paused, and no task is made from the late URL; after the resume its second attempt is presigned,
    ///      with the provider asked again, and runs
    ///
    func testAPauseWhileThePresignWaitsMakesNoTaskUntilTheResume() async throws {
        let harness = CoordinatorHarness()
        let gate = Gate()
        let credentials = ScriptedCredentialsProvider(gate: gate)
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        let presigning = await waitUntil { credentials.calls == 1 }
        XCTAssertTrue(presigning)

        operation.pause()
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .paused)
        await gate.open()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        XCTAssertEqual(harness.transport.madeTags, [])
        operation.resume()
        await coordinator.quiesce()

        XCTAssertEqual(credentials.calls, 2)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(2)])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(2)])
        XCTAssertEqual(operation.state, .inProgress)
    }

    /// A pause while a retry waits holds the retry until the resume, which starts it at once, its failures counted
    /// from none again.
    ///
    /// - Given: a download whose first attempt got a 503, so its retry waits until 0.25 s, on a manual clock with a
    ///   jitter of one half
    /// - When:
    ///    - it is paused, the clock passes 0.25 s, and it is resumed; its second attempt gets a 503 too
    /// - Then:
    ///    - it shows paused, and no attempt starts as the clock passes; the resume starts the second attempt at once,
    ///      and after its 503 the download waits 0.25 s, the first backoff, not the second one's 0.5 s
    ///
    func testAPauseWhileARetryWaitsHoldsItUntilTheResume() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.completed(operation.tag(1), .success(TaskResponse(statusCode: 503, file: try files.stage(Data())))))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed)

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        harness.clock.advance(to: seconds(0.25))
        let ticked = await waitFor { await coordinator.tickCount == 1 }
        XCTAssertTrue(ticked)
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1)])
        XCTAssertEqual(operation.state, .paused)
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 503, file: try files.stage(Data())))))
        await coordinator.quiesce()

        // From 0.25 s, the first backoff of 0.25 s; without the new count it would be 0.5 s, to 0.75 s.
        let deadline = await coordinator.wakeDeadline
        XCTAssertEqual(deadline, seconds(0.5))
        XCTAssertEqual(operation.state, .waiting)
    }

    /// A pause that comes after the task finished, before its completion was applied, is a no-op (T7): the download
    /// takes the result, and downloads nothing again.
    ///
    /// - Given: a running download, on a transport whose cancels for resume data wait for a gate
    /// - When:
    ///    - it is paused, and its task's completion with the object comes while the cancel waits
    /// - Then:
    ///    - the value is the object's bytes, without the gate opening; the download completed, and no other task was
    ///      made
    ///
    func testAPauseAfterTheTaskFinishedIsANoOp() async throws {
        let gate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(pauseGate: gate, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()

        operation.pause()
        let headers = ["Content-Length": "10", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(), downloaded(headers: headers, file: try files.stage(objectBytes(10)))))
        let result = try await operation.value
        await gate.open()
        await coordinator.quiesce()

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(operation.state, .completed)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
    }

    /// A pause whose task had finished takes the result when the completion comes after the pause kept no resume data,
    /// and a paused task's error doesn't end the pause.
    ///
    /// - Given: two running downloads whose tasks have finished, without URLSession having reported their completions
    /// - When:
    ///    - both are paused, which keeps no resume data; then the first one's completion with the object comes, and
    ///      the second one's with a 503
    /// - Then:
    ///    - both showed paused; the first's value is the object's bytes, and the second is still paused, its staged
    ///      body deleted; no other task was made
    ///
    func testAPausedDownloadTakesTheResultOfATaskThatHadFinished() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let finished = client.downloadData(path: .fromString("public/video.mp4"))
        let failed = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        for operation in [finished, failed] {
            harness.transport.finishWithoutReporting(operation.tag())
            operation.pause()
        }
        await coordinator.quiesce()
        XCTAssertEqual([finished.state, failed.state], [.paused, .paused])

        harness.transport.emit(.completed(finished.tag(), downloaded(file: try files.stage(objectBytes(10)))))
        harness.transport.emit(.completed(failed.tag(), .success(TaskResponse(statusCode: 503, file: try files.stage(Data())))))
        let result = try await finished.value
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(failed.state, .paused)
        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(Set(harness.transport.madeTags), [finished.tag(), failed.tag()])
    }

    /// A pause and a resume around a task that had already finished take its result (T7): the download doesn't fetch
    /// the object again, and the attempt the resume started is cancelled.
    ///
    /// - Given: a running download whose task finished without URLSession having reported its completion, on a
    ///   transport whose responses have `ETag: "etag-1"`
    /// - When:
    ///    - it is paused and resumed, which keeps no resume data and starts a second attempt; then the first task's
    ///      completion comes with the object
    /// - Then:
    ///    - the value is the first task's bytes; the second attempt's task was cancelled, and no third was made
    ///
    func testAPauseAndResumeAroundAFinishedTaskTakeItsResult() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.tag())

        operation.pause()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        let headers = ["Content-Length": "10", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(1), downloaded(headers: headers, file: try files.stage(objectBytes(10)))))
        await coordinator.quiesce()
        guard operation.state == .completed else {
            return XCTFail("Expected the finished task's result to complete the download, not \(operation.state)")
        }
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
        XCTAssertTrue(harness.transport.cancelledTags.contains(operation.tag(2)))
    }

    /// A pause while the staged file is read changes nothing, since reading is the download's last step (T7).
    ///
    /// - Given: a download whose task completed, and whose read waits for the held blocking-I/O queue
    /// - When:
    ///    - it is paused, and then the queue is let go
    /// - Then:
    ///    - it stays in progress, and completes with the file's bytes
    ///
    func testAPauseWhileReadingIsIgnored() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(10)))))

        operation.pause()
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .inProgress)
        held.signal()
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(operation.state, .completed)
    }

    // MARK: - Helpers

    /// Moves the clock to `deadline` once the wake task sleeps until it, with nothing made meanwhile, then waits for
    /// `tag`'s task to be resumed.
    private func advance(
        _ harness: CoordinatorHarness,
        to deadline: UInt64,
        untilResumed tag: TaskTag,
        on coordinator: TransferCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let armed = await waitUntil { harness.clock.deadlines == [deadline] }
        XCTAssertTrue(armed, "The wake should sleep until \(deadline): \(harness.clock.deadlines)", file: file, line: line)
        XCTAssertFalse(harness.transport.madeTags.contains(tag), "Attempt \(tag.attempt) started early", file: file, line: line)
        harness.clock.advance(to: deadline)
        let retried = await waitUntil { harness.transport.resumedTags.contains(tag) }
        XCTAssertTrue(retried, "Attempt \(tag.attempt) should start", file: file, line: line)
        await coordinator.quiesce()
    }
}
