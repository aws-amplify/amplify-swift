//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// `uploadFile` on a fake transport and a manual clock: the request it sends, its value and progress, the checks on its
/// local file, routing at the multipart threshold, pause and resume, and cancellation.
final class UploadFileTests: XCTestCase {

    // MARK: - The request

    /// An upload presigns a PUT of its key on the bucket's host, carrying its metadata, and sends its file with its
    /// content type.
    ///
    /// - Given: a client for `my-app-bucket` in `us-east-1` with static credentials, and a local file of 100 bytes
    /// - When:
    ///    - it uploads the file to `public/photo.jpg` as `image/jpeg`, with the metadata `camera: X100` and
    ///      `city: Zürich`
    /// - Then:
    ///    - one task was made and resumed: an upload of the local file with a PUT of a URL for the key on the bucket's
    ///      regional host, presigned for 50 minutes with the client's access key and signing only the host, whose query
    ///      has each metadata entry as an `x-amz-meta-` item, the non-ASCII value as percent-encoded UTF-8, and no
    ///      `Bucket` or `Key` item; its `Content-Type` is `image/jpeg`, and its service type responsive data, as V2's,
    ///      which the session's request keeps
    ///
    func testAnUploadPresignsAPutWithItsMetadataAndSendsItsFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))

        let operation = client.uploadFile(
            path: .fromString("public/photo.jpg"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100", "city": "Zürich"], contentType: "image/jpeg")
        )
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag()])
        let (request, file) = try XCTUnwrap(harness.transport.madeRequests.first?.upload)
        XCTAssertEqual(file, local)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(request.networkServiceType, .responsiveData)
        XCTAssertEqual(LiveSession.prepared(request, for: operation.tag()).networkServiceType, .responsiveData)
        let components = try XCTUnwrap(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(components.percentEncodedPath, "/public/photo.jpg")
        let query = queryItems(of: request.url)
        XCTAssertEqual(query["x-amz-meta-camera"], "X100")
        XCTAssertEqual(query["x-amz-meta-city"], "Zürich")
        let encoded = components.percentEncodedQueryItems?.first { $0.name == "x-amz-meta-city" }?.value
        XCTAssertEqual(encoded, "Z%C3%BCrich")
        // A GetObject presign adds these; a PutObject one doesn't.
        XCTAssertNil(query["Bucket"])
        XCTAssertNil(query["Key"])
        XCTAssertEqual(query["X-Amz-Expires"], "3000")
        XCTAssertEqual(query["X-Amz-Credential"]?.hasPrefix("AKIDEXAMPLE/"), true)
        XCTAssertEqual(query["X-Amz-SignedHeaders"], "host")
        XCTAssertNotNil(query["X-Amz-Signature"])
        withExtendedLifetime(operation) {}
    }

    /// Without a content type an upload sends `application/octet-stream`, and without metadata its URL has none.
    ///
    /// - Given: a local file
    /// - When:
    ///    - it is uploaded with no options, and with the content type `text/plain`
    /// - Then:
    ///    - the first request's `Content-Type` is `application/octet-stream` and the second's `text/plain`; neither URL
    ///      has an `x-amz-meta-` item
    ///
    func testTheContentTypeIsOctetStreamUnlessTheOptionsGiveOne() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("notes.txt", holding: objectBytes(10))

        let operations = [
            client.uploadFile(path: .fromString("public/notes.bin"), local: local),
            client.uploadFile(path: .fromString("public/notes.txt"), local: local, options: S3UploadFileOptions(contentType: "text/plain"))
        ]
        await client.coordinator().quiesce()

        let requests = Dictionary(uniqueKeysWithValues: zip(harness.transport.madeTags, harness.transport.madeRequests))
        let types = operations.map { requests[$0.tag()]?.upload?.request.value(forHTTPHeaderField: "Content-Type") }
        XCTAssertEqual(types, ["application/octet-stream", "text/plain"])
        for request in requests.values {
            XCTAssertFalse(queryItems(of: request.upload?.request.url).keys.contains { $0.hasPrefix("x-amz-meta-") })
        }
    }

    /// Whether an upload is accelerated comes from its options, else from the client.
    ///
    /// - Given: a client without acceleration and one with it, on the same bucket
    /// - When:
    ///    - the first uploads with the option unset, then set to `true`; the second uploads with it unset, then set to
    ///      `false`
    /// - Then:
    ///    - their hosts are the regional one, the accelerate one, the accelerate one and the regional one
    ///
    func testAccelerationComesFromTheOptionsElseTheClient() async throws {
        let harness = CoordinatorHarness()
        let plain = try harness.makeClient()
        let accelerated = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: harness.dependencies
        )
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let uploads: [(AmplifyS3Client, Bool?)] = [(plain, nil), (plain, true), (accelerated, nil), (accelerated, false)]
        var operations: [S3Operation<S3UploadResult>] = []

        for (client, accelerate) in uploads {
            operations.append(client.uploadFile(
                path: .fromString("public/photo.jpg"),
                local: local,
                options: S3UploadFileOptions(useAccelerateEndpoint: accelerate)
            ))
            await client.coordinator().quiesce()
        }

        XCTAssertEqual(harness.transport.madeRequests.map { $0.upload?.request.url?.host }, [
            "my-app-bucket.s3.us-east-1.amazonaws.com",
            "my-app-bucket.s3-accelerate.amazonaws.com",
            "my-app-bucket.s3-accelerate.amazonaws.com",
            "my-app-bucket.s3.us-east-1.amazonaws.com"
        ])
        withExtendedLifetime(operations) {}
    }

    /// An upload to a bucket its options name is presigned for that bucket's host and runs on that bucket's
    /// coordinator; a `fromOutputs` name that `buckets` doesn't have fails the operation before it returns.
    ///
    /// - Given: a client whose `buckets` has "archive", `my-archive` in `ap-south-1`, and a local file
    /// - When:
    ///    - it uploads to `fromBucketInfo` `my-other-bucket` in `us-west-2`, to `fromOutputs` "archive", and to
    ///      `fromOutputs` "photos"
    /// - Then:
    ///    - the first two requests are for `my-other-bucket.s3.us-west-2.amazonaws.com` and
    ///      `my-archive.s3.ap-south-1.amazonaws.com`, each transfer on its own bucket's coordinator, of the two built;
    ///      the third operation had already failed when it returned, with `.validation` naming the missing bucket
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
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let path = S3Path.fromString("public/photo.jpg")
        let other = S3BucketInfo(bucketName: "my-other-bucket", region: "us-west-2")
        let fromInfo = client.uploadFile(path: path, local: local, options: S3UploadFileOptions(bucket: .fromBucketInfo(other)))
        let fromOutputs = client.uploadFile(path: path, local: local, options: S3UploadFileOptions(bucket: .fromOutputs(name: "archive")))
        let unknown = client.uploadFile(path: path, local: local, options: S3UploadFileOptions(bucket: .fromOutputs(name: "photos")))
        XCTAssertEqual(unknown.state, .failed)
        let scopes = [TransferScope(bucket: "my-other-bucket", region: "us-west-2"), TransferScope(bucket: "my-archive", region: "ap-south-1")]
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for scope in scopes {
            await client.coordinator(for: scope).quiesce()
        }

        let requests = Dictionary(uniqueKeysWithValues: zip(harness.transport.madeTags, harness.transport.madeRequests))
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[fromInfo.tag()]?.upload?.request.url?.host, "my-other-bucket.s3.us-west-2.amazonaws.com")
        XCTAssertEqual(requests[fromOutputs.tag()]?.upload?.request.url?.host, "my-archive.s3.ap-south-1.amazonaws.com")
        for scope in scopes {
            let count = await client.coordinator(for: scope).transferCount
            XCTAssertEqual(count, 1, "\(scope)")
        }
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        unknown.cancel()
        do {
            _ = try await unknown.value
            XCTFail("Expected the upload to fail")
        } catch {
            assertValidation(
                error,
                "No bucket named \"photos\" is in AmplifyS3ClientConfiguration.buckets.",
                suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
            )
        }
    }

    /// An upload runs on the coordinator of its client's `cacheIdentifier` and is saved in that scope's own store file,
    /// apart from a client of the same bucket with none.
    ///
    /// - Given: two clients of `my-app-bucket` on one registry, one with the `cacheIdentifier` "user-a" and one with
    ///   none, whose stores are SQLite stores in one temporary directory, and a local file
    /// - When:
    ///    - each uploads the file
    /// - Then:
    ///    - the registry has a coordinator for the bucket's shared scope and one for its "user-a" scope, and each holds
    ///      only its own client's upload; the two scopes' store files differ, and each store holds only its own
    ///      upload's record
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
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))

        let sharedUpload = shared.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let userUpload = user.uploadFile(path: .fromString("private/user-a/photo.jpg"), local: local)

        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        for (scope, operation) in [(TransferScope.test, sharedUpload), (userScope, userUpload)] {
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

    /// Over URLSession, an upload sends one PUT with the transfer user agent, its content type, its metadata and every
    /// byte of its file, and its value has S3's `ETag` and version ID.
    ///
    /// - Given: a client whose transport is `LiveTransport` on the stub, which answers every request to its bucket's
    ///   host with 200, an `ETag` and a version ID, and a local file of 100,000 bytes
    /// - When:
    ///    - it uploads the file as `image/jpeg` with the metadata `camera: X100`
    /// - Then:
    ///    - the stub got one PUT for the key, with the transfer user agent, `Content-Type: image/jpeg`, the metadata in
    ///      its query and a body of 100,000 bytes; the item has the response's `ETag` and version ID
    ///
    func testOverURLSessionAnUploadSendsOnePutWithTheTransferUserAgent() async throws {
        try skipIfURLProtocolStubsCantAnswer()
        let bucket = "upload-\(UUID().uuidString.lowercased())"
        let host = "\(bucket).s3.us-east-1.amazonaws.com"
        StubURLProtocol.reply(toHost: host, with: .init(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"]))
        let harness = CoordinatorHarness()
        var dependencies = harness.dependencies
        dependencies.baseDirectory = try makeTemporaryDirectory(for: self)
        dependencies.transport = LiveTransport(makeConfiguration: StubURLProtocol.configuration(for:))
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "us-east-1", bucket: bucket),
            dependencies: dependencies
        )
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100_000))

        let result = try await client.uploadFile(
            path: .fromString("public/photo.jpg"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100"], contentType: "image/jpeg")
        ).value

        let received = StubURLProtocol.received(atHost: host)
        XCTAssertEqual(received.count, 1)
        let request = try XCTUnwrap(received.first?.request)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/public/photo.jpg")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), TransferUserAgent.value)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(queryItems(of: request.url)["x-amz-meta-camera"], "X100")
        XCTAssertEqual(received.first?.bodyBytes, 100_000)
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(result.item.versionID, "version-1")
    }

    // MARK: - The value

    /// An upload's value is the object: its key and the file's size, the `ETag` and version ID from S3's response, and
    /// the content type and metadata it sent; S3's response has no date.
    ///
    /// - Given: a running upload of a file of 100 bytes as `image/jpeg` with the metadata `camera: X100`
    /// - When:
    ///    - its task completes with 200, `ETag: "etag-1"` and `x-amz-version-id: version-1`
    /// - Then:
    ///    - the item has the key, 100 bytes, the ETag with its quotes, the content type, the metadata and the version
    ///      ID, and no date; the final snapshot is 100 of 100 bytes, completed
    ///
    func testAnUploadsValueIsTheObjectFromTheResponseAndTheRequest() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        let operation = client.uploadFile(
            path: .fromString("public/photo.jpg"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100"], contentType: "image/jpeg")
        )
        await client.coordinator().quiesce()

        harness.transport.emit(.completed(operation.tag(), uploaded(headers: [
            "Etag": "\"etag-1\"",
            "x-amz-version-id": "version-1",
            "x-amz-request-id": "REQUEST1"
        ])))
        let result = try await operation.value

        XCTAssertEqual(result.item, S3Item(
            path: "public/photo.jpg",
            size: 100,
            eTag: "\"etag-1\"",
            contentType: "image/jpeg",
            metadata: ["camera": "X100"],
            versionID: "version-1"
        ))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    // MARK: - Routing at the threshold

    /// A file of exactly `multipartUploadThreshold` bytes, and an empty one with a threshold of 0, are uploaded with one
    /// PUT.
    ///
    /// - Given: a client whose threshold is 100 bytes, with a file of 100 bytes, and one whose threshold is 0, with an
    ///   empty file
    /// - When:
    ///    - each uploads its file, and its task completes
    /// - Then:
    ///    - each made one PUT task and succeeded, with the file's size
    ///
    func testAFileOfTheThresholdsSizeIsUploadedWithOnePut() async throws {
        let locals = try LocalFiles(for: self)
        let cases: [(Int64, URL)] = [
            (100, try locals.file("photo.jpg", holding: objectBytes(100))),
            (0, try locals.file("empty.txt", holding: Data()))
        ]
        for (threshold, local) in cases {
            let harness = CoordinatorHarness()
            let client = try AmplifyS3Client.test(options: .uploads(threshold: threshold), dependencies: harness.dependencies)
            let operation = client.uploadFile(path: .fromString("public/\(local.lastPathComponent)"), local: local)
            await client.coordinator().quiesce()
            XCTAssertEqual(harness.transport.madeRequests.compactMap { $0.upload?.request.httpMethod }, ["PUT"], "threshold \(threshold)")

            harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag\""])))
            let result = try await operation.value

            XCTAssertEqual(result.item.size, threshold, "threshold \(threshold)")
        }
    }

    // MARK: - The local file

    /// A local file that can't be uploaded fails with `.localFile`, with texts that name no path, before its path
    /// resolves, so nothing is presigned, sent or saved. A directory is one, however its URL is spelled.
    ///
    /// - Given: a client whose identity ID provider counts its calls and whose store records its writes; a URL with
    ///   nothing there; a directory named by `URL(fileURLWithPath:)`, which adds a trailing slash, and by a file URL
    ///   without one; and a file the app can't read
    /// - When:
    ///    - it uploads each to an identity path
    /// - Then:
    ///    - each value throws `.localFile`: the missing file's text, the directory's for both URLs, and for the
    ///      unreadable file its text with POSIX's `EACCES` underneath; the provider was never called, no task was made,
    ///      and the store was never written. The unreadable file is left out where its mode doesn't keep it closed, as
    ///      for the superuser, whose upload of it would run on and never end
    ///
    func testALocalFileThatCantBeUploadedFailsWithLocalFile() async throws {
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
        let locals = try LocalFiles(for: self)
        let path = locals.url("photos").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        let directory = URL(fileURLWithPath: path)
        XCTAssertTrue(directory.hasDirectoryPath)
        let unreadable = try locals.file("locked.jpg", holding: objectBytes(8))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        }
        let isLocked = access(unreadable.path, R_OK) != 0
        var cases: [(URL, String)] = [
            (locals.url("missing.jpg"), "The file to upload is missing."),
            (directory, "The local URL is a directory, which can't be uploaded."),
            (URL(fileURLWithPath: path, isDirectory: false), "The local URL is a directory, which can't be uploaded.")
        ]
        if isLocked {
            cases.append((unreadable, "The file to upload could not be read."))
        }

        for (local, description) in cases {
            let operation = client.uploadFile(path: .fromIdentityID { "private/\($0)/photo.jpg" }, local: local)
            do {
                _ = try await operation.value
                XCTFail("Expected \(description)")
            } catch {
                XCTAssertEqual((error as? S3Error)?.caseName, "localFile", "\(error)")
                XCTAssertEqual((error as? S3Error)?.errorDescription, description)
            }
            XCTAssertEqual(operation.state, .failed)
        }
        if isLocked {
            let readError = try await failure(of: client.uploadFile(path: .fromString("public/photo.jpg"), local: unreadable))
            XCTAssertEqual((readError.underlyingError as? POSIXError)?.code, .EACCES, "\(readError)")
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
    }

    /// A local URL that can't name a file fails with `.validation` before the file is looked at.
    ///
    /// - Given: a client whose store records its writes
    /// - When:
    ///    - it uploads from an `https` URL, and from a `file:` URL with a relative path
    /// - Then:
    ///    - each value throws `.validation` for its URL; no task was made and the store was never written
    ///
    func testAnInvalidLocalURLFailsWithValidation() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let cases: [(URL, String)] = [
            (try XCTUnwrap(URL(string: "https://example.com/photo.jpg")), "The local URL is not a file URL."),
            (try XCTUnwrap(URL(string: "file:photo.jpg")), "The local URL's path is not absolute.")
        ]

        for (local, description) in cases {
            let error = try await failure(of: client.uploadFile(path: .fromString("public/photo.jpg"), local: local))
            assertValidation(error, description)
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
    }

    /// A path that is not valid, or an identity path the client can't resolve, fails through the transfer once the
    /// file is checked, and nothing is presigned, sent or saved.
    ///
    /// - Given: a client without an identity ID provider, one whose provider throws, a store that records its writes,
    ///   and a file of 10 bytes
    /// - When:
    ///    - the first uploads the file to an empty path, a path that starts with "/" and an identity path; the second
    ///      to an identity path
    /// - Then:
    ///    - each fails: `.validation` for the two paths, `.configuration` for the missing provider, and `.credentials`
    ///      for the provider's failure; no task was made and the store was never written
    ///
    func testAPathThatIsNotValidFailsThroughTheTransfer() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let failing = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: { throw FixtureError() }),
            dependencies: harness.dependencies
        )
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let identityPath = S3Path.fromIdentityID { "private/\($0)/photo.jpg" }
        let cases: [(S3Operation<S3UploadResult>, ExpectedS3Error)] = [
            (client.uploadFile(path: .fromString(""), local: local), ExpectedS3Error(
                caseName: "validation",
                description: "The path is empty.",
                suggestion: "Pass the object's key, such as \"public/photo.jpg\"."
            )),
            (client.uploadFile(path: .fromString("/public/photo.jpg"), local: local), ExpectedS3Error(
                caseName: "validation",
                description: "The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the key, "
                    + "remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (client.uploadFile(path: identityPath, local: local), ExpectedS3Error(
                caseName: "configuration",
                description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
            )),
            (failing.uploadFile(path: identityPath, local: local), ExpectedS3Error(
                caseName: "credentials",
                description: "The identity ID provider could not provide an identity ID.",
                suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw."
            ))
        ]

        for (operation, expected) in cases {
            let failed = await waitUntil { operation.state == .failed }
            XCTAssertTrue(failed, expected.description)
            // A no-op once it has failed; on a regression it stops `value` waiting forever.
            operation.cancel()
            assertS3Error(try await failure(of: operation), expected)
        }
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.transport.madeTags, [])
        let writes = await store.writes
        XCTAssertEqual(writes, [])
    }

    /// A file deleted after its checks fails the upload when its task is made, with `.localFile`, and isn't tried
    /// again.
    ///
    /// - Given: an upload whose task is held while it is made
    /// - When:
    ///    - its file is deleted, and the task is let go
    /// - Then:
    ///    - the session refused the task, and the value throws `.localFile` saying the file is missing; no task was made
    ///
    func testAFileDeletedBeforeItsTaskIsMadeFailsWithLocalFile() async throws {
        let gate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(taskGate: gate))
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let held = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(held)

        try FileManager.default.removeItem(at: local)
        await gate.open()

        let failed = await waitUntil { operation.state == .failed }
        XCTAssertTrue(failed, "\(operation.state)")
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let error = try await failure(of: operation)
        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload is missing.",
            suggestion: "Check that the file exists, then start the upload again."
        ))
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// A new upload whose task the closing session refused, as when the system invalidates it, is retried after a
    /// backoff, on the next session.
    ///
    /// - Given: an upload of a file of 10 bytes whose task is held while it is made, on a manual clock with a jitter of
    ///   one half
    /// - When:
    ///    - its session is invalidated, as the system can do, and the task is let go; the retry's task then completes
    ///      with 200
    /// - Then:
    ///    - the session refused the task, and the upload waits 0.25 s, the first backoff, with no task made; then a
    ///      second session opens, the second attempt's task is made and resumed there, and the upload succeeds
    ///
    func testAnUploadWhoseTaskTheClosingSessionRefusedIsRetried() async throws {
        let gate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(taskGate: gate))
        let client = try harness.makeClient()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let held = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(held)

        harness.transport.sessions.last?.invalidateAndCancel()
        await gate.open()
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        guard armed else {
            operation.cancel()
            return XCTFail("The refused task should be retried after 0.25 s: \(harness.clock.deadlines), \(operation.state)")
        }
        XCTAssertEqual(harness.transport.tasksMadeOnInvalidSessions, 1)
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.clock.advance(to: seconds(0.25))
        let resumed = await waitUntil { harness.transport.resumedTags == [operation.tag(2)] }
        XCTAssertTrue(resumed, "\(harness.transport.resumedTags)")
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-2\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
        XCTAssertEqual(harness.transport.openCount, 2)
    }

    // MARK: - Progress, pause and resume

    /// Progress counts the bytes sent out of the file's size, which is known once the file is checked.
    ///
    /// - Given: an upload of a file of 1,000 bytes
    /// - When:
    ///    - its task starts, reports 400 bytes, and completes
    /// - Then:
    ///    - the snapshots are 0 of 1,000 in progress, 400 of 1,000, and 1,000 of 1,000 completed
    ///
    func testProgressCountsTheBytesSentOutOfTheFilesSize() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("video.mp4", holding: objectBytes(1_000))
        let operation = client.uploadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: 1_000, state: .inProgress))

        harness.transport.emit(.progress(operation.tag(), bytes: 400, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 400, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag\""])))
        _ = try await operation.value

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed))
    }

    /// A pause cancels the PUT, and a resume sends the whole file again with a newly presigned URL; progress never goes
    /// back (T9).
    ///
    /// - Given: a running upload of a file of 1,000 bytes that has sent 600
    /// - When:
    ///    - it is paused, then resumed, and its second task reports 100, then 800 bytes, and completes
    /// - Then:
    ///    - the first task was cancelled, and the snapshot showed 600 bytes paused; the second task is an upload of the
    ///      same file with a URL presigned again, the credentials provider asked again; the snapshots show 600 bytes
    ///      after the 100, then 800; the upload completes
    ///
    func testAResumeSendsTheWholeFileAgain() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("video.mp4", holding: objectBytes(1_000))
        let operation = client.uploadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 600, total: 1_000))

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(1)])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 600, totalBytes: 1_000, state: .paused))
        operation.resume()
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(2), bytes: 100, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 600, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.progress(operation.tag(2), bytes: 800, total: 1_000))
        await coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 800, totalBytes: 1_000, state: .inProgress))
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag\""])))
        _ = try await operation.value

        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.upload?.file), [local, local])
        XCTAssertEqual(credentials.calls, 2)
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
    }

    /// A pause that comes after the task finished can't stop it (T7): the upload shows paused until the task's 200
    /// arrives, then completes with it.
    ///
    /// - Given: a running upload whose task URLSession has finished without reporting it yet
    /// - When:
    ///    - it is paused, and then the task's 200 arrives
    /// - Then:
    ///    - the upload shows paused until then; the value is the object, with the response's `ETag`; no other task
    ///      was made
    ///
    func testAPauseAfterTheTaskFinishedLetsTheUploadComplete() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.tag())

        operation.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .paused)
        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag-1\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeTags, [operation.tag()])
    }

    /// A pause and a resume around a PUT that URLSession has finished still complete the upload with that PUT (T7),
    /// though its 200 comes once the next attempt runs: that attempt's task is cancelled, which stores nothing unless
    /// its PUT had reached S3 by then.
    ///
    /// - Given: a running upload whose task URLSession has finished without reporting it yet, and a store that records
    ///   its writes
    /// - When:
    ///    - it is paused and resumed at once, so its second task is made and resumed, and then the first task's 200
    ///      arrives
    /// - Then:
    ///    - the value is the object, with the first response's `ETag` and version ID; the second task was cancelled;
    ///      the store saved the upload waiting, paused, waiting and completed, then deleted it
    ///
    func testAPauseAndAResumeAfterThePutFinishedStillCompleteWithIt() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.finishWithoutReporting(operation.tag())

        operation.pause()
        operation.resume()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        harness.transport.emit(.completed(operation.tag(1), uploaded(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value
        await coordinator.quiesce()

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(result.item.versionID, "version-1")
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag(2)])
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 waiting", "upsert 4 completed", "delete"])
    }

    // MARK: - Cancellation

    /// Cancelling an upload makes its value throw `S3Error.cancelled`, with a cancelled final snapshot, and cancels its
    /// task.
    ///
    /// - Given: a running upload that has sent 40 bytes of 100
    /// - When:
    ///    - its operation is cancelled
    /// - Then:
    ///    - the value throws `.cancelled`, the final snapshot is 40 of 100 bytes, cancelled, and the task was cancelled
    ///
    func testCancelGivesCancelledAndACancelledFinalSnapshot() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 40, total: 100))

        operation.cancel()

        assertS3Error(try await failure(of: operation), ExpectedS3Error(
            caseName: "cancelled",
            description: "The upload was cancelled.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .cancelled))
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
    }

    /// An identity path is resolved once, with the identity ID provider, however many attempts the upload makes.
    ///
    /// - Given: a client whose identity ID provider counts its calls
    /// - When:
    ///    - it uploads to `private/<identity ID>/photo.jpg`, and the upload is paused and resumed, so it presigns a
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
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromIdentityID { "private/\($0)/photo.jpg" }, local: local)
        await coordinator.quiesce()

        operation.pause()
        await coordinator.quiesce()
        operation.resume()
        await coordinator.quiesce()

        let paths = harness.transport.madeRequests.compactMap { $0.upload?.request.url?.path }
        XCTAssertEqual(paths, ["/private/identity-1/photo.jpg", "/private/identity-1/photo.jpg"])
        XCTAssertEqual(calls.value, 1)
        withExtendedLifetime(operation) {}
    }

    // MARK: - Helpers

    /// The error `operation`'s value throws; fails the test if it returns.
    private func failure(
        of operation: S3Operation<S3UploadResult>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> S3Error {
        do {
            let result = try await operation.value
            XCTFail("Expected the upload to fail, not to upload \(result.item.path)", file: file, line: line)
            throw FixtureError()
        } catch let error as S3Error {
            return error
        }
    }
}
