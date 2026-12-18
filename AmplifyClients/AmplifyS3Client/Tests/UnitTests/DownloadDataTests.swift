//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// `downloadData` on a fake transport and a manual clock: the request it sends, its value and progress, how its
/// errors map and are retried, cancellation, and the staged files it leaves behind, which are none.
final class DownloadDataTests: XCTestCase {

    // MARK: - The request

    /// A download presigns a GET of its key on the bucket's host, and asks for its range.
    ///
    /// - Given: a client for `my-app-bucket` in `us-east-1` with static credentials
    /// - When:
    ///    - it downloads bytes 100 to 199 of `public/photo.jpg`
    /// - Then:
    ///    - one task was made and resumed: a GET of a URL for the key on the bucket's regional host, presigned for
    ///      GetObject, with the `Bucket` and `Key` query items its presign adds, signed with the client's access key and
    ///      valid for 50 minutes, with `response-content-encoding=identity`, so the body is never decoded; with
    ///      `Range: bytes=100-199` and no `If-Match`
    ///
    func testADownloadPresignsAGetOfItsKeyWithItsRange() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()

        let operation = client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bytesRange: .closed(100 ... 199)))
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])
        let request = try XCTUnwrap(harness.transport.madeRequests.first?.download)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=100-199")
        XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
        let components = try XCTUnwrap(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(components.percentEncodedPath, "/public/photo.jpg")
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        // A PutObject presign adds neither.
        XCTAssertEqual(query["Bucket"], "my-app-bucket")
        XCTAssertEqual(query["Key"], "public/photo.jpg")
        XCTAssertEqual(query["X-Amz-Expires"], "3000")
        XCTAssertEqual(query["response-content-encoding"], "identity")
        XCTAssertEqual(query["X-Amz-Credential"]?.hasPrefix("AKIDEXAMPLE/"), true)
        XCTAssertNotNil(query["X-Amz-Signature"])
    }

    /// Without a range a download asks for the whole object, and whether it is accelerated comes from its options,
    /// else from the client.
    ///
    /// - Given: a client without acceleration and one with it, on the same bucket
    /// - When:
    ///    - the first downloads with the option unset, then set to `true`; the second downloads with it unset, then set
    ///      to `false`, none of them with a range
    /// - Then:
    ///    - no request has a `Range` header, each URL signs `response-content-encoding=identity`, and their hosts are
    ///      the regional one, the accelerate one, the accelerate one and the regional one
    ///
    func testAccelerationComesFromTheOptionsElseTheClient() async throws {
        let harness = CoordinatorHarness()
        let plain = try harness.makeClient()
        let accelerated = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: harness.dependencies
        )
        let downloads: [(AmplifyS3Client, Bool?)] = [(plain, nil), (plain, true), (accelerated, nil), (accelerated, false)]
        // Held, since a download whose operation is released is cancelled.
        var operations: [S3Operation<S3DownloadDataResult>] = []

        for (client, accelerate) in downloads {
            operations.append(client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(useAccelerateEndpoint: accelerate)))
            await client.coordinator().quiesce()
        }

        let requests = harness.transport.madeRequests.compactMap(\.download)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Range") }, [nil, nil, nil, nil])
        let encodings = requests.map { request in
            request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?
                .first { $0.name == "response-content-encoding" }?.value
        }
        XCTAssertEqual(encodings, ["identity", "identity", "identity", "identity"])
        XCTAssertEqual(requests.map { $0.url?.host }, [
            "my-app-bucket.s3.us-east-1.amazonaws.com",
            "my-app-bucket.s3-accelerate.amazonaws.com",
            "my-app-bucket.s3-accelerate.amazonaws.com",
            "my-app-bucket.s3.us-east-1.amazonaws.com"
        ])
        withExtendedLifetime(operations) {}
    }

    /// A download from a bucket its options name is presigned for that bucket's host, and runs on that bucket's
    /// coordinator.
    ///
    /// - Given: a client whose `buckets` has "archive", `my-archive` in `ap-south-1`
    /// - When:
    ///    - it downloads from `fromBucketInfo` `my-other-bucket` in `us-west-2`, and from `fromOutputs` "archive"
    /// - Then:
    ///    - their requests are for `my-other-bucket.s3.us-west-2.amazonaws.com` and
    ///      `my-archive.s3.ap-south-1.amazonaws.com`, and each transfer is on its own bucket's coordinator, of the two
    ///      built
    ///
    func testADownloadFromAnotherBucketRunsOnItsCoordinatorWithItsHost() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(
                region: "us-east-1",
                bucket: "my-app-bucket",
                buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "ap-south-1")]
            ),
            dependencies: harness.dependencies
        )
        let other = S3BucketInfo(bucketName: "my-other-bucket", region: "us-west-2")
        let fromInfo = client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bucket: .fromBucketInfo(other)))
        let fromOutputs = client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bucket: .fromOutputs(name: "archive")))
        let scopes = [TransferScope(bucket: "my-other-bucket", region: "us-west-2"), TransferScope(bucket: "my-archive", region: "ap-south-1")]
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for scope in scopes {
            await client.coordinator(for: scope).quiesce()
        }

        let requests = Dictionary(uniqueKeysWithValues: zip(harness.transport.madeTags, harness.transport.madeRequests))
        XCTAssertEqual(requests[fromInfo.tag()]?.download?.url?.host, "my-other-bucket.s3.us-west-2.amazonaws.com")
        XCTAssertEqual(requests[fromOutputs.tag()]?.download?.url?.host, "my-archive.s3.ap-south-1.amazonaws.com")
        for scope in scopes {
            let count = await client.coordinator(for: scope).transferCount
            XCTAssertEqual(count, 1, "\(scope)")
        }
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
    }

    /// A download runs on the coordinator of its client's `cacheIdentifier`, apart from a client of the same bucket
    /// with none.
    ///
    /// - Given: two clients of `my-app-bucket` on one registry, one with the `cacheIdentifier` "user-a" and one with
    ///   none
    /// - When:
    ///    - each downloads an object
    /// - Then:
    ///    - the registry has a coordinator for the bucket's shared scope and one for its "user-a" scope, and each
    ///      holds only its own client's download
    ///
    func testEachCacheIdentifierRunsOnItsOwnCoordinator() async throws {
        let harness = CoordinatorHarness()
        let shared = try harness.makeClient()
        let user = try AmplifyS3Client.test(options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"), dependencies: harness.dependencies)
        let userScope = TransferScope(bucket: "my-app-bucket", region: "us-east-1", cacheIdentifier: "user-a")

        let sharedDownload = shared.downloadData(path: .fromString("public/photo.jpg"))
        let userDownload = user.downloadData(path: .fromString("private/user-a/photo.jpg"))

        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for (scope, operation) in [(TransferScope.test, sharedDownload), (userScope, userDownload)] {
            let coordinator = try XCTUnwrap(harness.registry.state(of: scope)?.coordinator, "\(scope)")
            await coordinator.quiesce()
            let held = await Set(coordinator.transfers.keys)
            XCTAssertEqual(held, [TransferID(operation.transferID)], "\(scope)")
        }
    }

    // MARK: - The value

    /// A download's value is the staged bytes and the object its response headers describe, and its staged file is
    /// deleted.
    ///
    /// - Given: a running download of `public/photo.jpg`
    /// - When:
    ///    - its task completes with 200, the headers S3 sends with an object, and a staged file of 100 bytes
    /// - Then:
    ///    - the value has the file's bytes, and an item with the key, the size, the date, the ETag with its quotes, the
    ///      content type, the metadata without its prefix and the version ID; the final snapshot is 100 of 100 bytes,
    ///      completed; and the staged file is gone
    ///
    func testADownloadReturnsTheStagedBytesAndTheObjectFromItsHeaders() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let bytes = objectBytes(100)
        let file = try files.stage(bytes)
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), downloaded(headers: [
            "Content-Length": "100",
            "Content-Type": "image/jpeg",
            "Etag": "\"etag-1\"",
            "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT",
            "x-amz-version-id": "version-1",
            "x-amz-meta-camera": "X100",
            "x-amz-meta-color": "blue",
            "x-amz-request-id": "REQUEST1"
        ], file: file)))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes)
        XCTAssertEqual(result.item, S3Item(
            path: "public/photo.jpg",
            size: 100,
            lastModified: ISO8601DateFormatter().date(from: "2026-10-21T07:28:00Z"),
            eTag: "\"etag-1\"",
            contentType: "image/jpeg",
            metadata: ["camera": "X100", "color": "blue"],
            versionID: "version-1"
        ))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
        XCTAssertEqual(files.remaining, [])
    }

    /// A ranged download's value is the range's bytes, and its item has the whole object's size.
    ///
    /// - Given: a running download of bytes 100 to 199 of a 5,000-byte object
    /// - When:
    ///    - its task completes with 206, `Content-Range: bytes 100-199/5000`, and a staged file of the range's 100 bytes
    /// - Then:
    ///    - the value has those bytes and the item's size is 5,000; the final snapshot is 100 of 100 bytes, completed
    ///
    func testARangedDownloadsItemHasTheWholeObjectsSize() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let bytes = objectBytes(200).suffix(100)
        let operation = client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bytesRange: .closed(100 ... 199)))
        await client.coordinator().quiesce()

        let headers = ["Content-Length": "100", "Content-Range": "bytes 100-199/5000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(), downloaded(206, headers: headers, file: try files.stage(Data(bytes)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, Data(bytes))
        XCTAssertEqual(result.item.size, 5_000)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A new download of a range is taken only if its response holds the range: one from an endpoint that ignores
    /// `Range` and sends the whole object with a 200 fails with `.service`, and isn't retried; a 200 is the range when
    /// the range starts at byte 0 and reaches the object's end.
    ///
    /// - Given: downloads of bytes 1,000 to 1,999, and of bytes from 0 to the largest offset
    /// - When:
    ///    - each one's task completes with 200, a length of 9,000 and the whole object staged
    /// - Then:
    ///    - the first throws `.service` saying the response isn't the range asked for, with status 200, after one task,
    ///      and its staged file is deleted; the second's value is the whole object
    ///
    func testARangedDownloadIsTakenOnlyIfItsResponseHoldsTheRange() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let object = objectBytes(9_000)
        let ignored = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        let whole = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(0 ... .max)))
        await coordinator.quiesce()

        let headers = ["Content-Length": "9000", "ETag": "\"etag-1\""]
        let ignoredFile = try files.stage(object)
        harness.transport.emit(.completed(ignored.tag(), downloaded(headers: headers, file: ignoredFile)))
        harness.transport.emit(.completed(whole.tag(), downloaded(headers: headers, file: try files.stage(object))))
        await coordinator.quiesce()

        guard ignored.state == .failed else {
            return XCTFail("Expected the whole object to fail the ranged download, not \(ignored.state)")
        }
        do {
            _ = try await ignored.value
            XCTFail("Expected the whole object to fail the ranged download")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "service",
                description: "The response is not the byte range asked for. S3 returned HTTP 200.",
                suggestion: "Check the endpoint and any HTTP interceptors set in configureClient: S3 answers a range with its "
                    + "bytes.",
                statusCode: 200
            ))
        }
        let result = try await whole.value
        XCTAssertEqual(result.data, object)
        XCTAssertEqual(harness.transport.madeTags.filter { $0.transfer == ignored.tag().transfer }, [ignored.tag()])
        await coordinator.blockingIO.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ignoredFile.path))
    }

    // MARK: - Progress

    /// A ranged download's progress counts out of the range's size, whatever total URLSession reports.
    ///
    /// - Given: a download of bytes 1,000 to 1,999
    /// - When:
    ///    - its task starts and reports 400 bytes of 9,000, and then completes with the range
    /// - Then:
    ///    - the snapshots are 0 of 1,000 and 400 of 1,000 in progress, and 1,000 of 1,000 completed
    ///
    func testARangedDownloadsTotalIsTheRangesSize() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()

        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .closed(1_000 ... 1_999)))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 9_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 400, totalBytes: 1_000, state: .inProgress))
        let headers = ["Content-Range": "bytes 1000-1999/9000"]
        harness.transport.emit(.completed(operation.tag(), downloaded(206, headers: headers, file: try files.stage(objectBytes(1_000)))))
        _ = try await operation.value

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// A closed range that runs past the object's end counts out of the bytes S3 sends for it, once a new download's
    /// response gives them, so its progress reaches the end.
    ///
    /// - Given: downloads of bytes 0 to 1,048,575 of a 204,800-byte object, and of bytes from 1,000 to the largest
    ///   offset of a 10,000,000-byte one
    /// - When:
    ///    - their tasks report 100,000 bytes of 204,800, and 5,000,000 of 9,999,000, the bytes S3 sends for each
    /// - Then:
    ///    - the snapshots, of the ranges' sizes before, are then 100,000 of 204,800 and 5,000,000 of 9,999,000
    ///
    func testAClosedRangePastTheObjectsEndCountsOutOfWhatS3Sends() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let ranges: [(S3ByteRange, Int64, Int64, Int64)] = [
            (.closed(0 ... 1_048_575), 1_048_576, 100_000, 204_800),
            (.closed(1_000 ... .max), .max - 999, 5_000_000, 9_999_000)
        ]

        for (range, size, bytes, sent) in ranges {
            let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: range))
            await coordinator.quiesce()
            XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: size, state: .inProgress))
            harness.transport.emit(.progress(operation.tag(), bytes: bytes, total: sent))
            await coordinator.quiesce()

            XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: bytes, totalBytes: sent, state: .inProgress))
            operation.cancel()
        }
    }

    /// A download from an offset asks for the rest of the object, and counts out of the size S3 sends for that rest.
    ///
    /// - Given: a download of `.from(4_000)`
    /// - When:
    ///    - its task starts, reports 1,000 bytes of 6,000, and completes with 206, a `Content-Range` of
    ///      `bytes 4000-9999/10000` and the rest's 6,000 bytes staged
    /// - Then:
    ///    - its request asks for `bytes=4000-`; the snapshots are 0 of an unknown total in progress, 1,000 of 6,000,
    ///      and 6,000 of 6,000 completed; the value has the 6,000 bytes, and the item the whole object's size
    ///
    func testADownloadFromAnOffsetAsksForTheRestAndCountsOutOfItsSize() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"), options: S3DownloadDataOptions(bytesRange: .from(4_000)))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeRequests.first?.download?.value(forHTTPHeaderField: "Range"), "bytes=4000-")
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .inProgress))

        harness.transport.emit(.progress(operation.tag(), bytes: 1_000, total: 6_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 6_000, state: .inProgress))
        let bytes = Data(objectBytes(10_000).suffix(6_000))
        let headers = ["Content-Length": "6000", "Content-Range": "bytes 4000-9999/10000", "ETag": "\"etag-1\""]
        harness.transport.emit(.completed(operation.tag(), downloaded(206, headers: headers, file: try files.stage(bytes))))
        let result = try await operation.value

        XCTAssertEqual(result.data, bytes)
        XCTAssertEqual(result.item.size, 10_000)
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 6_000, totalBytes: 6_000, state: .completed))
    }

    /// A download without a range counts out of the size URLSession reports from `Content-Length`, unknown until then.
    ///
    /// - Given: a download without a range
    /// - When:
    ///    - its task starts, then reports 300 bytes of 1,000, and completes with 1,000 bytes
    /// - Then:
    ///    - the snapshots are 0 of an unknown total in progress, 300 of 1,000, and 1,000 of 1,000 completed
    ///
    func testADownloadsTotalIsItsContentLength() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .inProgress))

        harness.transport.emit(.progress(operation.tag(), bytes: 300, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 300, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.completed(operation.tag(), downloaded(headers: ["Content-Length": "1000"], file: try files.stage(objectBytes(1_000)))))
        _ = try await operation.value

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// Progress never goes back, even when a download starts over (T9).
    ///
    /// - Given: a download whose task has reported 600 bytes of 1,000, and a transport that keeps no resume data
    /// - When:
    ///    - it is paused and resumed, so its second attempt starts from the first byte, and reports 100, then 800 bytes
    /// - Then:
    ///    - the snapshots show 600 bytes paused, 600 in progress after the 100, and then 800
    ///
    func testProgressNeverDecreases() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 600, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 600, totalBytes: 1_000, state: .paused))
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(2), bytes: 100, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 600, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.progress(operation.tag(2), bytes: 800, total: 1_000))
        await coordinator.quiesce()

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 800, totalBytes: 1_000, state: .inProgress))
    }

    /// Once a download has started over for a smaller version of its object, its total is the bytes counted, which
    /// never go back (T9), so no snapshot counts more bytes than its total.
    ///
    /// - Given: a download without a range that has received 900 bytes of 1,000, paused without resume data on
    ///   `ETag: "etag-1"`
    /// - When:
    ///    - it is resumed, its `If-Match` download gets 412, and the download that follows reports 50 bytes of 100,
    ///      then completes with the new version's 100 bytes
    /// - Then:
    ///    - the snapshots are 900 of 900 in progress, then 900 of 900 completed, and the value has the 100 bytes
    ///
    func testAfterRestartingForASmallerObjectTheTotalIsTheBytesCounted() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(1), bytes: 900, total: 1_000))
        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")

        harness.transport.emit(.completed(operation.tag(2), .success(TaskResponse(statusCode: 412, body: xml, file: try files.stage(xml)))))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(3), bytes: 50, total: 100))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 900, totalBytes: 900, state: .inProgress))
        let headers = ["Content-Length": "100", "ETag": "\"etag-2\""]
        harness.transport.emit(.completed(operation.tag(3), downloaded(headers: headers, file: try files.stage(objectBytes(100)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(100))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 900, totalBytes: 900, state: .completed))
    }

    // MARK: - Validation and resolution

    /// A bucket that is not valid fails the operation before it returns, without a coordinator.
    ///
    /// - Given: a client with no `buckets` entries
    /// - When:
    ///    - it downloads from `S3Bucket.fromOutputs(name: "photos")`
    /// - Then:
    ///    - the operation is already failed, its value throws `.validation` naming the missing bucket, no coordinator was
    ///      built, and no task was made
    ///
    func testABucketThatIsNotValidFailsTheOperationAtOnce() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()

        let operation = client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bucket: .fromOutputs(name: "photos")))

        XCTAssertEqual(operation.state, .failed)
        do {
            _ = try await operation.value
            XCTFail("Expected the download to fail")
        } catch {
            assertValidation(
                error,
                "No bucket named \"photos\" is in AmplifyS3ClientConfiguration.buckets.",
                suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
            )
        }
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A range, a path and an identity path that are not valid fail through the transfer, and nothing is sent.
    ///
    /// - Given: a client without an identity ID provider
    /// - When:
    ///    - it downloads bytes -1 to 10, an empty path, a path that starts with "/", and an identity path
    /// - Then:
    ///    - each went to the bucket's coordinator and failed there: `.validation` for the range, naming its start,
    ///      `.validation` for the two paths, and `.configuration` for the missing provider; no task was made
    ///
    func testARangeOrPathThatIsNotValidFailsThroughTheTransfer() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let operations = [
            client.downloadData(path: .fromString("public/photo.jpg"), options: S3DownloadDataOptions(bytesRange: .closed(-1 ... 10))),
            client.downloadData(path: .fromString("")),
            client.downloadData(path: .fromString("/public/photo.jpg")),
            client.downloadData(path: .fromIdentityID { "private/\($0)/photo.jpg" })
        ]
        XCTAssertEqual(harness.registry.coordinatorCount, 1)
        let expected = [
            ExpectedS3Error(
                caseName: "validation",
                description: "bytesRange starts at byte -1; it must start at byte 0 or later.",
                suggestion: "Pass offsets that count from 0, such as .closed(0...1_023) for the first KiB, or .from(1_024) for "
                    + "the rest of the object after it."
            ),
            ExpectedS3Error(caseName: "validation", description: "The path is empty.", suggestion: "Pass the object's key, such as \"public/photo.jpg\"."),
            ExpectedS3Error(
                caseName: "validation",
                description: "The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the key, "
                    + "remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            ),
            ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            )
        ]

        for (operation, error) in zip(operations, expected) {
            do {
                _ = try await operation.value
                XCTFail("Expected \(error.description)")
            } catch let thrown {
                assertS3Error(thrown, error)
            }
            XCTAssertEqual(operation.state, .failed)
        }
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// The range is checked before the path resolves, so a range that isn't valid never calls the identity ID provider.
    ///
    /// - Given: a client whose identity ID provider counts its calls
    /// - When:
    ///    - it downloads `.closed(-1...10)` of an identity path, and `.from(-1)`
    /// - Then:
    ///    - each value throws the range's `.validation`, naming its start, the provider was never called, and no task
    ///      was made
    ///
    func testARangeThatIsNotValidFailsBeforeThePathResolves() async throws {
        let harness = CoordinatorHarness()
        let calls = Locked(0)
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                calls.update { $0 += 1 }
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )


        for range in [S3ByteRange.closed(-1 ... 10), .from(-1)] {
            let operation = client.downloadData(path: .fromIdentityID { "private/\($0)/photo.jpg" }, options: S3DownloadDataOptions(bytesRange: range))
            do {
                _ = try await operation.value
                XCTFail("Expected \(range) to fail the download")
            } catch {
                assertValidation(
                    error,
                    "bytesRange starts at byte -1; it must start at byte 0 or later.",
                    suggestion: "Pass offsets that count from 0, such as .closed(0...1_023) for the first KiB, or .from(1_024) "
                        + "for the rest of the object after it."
                )
            }
        }
        await client.coordinator().quiesce()
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// An identity path is resolved once, with the identity ID provider, however many attempts the download makes.
    ///
    /// - Given: a client whose identity ID provider counts its calls
    /// - When:
    ///    - it downloads `private/<identity ID>/photo.jpg`, and the download is paused and resumed, so it presigns a
    ///      second attempt
    /// - Then:
    ///    - both attempts' URLs have the key with the identity ID, and the provider was called once
    ///
    func testAnIdentityPathIsResolvedOnce() async throws {
        let harness = CoordinatorHarness()
        let calls = Locked(0)
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                calls.update { $0 += 1 }
                return "identity-1"
            }),
            dependencies: harness.dependencies
        )
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromIdentityID { "private/\($0)/photo.jpg" })
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        let paths = harness.transport.madeRequests.compactMap { $0.download?.url?.path }
        XCTAssertEqual(paths, ["/private/identity-1/photo.jpg", "/private/identity-1/photo.jpg"])
        XCTAssertEqual(calls.value, 1)
        withExtendedLifetime(operation) {}
    }

    /// A presign whose credentials provider fails fails the download with `.credentials`, and nothing is sent.
    ///
    /// - Given: a client whose credentials provider throws
    /// - When:
    ///    - it downloads an object
    /// - Then:
    ///    - the value throws `.credentials`, with the provider's error underneath, and no task was made
    ///
    func testAFailedPresignFailsTheDownloadWithCredentials() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )

        let operation = client.downloadData(path: .fromString("public/photo.jpg"))

        do {
            _ = try await operation.value
            XCTFail("Expected the presign to fail")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "credentials")
            XCTAssertTrue((error as? S3Error)?.underlyingError is FixtureError, "\(error)")
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.state, .failed)
    }

    /// A presign whose credentials provider fails for a reason that may pass is retried after a backoff, counted.
    ///
    /// - Given: a client whose credentials provider throws `CredentialsError.unknown` once, then succeeds, on a manual
    ///   clock with a jitter of one half
    /// - When:
    ///    - it downloads an object
    /// - Then:
    ///    - no task is made and the download waits until 0.25 s, the first backoff; then it presigns again, its task
    ///      completes with the object, and the provider was asked twice
    ///
    func testAPresignWhoseCredentialsFailForAPassingReasonIsRetried() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider([CredentialsError.unknown("The refresh failed.", "Retry later.")])
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let files = try StagedFiles(for: self)
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        guard armed else {
            return XCTFail("The retry should wait until 0.25 s: \(harness.clock.deadlines), \(operation.state)")
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.state, .waiting)

        harness.clock.advance(to: seconds(0.25))
        let resumed = await waitUntil { harness.transport.resumedTags == [operation.tag(2)] }
        XCTAssertTrue(resumed, "\(harness.transport.resumedTags)")
        harness.transport.emit(.completed(operation.tag(2), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(credentials.calls, 2)
    }

    /// A presign whose credentials provider keeps failing for a reason that may pass fails after its retries, and one
    /// whose provider says the session expired fails at once.
    ///
    /// - Given: clients whose credentials providers throw `CredentialsError.unknown`, and `.sessionExpired`, on every
    ///   call, on manual clocks with a jitter of one half
    /// - When:
    ///    - each downloads an object, and the first's clock moves on to each backoff's end
    /// - Then:
    ///    - the first waits 0.25 s, 0.5 s and 1 s, and after its fourth presign fails with `.credentials`, the
    ///      provider's error underneath; the second fails so after its first presign, with no backoff; neither made a
    ///      task
    ///
    func testAPresignWhoseCredentialsKeepFailingFailsAfterItsRetriesOrAtOnce() async throws {
        let cases: [(CredentialsError, [TimeInterval])] = [
            (.unknown("The refresh failed.", "Retry later."), [0.25, 0.5, 1]),
            (.sessionExpired("The session expired.", "Sign in again."), [])
        ]
        for (failure, backoffs) in cases {
            let harness = CoordinatorHarness()
            let credentials = ScriptedCredentialsProvider(Array(repeating: failure, count: backoffs.count + 1))
            let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
            let operation = client.downloadData(path: .fromString("public/photo.jpg"))
            var now: UInt64 = 0
            for backoff in backoffs {
                now += seconds(backoff)
                let armed = await waitUntil { harness.clock.deadlines == [now] }
                guard armed else {
                    XCTFail("The retry should wait until \(now): \(harness.clock.deadlines)")
                    break
                }
                harness.clock.advance(to: now)
            }

            do {
                _ = try await operation.value
                XCTFail("Expected the presign to fail")
            } catch {
                XCTAssertEqual((error as? S3Error)?.caseName, "credentials")
                XCTAssertTrue((error as? S3Error)?.underlyingError is CredentialsError, "\(error)")
            }
            XCTAssertEqual(credentials.calls, backoffs.count + 1)
            XCTAssertEqual(harness.transport.madeTags, [])
            XCTAssertEqual(harness.clock.deadlines, [])
        }
    }

    // MARK: - Errors and retries

    /// S3's error responses map to `S3Error`, at once for those a retry wouldn't change, and their staged bodies are
    /// deleted.
    ///
    /// - Given: four downloads
    /// - When:
    ///    - their tasks complete with 403 `AccessDenied`, 404 `NoSuchKey`, a 404 without a body, and a 400 without one,
    ///      each with its staged body
    /// - Then:
    ///    - each fails after its first attempt: `.accessDenied`, `.notFound` naming the object, `.notFound` naming the
    ///      object or its bucket, and `.service`, with S3's status and code; no staged file is left
    ///
    func testErrorResponsesMapToS3ErrorsWithoutARetry() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let responses: [(Int, Data?, ExpectedS3Error)] = [
            (403, S3Responses.errorXML(code: "AccessDenied", message: "Access Denied"), ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
                suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
                    + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
                    + "list the bucket.",
                statusCode: 403,
                s3ErrorCode: "AccessDenied"
            )),
            (404, S3Responses.errorXML(code: "NoSuchKey", message: "The specified key does not exist."), ExpectedS3Error(
                caseName: "notFound",
                description: "The object does not exist. S3 returned HTTP 404 NoSuchKey.",
                suggestion: "Check the path, and that the object was uploaded to this bucket.",
                statusCode: 404,
                s3ErrorCode: "NoSuchKey"
            )),
            (404, nil, ExpectedS3Error(
                caseName: "notFound",
                description: "The object or its bucket does not exist. S3 returned HTTP 404 with no error code.",
                suggestion: "Check the path, and the bucket's name and region.",
                statusCode: 404
            )),
            (400, nil, ExpectedS3Error(
                caseName: "service",
                description: "S3 refused the request. S3 returned HTTP 400 with no error code.",
                suggestion: "S3 sent no error code (a HEAD response never has one); a 400 without one usually means expired "
                    + "or invalid credentials, a request signed for another region, or an object encrypted with a "
                    + "customer-provided key (SSE-C), which AmplifyS3Client can't read. Check the credentials provider, "
                    + "the device clock, the bucket's region and the object's encryption.",
                statusCode: 400
            ))
        ]

        for (status, body, expected) in responses {
            let operation = client.downloadData(path: .fromString("public/photo.jpg"))
            await coordinator.quiesce()
            let file = try files.stage(body ?? Data())
            let response = TaskResponse(statusCode: status, headers: ["x-amz-request-id": "REQUEST1"], body: body, file: file)
            harness.transport.emit(.completed(operation.tag(), .success(response)))
            await coordinator.quiesce()
            // Checked before awaiting the value, which a retry would hold back for good on the manual clock.
            XCTAssertEqual(harness.transport.madeTags.last, operation.tag(), "HTTP \(status) should not be retried")
            let deadline = await coordinator.wakeDeadline
            XCTAssertNil(deadline, "HTTP \(status) should not wait to retry")
            guard operation.state == .failed else {
                XCTFail("Expected HTTP \(status) to fail the download at once, not \(operation.state)")
                continue
            }
            do {
                _ = try await operation.value
                XCTFail("Expected HTTP \(status) to fail the download")
            } catch {
                assertS3Error(error, expected)
            }
        }
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A download that URLSession can't write to the device's storage fails at once with `.localFile`, and isn't
    /// retried, since a retry would fail the same way.
    ///
    /// - Given: two downloads, on a manual clock
    /// - When:
    ///    - the first one's task fails with `NSURLErrorCannotWriteToFile`, and the second's with POSIX `ENOSPC`
    /// - Then:
    ///    - the first throws `.localFile` saying the downloaded data could not be written, the second `.localFile`
    ///      saying the device has no free storage left, each with its error underneath; each made one task, and no
    ///      retry waits
    ///
    func testAFileWriteFailureFailsWithLocalFileWithoutARetry() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let cases: [(Error, ExpectedS3Error)] = [
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotWriteToFile), ExpectedS3Error(
                caseName: "localFile",
                description: "The downloaded data could not be written to the device's storage.",
                suggestion: "Check that the device has free storage, then start the download again."
            )),
            (POSIXError(.ENOSPC), ExpectedS3Error(
                caseName: "localFile",
                description: "The device has no free storage left.",
                suggestion: "Free some storage on the device, then start the transfer again."
            ))
        ]

        for (failure, expected) in cases {
            let operation = client.downloadData(path: .fromString("public/video.mp4"))
            await coordinator.quiesce()
            harness.transport.emit(.completed(operation.tag(), .failure(failure)))
            await coordinator.quiesce()
            XCTAssertEqual(harness.transport.madeTags.filter { $0.transfer == operation.tag().transfer }, [operation.tag()])
            XCTAssertEqual(harness.clock.deadlines, [])
            guard operation.state == .failed else {
                XCTFail("Expected \((failure as NSError).code) to fail the download at once, not \(operation.state)")
                continue
            }
            do {
                _ = try await operation.value
                XCTFail("Expected \((failure as NSError).code) to fail the download")
            } catch {
                assertS3Error(error, expected)
                let underlying = (error as? S3Error)?.underlyingError as NSError?
                XCTAssertEqual(underlying?.domain, (failure as NSError).domain)
                XCTAssertEqual(underlying?.code, (failure as NSError).code)
            }
        }
    }

    /// A 503 is retried after a full-jitter backoff, three times, and the fourth fails the download with the last
    /// attempt's error, with S3's code and, without a body, without one; S3's `SlowDown` is throttling, retried seven
    /// times.
    ///
    /// - Given: two downloads, on a manual clock with a jitter of one half
    /// - When:
    ///    - every attempt of the first completes with 503 `SlowDown`, and every attempt of the second with a 503 and no
    ///      body, while the clock moves on to each backoff's end
    /// - Then:
    ///    - each attempt after the first is presigned again; the first's wait 0.25 s, 0.5 s, 1 s, 2 s, 4 s, 8 s and
    ///      10 s, and after its eighth it fails with `.service` naming `SlowDown`; the second's wait 0.25 s, 0.5 s and
    ///      1 s, and after its fourth it fails with `.service` and no code; each has a failed final snapshot, and no
    ///      staged file is left
    ///
    func testAServiceErrorIsRetriedWithBackoffThenFails() async throws {
        let cases: [(Data?, [TimeInterval], ExpectedS3Error)] = [
            (S3Responses.errorXML(code: "SlowDown", message: "Please reduce your request rate."), [0.25, 0.5, 1, 2, 4, 8, 10], ExpectedS3Error(
                caseName: "service",
                description: "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
                suggestion: "This is usually temporary. Retry the operation later.",
                statusCode: 503,
                s3ErrorCode: "SlowDown"
            )),
            (nil, [0.25, 0.5, 1], ExpectedS3Error(
                caseName: "service",
                description: "S3 could not complete the request. S3 returned HTTP 503 with no error code.",
                suggestion: "This is usually temporary. Retry the operation later.",
                statusCode: 503
            ))
        ]
        for (body, backoffs, expected) in cases {
            let harness = CoordinatorHarness()
            let client = try harness.makeClient()
            let files = try StagedFiles(for: self)
            let coordinator = client.coordinator()
            let operation = client.downloadData(path: .fromString("public/photo.jpg"))
            await coordinator.quiesce()
            var now: UInt64 = 0

            let attempts = backoffs.count + 1
            for (attempt, backoff) in zip(1 ... attempts, backoffs.map(Optional.some) + [nil]) {
                let response = TaskResponse(statusCode: 503, body: body, file: try files.stage(body ?? Data()))
                harness.transport.emit(.completed(operation.tag(attempt), .success(response)))
                guard let backoff else {
                    break
                }
                now += seconds(backoff)
                await advance(harness, to: now, untilResumed: operation.tag(attempt + 1), on: coordinator)
            }

            do {
                _ = try await operation.value
                XCTFail("Expected the last 503 to fail the download")
            } catch {
                assertS3Error(error, expected)
            }
            XCTAssertEqual(harness.transport.madeTags, (1 ... attempts).map { operation.tag($0) })
            // A download task is made only from a URL presigned for its attempt.
            XCTAssertEqual(harness.transport.madeRequests.compactMap(\.download).count, attempts)
            XCTAssertEqual(operation.handle.snapshot.state, .failed)
            await coordinator.blockingIO.flush()
            XCTAssertEqual(files.remaining, [])
        }
    }

    /// A network failure is retried, and a later attempt that succeeds completes the download.
    ///
    /// - Given: a download on a manual clock with a jitter of one half
    /// - When:
    ///    - its first attempt fails without a response, as when the device is offline, and the clock moves 0.375 s on,
    ///      the first connectivity backoff, half to all of 0.5 s
    ///    - its second attempt completes with the object
    /// - Then:
    ///    - the download succeeds with the second attempt's bytes
    ///
    func testANetworkFailureIsRetried() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(), .failure(URLError(.notConnectedToInternet))))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(2), on: coordinator)
        harness.transport.emit(.completed(operation.tag(2), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
    }

    /// An expired presigned URL is presigned again at once, and that attempt doesn't count.
    ///
    /// - Given: a download
    /// - When:
    ///    - its first attempt gets S3's 403 `AccessDenied` "Request has expired", and its second the object
    /// - Then:
    ///    - the second attempt started without a backoff, with a newly presigned URL, and the download succeeds; the
    ///      error's staged body is deleted
    ///
    func testAnExpiredURLIsPresignedAgainAtOnce() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired")

        let expired = TaskResponse(statusCode: 403, body: xml, file: try files.stage(xml))
        harness.transport.emit(.completed(operation.tag(), .success(expired)))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.clock.deadlines, [])
        harness.transport.emit(.completed(operation.tag(2), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        // A download task is made only from a URL presigned for its attempt.
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.download).count, 2)
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A new download whose task the closing session refused, as when the system invalidates it, is retried after a
    /// backoff, on the next session.
    ///
    /// - Given: a download whose task is held while it is made, on a manual clock with a jitter of one half
    /// - When:
    ///    - its session is invalidated, as the system can do, and the task is let go; the retry's task then completes
    ///      with the object
    /// - Then:
    ///    - the session refused the task, and the download waits 0.25 s, the first backoff, with no task made; then a
    ///      second session opens, the second attempt's task is made and resumed there, and the value is the object
    ///
    func testADownloadWhoseTaskTheClosingSessionRefusedIsRetried() async throws {
        let gate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(taskGate: gate))
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        let held = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(held)

        harness.transport.sessions.last?.invalidateAndCancel()
        await gate.open()
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        guard armed else {
            return XCTFail("The refused task should be retried after 0.25 s: \(harness.clock.deadlines), \(operation.state)")
        }
        XCTAssertEqual(harness.transport.tasksMadeOnInvalidSessions, 1)
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.clock.advance(to: seconds(0.25))
        let resumed = await waitUntil { harness.transport.resumedTags == [operation.tag(2)] }
        XCTAssertTrue(resumed, "\(harness.transport.resumedTags)")
        harness.transport.emit(.completed(operation.tag(2), downloaded(file: try files.stage(objectBytes(10)))))
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(10))
        XCTAssertEqual(harness.transport.openCount, 2)
    }

    // MARK: - Cancellation

    /// Cancelling a download makes its value throw `S3Error.cancelled`, with a cancelled final snapshot, and cancels
    /// its task.
    ///
    /// - Given: a running download that has received 40 bytes of 100
    /// - When:
    ///    - its operation is cancelled
    /// - Then:
    ///    - the value throws `.cancelled`, the final snapshot is 40 of 100 bytes, cancelled, and the task was cancelled
    ///
    func testCancelGivesCancelledAndACancelledFinalSnapshot() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 40, total: 100))

        operation.cancel()

        do {
            _ = try await operation.value
            XCTFail("Expected the cancellation")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "cancelled",
                description: "The download was cancelled.",
                suggestion: "Start the download again."
            ))
        }
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .cancelled))
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
    }

    /// A download whose operation is released is cancelled, running or paused, since nothing could get its result.
    ///
    /// - Given: a running download, and a paused one, on a transport whose tasks keep resume data and whose responses
    ///   have `ETag: "etag-1"`
    /// - When:
    ///    - both operations are released
    /// - Then:
    ///    - the running one's task is cancelled, after the paused one's was for its resume data, and the paused one's
    ///      resume data is discarded with a task of attempt 0, cancelled and never resumed; the coordinator holds
    ///      neither
    ///
    func testADownloadWhoseOperationIsReleasedIsCancelled() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }, responseETag: { _ in "\"etag-1\"" }))
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        var running: S3Operation<S3DownloadDataResult>? = client.downloadData(path: .fromString("public/photo.jpg"))
        var paused: S3Operation<S3DownloadDataResult>? = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()
        paused?.pause()
        await coordinator.quiesce()
        XCTAssertEqual(paused?.state, .paused)
        let tags = try [XCTUnwrap(paused).tag(), XCTUnwrap(running).tag()]
        var count = await coordinator.transferCount
        XCTAssertEqual(count, 2)

        running = nil
        paused = nil
        await coordinator.quiesce()

        count = await coordinator.transferCount
        XCTAssertEqual(count, 0)
        let discard = TaskTag(transfer: tags[0].transfer, part: 0, attempt: 0)
        XCTAssertEqual(harness.transport.cancelledTags, tags + [discard])
        XCTAssertEqual(harness.transport.madeRequests.last?.resumeData, resumeData("attempt 1"))
        XCTAssertFalse(harness.transport.resumedTags.contains(discard))
    }

    // MARK: - Staged files and the blocking-I/O queue

    /// The staged file is read on the coordinator's blocking-I/O queue, a dispatch queue, never on the cooperative pool.
    ///
    /// - Given: a running download, and a test that holds the coordinator's blocking-I/O queue
    /// - When:
    ///    - its task completes with a staged file, and later the test lets the queue go
    /// - Then:
    ///    - while the queue is held, the coordinator still applies inputs, the read is in flight, the download is in
    ///      progress and the file is still there; once it's let go, the value has the file's bytes and the file is gone
    ///
    func testTheStagedFileIsReadOnTheBlockingIOQueue() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        let file = try files.stage(objectBytes(64))
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }

        harness.transport.emit(.completed(operation.tag(), downloaded(file: file)))
        await coordinator.barrier()
        let inFlight = await coordinator.effectCount
        XCTAssertEqual(inFlight, 1)
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        held.signal()
        let result = try await operation.value

        XCTAssertEqual(result.data, objectBytes(64))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// A cancel while the staged file is read ends the download as cancelled, and the file is deleted all the same.
    ///
    /// - Given: a download whose task completed, and whose read waits for the held blocking-I/O queue
    /// - When:
    ///    - it is cancelled, and then the queue is let go
    /// - Then:
    ///    - the value throws `.cancelled`, and once the queue has run, the staged file is gone
    ///
    func testACancelWhileReadingStillDeletesTheStagedFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        let held = DispatchSemaphore(value: 0)
        coordinator.blockingIO.queue.async {
            _ = held.wait(timeout: .now() + 10)
        }
        harness.transport.emit(.completed(operation.tag(), downloaded(file: try files.stage(objectBytes(64)))))
        await coordinator.barrier()

        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
        held.signal()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()

        XCTAssertEqual(files.remaining, [])
    }

    /// A staged file that can't be read fails the download with `.localFile`, and is deleted all the same.
    ///
    /// - Given: a running download
    /// - When:
    ///    - its task completes with a staged file that can't be read, a directory
    /// - Then:
    ///    - the value throws `.localFile`, suggesting `downloadFile` for a large object, with the file system's error
    ///      underneath, and a failed final snapshot; the staged file is gone
    ///
    func testAStagedFileThatCantBeReadFailsWithLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let operation = client.downloadData(path: .fromString("public/photo.jpg"))
        await coordinator.quiesce()
        let file = try files.stageUnreadable()

        harness.transport.emit(.completed(operation.tag(), downloaded(file: file)))

        do {
            _ = try await operation.value
            XCTFail("Expected the read to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The downloaded object could not be read into memory.",
                suggestion: "Start the download again; for a large object, use downloadFile instead."
            ))
            XCTAssertNotNil((error as? S3Error)?.underlyingError)
        }
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
    }

    /// A download is never persisted (D15): it writes no record, finished or paused. Its session's first opening reads
    /// the store, for reattach, and that is all.
    ///
    /// - Given: a coordinator whose stores are persistent and record their writes, and counted
    /// - When:
    ///    - one download completes, and another is paused
    /// - Then:
    ///    - one store was built, for reattach; it got no write and holds no record, and no write is pending
    ///
    func testADownloadIsNeverPersisted() async throws {
        let storesMade = Locked(0)
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in
            storesMade.update { $0 += 1 }
            return store
        }
        let client = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let coordinator = client.coordinator()
        let finished = client.downloadData(path: .fromString("public/photo.jpg"))
        let paused = client.downloadData(path: .fromString("public/video.mp4"))
        await coordinator.quiesce()

        harness.transport.emit(.completed(finished.tag(), downloaded(file: try files.stage(objectBytes(10)))))
        _ = try await finished.value
        paused.pause()
        await coordinator.quiesce()

        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(storesMade.value, 1)
        let writes = await store.log
        XCTAssertEqual(writes, [])
        let saved = try await store.load()
        XCTAssertEqual(saved, [])
        let pending = await coordinator.pendingWrites
        XCTAssertEqual(pending, 0)
    }

    // MARK: - Helpers

    /// Moves the clock to `deadline` once the wake task sleeps until it, then waits for `tag`'s task to be resumed.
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
        harness.clock.advance(to: deadline)
        let retried = await waitUntil { harness.transport.resumedTags.contains(tag) }
        XCTAssertTrue(retried, "Attempt \(tag.attempt) should start", file: file, line: line)
        await coordinator.quiesce()
    }
}
