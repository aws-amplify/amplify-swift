//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import SmithyHTTPAPI
import XCTest

/// `uploadFile` as a multipart upload, on a fake transport and a manual clock: the route, the requests it sends, the
/// parts' copies, progress, and its value.
final class MultipartUploadTests: XCTestCase {

    private let mebibyte: Int64 = 1_024 * 1_024

    // MARK: - The requests

    /// The Create carries the object's content type, metadata and server-side encryption with its KMS key, and the
    /// parts carry none of them; the Complete names each part by its number, in order, with its ETag.
    ///
    /// - Given: a client whose SDK requests go to an engine that records them and answers as S3 does, with a threshold
    ///   of 100 bytes, and a local file of 5 MiB and 100 bytes
    /// - When:
    ///    - it uploads the file to `public/video.mov` as `video/quicktime`, with the metadata `camera: X100` and SSE-KMS
    ///      with the key `key-1`, and the parts' tasks complete, part 2's first
    /// - Then:
    ///    - the first SDK request is a POST of the key with `uploads` on the bucket's regional host, with
    ///      `Content-Type: video/quicktime`, `x-amz-meta-camera: X100`, `x-amz-server-side-encryption: aws:kms` and
    ///      `x-amz-server-side-encryption-aws-kms-key-id: key-1`
    ///    - each part's task is a PUT of its own copy, to a URL for the key with `x-id=UploadPart`, its part number and
    ///      the upload ID, presigned for 50 minutes and signing only the host, with no `x-amz-meta-` or
    ///      `x-amz-server-side-encryption` item, and no header; its service type is responsive data, and the session
    ///      adds V2's `MultiPart/UploadPart` to its user agent
    ///    - the last SDK request is a POST of the key with `uploadId=mpu-1`, whose body names parts 1 and 2, in that
    ///      order, with their ETags
    ///
    func testTheCreateCarriesTheObjectsHeadersAndThePartsCarryNone() async throws {
        let engine = CapturingHTTPClient(respond: multipartResponses())
        let harness = try MultipartUploadHarness(for: self, engine: engine)
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 100)

        let operation = harness.client.uploadFile(
            path: .fromString("public/video.mov"),
            local: local,
            options: S3UploadFileOptions(
                metadata: ["camera": "X100"],
                contentType: "video/quicktime",
                serverSideEncryption: .awsKMS(keyID: "key-1")
            )
        )
        await harness.coordinator.quiesce()

        let create = try XCTUnwrap(engine.requests.first)
        XCTAssertEqual(create.method, .post)
        XCTAssertEqual(create.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(create.path, "/public/video.mov")
        XCTAssertEqual(create.queryItems?.map(\.name).contains("uploads"), true)
        XCTAssertEqual(create.headers.value(for: "Content-Type"), "video/quicktime")
        XCTAssertEqual(create.headers.value(for: "x-amz-meta-camera"), "X100")
        XCTAssertEqual(create.headers.value(for: "x-amz-server-side-encryption"), "aws:kms")
        XCTAssertEqual(create.headers.value(for: "x-amz-server-side-encryption-aws-kms-key-id"), "key-1")
        // In the order their URLs come back.
        XCTAssertEqual(Set(harness.transport.madeTags), [operation.partTag(1), operation.partTag(2)])
        for part in [1, 2] {
            let tag = operation.partTag(part)
            let (request, file) = try XCTUnwrap(harness.requests[tag]?.upload)
            XCTAssertEqual(file, harness.staging.partFile(for: tag))
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
            XCTAssertEqual(request.url?.path, "/public/video.mov")
            let query = queryItems(of: request.url)
            XCTAssertEqual(query["x-id"], "UploadPart")
            XCTAssertEqual(query["partNumber"], "\(part)")
            XCTAssertEqual(query["uploadId"], "mpu-1")
            XCTAssertEqual(query["X-Amz-Expires"], "3000")
            XCTAssertEqual(query["X-Amz-SignedHeaders"], "host")
            XCTAssertEqual(query.keys.filter { $0.lowercased().hasPrefix("x-amz-meta-") }, [])
            XCTAssertEqual(query.keys.filter { $0.lowercased().hasPrefix("x-amz-server-side-encryption") }, [])
            XCTAssertEqual(request.allHTTPHeaderFields ?? [:], [:])
            XCTAssertEqual(request.networkServiceType, .responsiveData)
            XCTAssertEqual(
                LiveSession.prepared(request, for: tag).value(forHTTPHeaderField: "User-Agent"),
                TransferUserAgent.value + " MultiPart/UploadPart"
            )
        }

        harness.upload(2, of: operation)
        harness.upload(1, of: operation)
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(engine.requests.map(\.method), [.post, .post])
        let complete = try XCTUnwrap(engine.requests.last)
        XCTAssertEqual(complete.path, "/public/video.mov")
        XCTAssertEqual(complete.queryItems?.first { $0.name == "uploadId" }?.value, "mpu-1")
        guard case .data(let data?) = complete.body else {
            return XCTFail("The Complete has no body")
        }
        let body = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(body.components(separatedBy: "<Part>").count - 1, 2, body)
        let order = ["<PartNumber>1</PartNumber>", "<PartNumber>2</PartNumber>"].map { body.range(of: $0)?.lowerBound }
        XCTAssertNotNil(order[0], body)
        XCTAssertNotNil(order[1], body)
        if let first = order[0], let second = order[1] {
            XCTAssertLessThan(first, second, body)
        }
        let eTags = ["etag-1", "etag-2"].map { body.range(of: $0)?.lowerBound }
        if let first = eTags[0], let second = eTags[1] {
            XCTAssertLessThan(first, second, body)
        } else {
            XCTFail("The Complete doesn't name both ETags: \(body)")
        }
    }

    /// Server-side encryption goes on the Create as its algorithm, and the KMS key's ID when it names one; no part
    /// carries it.
    ///
    /// - Given: a client whose S3 calls are scripted, and a local file of 10 bytes, below the threshold
    /// - When:
    ///    - it uploads the file with `.aes256`, `.awsKMS` and `.awsKMS(keyID: "key-1")`, and each upload's part completes
    /// - Then:
    ///    - the Creates have the algorithms `AES256`, `aws:kms` and `aws:kms`, and a KMS key ID only for the last; no
    ///      part's URL has an `x-amz-server-side-encryption` item, and each upload succeeds
    ///
    func testServerSideEncryptionGoesOnTheCreateOnly() async throws {
        let harness = try MultipartUploadHarness(for: self, options: AmplifyS3ClientOptions())
        harness.scriptCreate()
        harness.scriptComplete()
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))

        for encryption in [S3ServerSideEncryption.aes256, .awsKMS, .awsKMS(keyID: "key-1")] {
            let operation = harness.client.uploadFile(
                path: .fromString("public/photo.jpg"),
                local: local,
                options: S3UploadFileOptions(serverSideEncryption: encryption)
            )
            await harness.coordinator.quiesce()
            let url = harness.requests[operation.partTag(1)]?.upload?.request.url
            XCTAssertEqual(queryItems(of: url).keys.filter { $0.lowercased().contains("server-side-encryption") }, [])
            harness.upload(1, of: operation)
            _ = try await boundedValue(of: operation)
        }

        let creates = harness.s3.inputs("CreateMultipartUpload", as: CreateMultipartUploadInput.self)
        XCTAssertEqual(creates.map(\.serverSideEncryption), [.aes256, .awsKms, .awsKms])
        XCTAssertEqual(creates.map(\.ssekmsKeyId), [nil, nil, "key-1"])
        harness.s3.assertConsumed()
    }

    /// A metadata value that isn't printable ASCII goes on the Create as one RFC 2047 encoded word of its UTF-8, so that
    /// URLSession sends the bytes the signer signs; the item and the records keep the metadata as given.
    ///
    /// - Given: a client whose SDK requests go to an engine that records them and answers as S3 does, a store that
    ///   records its writes, and a local file of 5 MiB and 100 bytes
    /// - When:
    ///    - it uploads the file with the metadata `camera: X100`, `city: Zürich`, `tokyo: 東京` and `note: a<tab>b`, and
    ///      the parts complete
    /// - Then:
    ///    - the Create's headers are `x-amz-meta-camera: X100`, `x-amz-meta-city: =?UTF-8?B?WsO8cmljaA==?=`,
    ///      `x-amz-meta-tokyo: =?UTF-8?B?5p2x5Lqs?=` and `x-amz-meta-note: =?UTF-8?B?YQli?=`; the item's metadata and
    ///      every record's are as given
    ///
    func testAMetadataValueThatIsntPrintableASCIIGoesOnTheCreateRFC2047Encoded() async throws {
        let engine = CapturingHTTPClient(respond: multipartResponses())
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(for: self, store: store, engine: engine)
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 100)
        let metadata = ["camera": "X100", "city": "Zürich", "tokyo": "東京", "note": "a\tb"]

        let operation = harness.client.uploadFile(
            path: .fromString("public/video.mov"),
            local: local,
            options: S3UploadFileOptions(metadata: metadata)
        )
        await harness.coordinator.quiesce()
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let result = try await boundedValue(of: operation)

        let create = try XCTUnwrap(engine.requests.first)
        XCTAssertEqual(create.headers.value(for: "x-amz-meta-camera"), "X100")
        XCTAssertEqual(create.headers.value(for: "x-amz-meta-city"), "=?UTF-8?B?WsO8cmljaA==?=")
        XCTAssertEqual(create.headers.value(for: "x-amz-meta-tokyo"), "=?UTF-8?B?5p2x5Lqs?=")
        XCTAssertEqual(create.headers.value(for: "x-amz-meta-note"), "=?UTF-8?B?YQli?=")
        XCTAssertEqual(result.item.metadata, metadata)
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(Set(records.map(\.metadata)), [metadata])
    }

    /// A metadata name or a content type that the Create's headers can't carry fails a multipart upload with
    /// `.validation`, before any request: the file over the threshold, and one with server-side encryption.
    ///
    /// - Given: a client whose S3 calls are scripted, with a threshold of 100 bytes, and local files of 101 and 10 bytes
    /// - When:
    ///    - it uploads the first with the metadata name `café`, and the second with `.aes256` and the content type
    ///      `text/plain; name=résumé`
    /// - Then:
    ///    - the values throw `.validation` with texts that name the character and why; S3 got no call, no task was made
    ///      and nothing was staged
    ///
    func testANameOrContentTypeTheCreateCantCarryFailsBeforeAnyRequest() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let large = try harness.locals.file("photo.jpg", holding: objectBytes(101))
        let small = try harness.locals.file("notes.txt", holding: objectBytes(10))

        let name = harness.client.uploadFile(
            path: .fromString("public/photo.jpg"),
            local: large,
            options: S3UploadFileOptions(metadata: ["café": "Paris"])
        )
        let contentType = harness.client.uploadFile(
            path: .fromString("public/notes.txt"),
            local: small,
            options: S3UploadFileOptions(contentType: "text/plain; name=résumé", serverSideEncryption: .aes256)
        )

        assertS3Error(try await uploadFailure(of: name), ExpectedS3Error(
            caseName: "validation",
            description: "A metadata name has the character U+00E9, which an HTTP header's name can't hold, and a "
                + "multipart upload sends its metadata as headers.",
            suggestion: "Use metadata names of ASCII letters, digits and hyphens, such as \"camera-model\"."
        ))
        assertS3Error(try await uploadFailure(of: contentType), ExpectedS3Error(
            caseName: "validation",
            description: "The content type has the character U+00E9, which a multipart upload can't send: "
                + "CreateMultipartUpload sends the content type as a signed header, which carries printable ASCII only.",
            suggestion: "Pass a media type of ASCII characters, such as \"image/jpeg\"."
        ))
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// Metadata over S3's 2 KB as the Create sends it fails a multipart upload with `.validation` before any request: a
    /// value that isn't printable ASCII counts at its RFC 2047-encoded size, so 1,691 bytes of UTF-8 are 2,263.
    ///
    /// - Given: a client whose S3 calls are scripted, with a threshold of 100 bytes, and files of 101 and 10 bytes
    /// - When:
    ///    - it uploads each, the second with `.aes256`, with the metadata `description` of 560 "東"
    /// - Then:
    ///    - each value throws `.validation`, which gives the size as sent, 2,263 bytes, and S3's limit; S3 got no call,
    ///      no task was made and nothing was staged
    ///
    func testMetadataOverS3sLimitAsTheCreateSendsItFailsBeforeAnyRequest() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let large = try harness.locals.file("photo.jpg", holding: objectBytes(101))
        let small = try harness.locals.file("notes.txt", holding: objectBytes(10))
        let metadata = ["description": String(repeating: "東", count: 560)]

        let operations = [
            harness.client.uploadFile(path: .fromString("public/photo.jpg"), local: large, options: S3UploadFileOptions(metadata: metadata)),
            harness.client.uploadFile(
                path: .fromString("public/notes.txt"),
                local: small,
                options: S3UploadFileOptions(metadata: metadata, serverSideEncryption: .aes256)
            )
        ]

        for operation in operations {
            assertS3Error(try await uploadFailure(of: operation), ExpectedS3Error(
                caseName: "validation",
                description: "The metadata is 2263 bytes as a multipart upload sends it; S3 takes at most 2048 bytes of "
                    + "metadata names and values.",
                suggestion: "Shorten the metadata. A multipart upload sends a value that isn't printable ASCII RFC "
                    + "2047-encoded, as about 4/3 of its UTF-8 bytes plus 12, so ASCII values take the fewest."
            ))
        }
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(harness.stagedFiles, [])
    }

    /// Only the parts go through S3 Transfer Acceleration: the Create and the Complete go to the bucket's regional host.
    ///
    /// - Given: a client whose SDK requests go to an engine that records them and answers as S3 does, and a local file
    ///   of 5 MiB and 100 bytes
    /// - When:
    ///    - it uploads the file with `useAccelerateEndpoint`, and the parts complete
    /// - Then:
    ///    - each part's URL is on the bucket's accelerate host; the Create and the Complete are on its regional host
    ///
    func testOnlyThePartsGoThroughTransferAcceleration() async throws {
        let engine = CapturingHTTPClient(respond: multipartResponses())
        let harness = try MultipartUploadHarness(for: self, engine: engine)
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 100)

        let operation = harness.client.uploadFile(
            path: .fromString("public/video.mov"),
            local: local,
            options: S3UploadFileOptions(useAccelerateEndpoint: true)
        )
        await harness.coordinator.quiesce()
        for part in [1, 2] {
            let request = try XCTUnwrap(harness.requests[operation.partTag(part)]?.upload?.request)
            XCTAssertEqual(request.url?.host, "my-app-bucket.s3-accelerate.amazonaws.com", "part \(part)")
        }
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(engine.requests.map(\.host), [
            "my-app-bucket.s3.us-east-1.amazonaws.com",
            "my-app-bucket.s3.us-east-1.amazonaws.com"
        ])
    }

    /// Each part's presigned URL keeps an endpoint's port other than its scheme's default, as `getURL`'s does, so the
    /// parts go where `configureClient` sends the client's requests.
    ///
    /// - Given: a client whose `configureClient` sets the endpoint `http://localhost:4566` with path-style addressing,
    ///   a threshold of 100 bytes, and a local file of 5 MiB and 100 bytes
    /// - When:
    ///    - it uploads the file to `public/video.mov`, and both parts' tasks complete
    /// - Then:
    ///    - each part's URL is on `http://localhost:4566`, port 4566 kept, for `/my-app-bucket/public/video.mov` with
    ///      `uploadId=mpu-1` and a signature; the upload completes
    ///
    func testThePartsURLsKeepAPortOtherThanTheDefault() async throws {
        let harness = try MultipartUploadHarness(for: self, options: AmplifyS3ClientOptions(
            multipartUploadThreshold: 100,
            configureClient: { configuration in
                configuration.endpoint = "http://localhost:4566"
                configuration.forcePathStyle = true
            }
        ))
        harness.scriptCreate()
        harness.scriptComplete()
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 100)

        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        for part in [1, 2] {
            let url = try XCTUnwrap(harness.requests[operation.partTag(part)]?.upload?.request.url, "part \(part)")
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.scheme, "http", "part \(part)")
            XCTAssertEqual(components.host, "localhost", "part \(part)")
            XCTAssertEqual(components.port, 4_566, "part \(part)")
            XCTAssertEqual(components.percentEncodedPath, "/my-app-bucket/public/video.mov", "part \(part)")
            let query = queryItems(of: url)
            XCTAssertEqual(query["uploadId"], "mpu-1", "part \(part)")
            XCTAssertNotNil(query["X-Amz-Signature"], "part \(part)")
        }
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)
        harness.s3.assertConsumed()
    }

    // MARK: - The route

    /// A file one byte over the threshold is a multipart upload: a Create, then one part with every byte.
    ///
    /// - Given: a client whose threshold is 100 bytes, and a local file of 101 bytes
    /// - When:
    ///    - it uploads the file, and the part's task completes
    /// - Then:
    ///    - S3 got a Create, then a Complete of part 1; the one task is part 1's, a copy of all 101 bytes; the item has
    ///      101 bytes
    ///
    func testAFileOverTheThresholdIsAMultipartUpload() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = objectBytes(101)
        let local = try harness.locals.file("photo.jpg", holding: bytes)

        let operation = harness.client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await harness.coordinator.quiesce()

        XCTAssertEqual(harness.transport.madeTags, [operation.partTag(1)])
        let copy = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        harness.upload(1, of: operation)
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(harness.s3.operations, ["CreateMultipartUpload", "CompleteMultipartUpload"])
        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1])
        XCTAssertEqual(result.item.size, 101)
        harness.s3.assertConsumed()
    }

    /// An upload with server-side encryption at or below the threshold is one part with every byte, even with a part
    /// size that would split it, as is an empty one: D19's one-part route. Its record has a part size of 5 GiB.
    ///
    /// - Given: a client whose threshold is 100 MiB and part size 5 MiB, a store that records its writes, and local
    ///   files of 9 MiB, in a pattern whose period divides no mebibyte, and of no bytes
    /// - When:
    ///    - each is uploaded with `.aes256`, and its part completes
    /// - Then:
    ///    - each upload made one task, part 1's, with a copy of all of its file's bytes, the 9 MiB more than one copy
    ///      step, and the Complete names part 1; the records have the part size 5 GiB and `AES256`
    ///
    func testAnUploadWithEncryptionAtOrBelowTheThresholdIsOnePart() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(multipartUploadThreshold: 100 * mebibyte),
            store: store
        )
        harness.scriptCreate()
        harness.scriptComplete()
        let contents = [offsetPattern(Int(9 * mebibyte)), Data()]
        let files = [
            try harness.locals.file("video.mov", holding: contents[0]),
            try harness.locals.file("empty.txt", holding: contents[1])
        ]
        XCTAssertGreaterThan(Int64(contents[0].count), UploadSource.copyStepSize)

        for (local, bytes) in zip(files, contents) {
            let operation = harness.client.uploadFile(
                path: .fromString("public/\(local.lastPathComponent)"),
                local: local,
                options: S3UploadFileOptions(serverSideEncryption: .aes256)
            )
            await harness.coordinator.quiesce()
            XCTAssertEqual(harness.madeTags(of: operation), [operation.partTag(1)])
            let copy = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
            XCTAssertEqual(try Data(contentsOf: copy), bytes)
            harness.upload(1, of: operation)
            let result = try await boundedValue(of: operation)
            XCTAssertEqual(result.item.size, Int64(bytes.count))
        }

        let completes = harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self)
        XCTAssertEqual(completes.map { $0.multipartUpload?.parts?.map(\.partNumber) }, [[1], [1]])
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(Set(records.map(\.partSize)), [5 * 1_024 * mebibyte])
        XCTAssertEqual(Set(records.map(\.serverSideEncryption)), [.aes256])
        harness.s3.assertConsumed()
    }

    /// The client's part size splits the file: a threshold of 100 bytes with parts of 6 MiB makes a 12 MiB file two
    /// parts, not the three of the default 5 MiB, and the records keep the part size.
    ///
    /// - Given: a client whose threshold is 100 bytes and part size 6 MiB, a store that records its writes, and a local
    ///   file of 12 MiB in a pattern whose period divides no mebibyte
    /// - When:
    ///    - it uploads the file, and both parts' tasks complete
    /// - Then:
    ///    - the tasks are parts 1 and 2 only, whose copies hold the file's first and last 6 MiB; the Complete names
    ///      parts 1 and 2; every record has the part size 6 MiB; the item has 12 MiB
    ///
    func testTheClientsPartSizeSplitsTheFile() async throws {
        let store = RecordingTransferStore()
        let harness = try MultipartUploadHarness(
            for: self,
            options: AmplifyS3ClientOptions(multipartUploadThreshold: 100, multipartUploadPartSize: 6 * mebibyte),
            store: store
        )
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = offsetPattern(Int(12 * mebibyte))
        let local = try harness.locals.file("video.mov", holding: bytes)

        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        XCTAssertEqual(Set(harness.transport.madeTags), [operation.partTag(1), operation.partTag(2)])
        let first = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        let second = try XCTUnwrap(harness.requests[operation.partTag(2)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: first), bytes.prefix(Int(6 * mebibyte)))
        XCTAssertEqual(try Data(contentsOf: second), bytes.suffix(Int(6 * mebibyte)))
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let result = try await boundedValue(of: operation)

        let complete = try XCTUnwrap(harness.s3.inputs("CompleteMultipartUpload", as: CompleteMultipartUploadInput.self).first)
        XCTAssertEqual(complete.multipartUpload?.parts?.map(\.partNumber), [1, 2])
        let records = await store.upserts
        XCTAssertFalse(records.isEmpty)
        XCTAssertEqual(Set(records.map(\.partSize)), [6 * mebibyte])
        XCTAssertEqual(result.item.size, 12 * mebibyte)
        harness.s3.assertConsumed()
    }

    // MARK: - The parts

    /// Each part's task sends a copy of its own bytes of the file, staged in the scope's staging directory, and each
    /// copy goes once S3 has its part.
    ///
    /// - Given: a client whose threshold is 100 bytes, and a local file of 5 MiB and 100 bytes in a pattern whose period
    ///   divides no mebibyte, so that a slice cut at a wrong offset shows
    /// - When:
    ///    - it uploads the file, and both parts' tasks complete
    /// - Then:
    ///    - while they run, part 1's copy holds the file's first 5 MiB and part 2's its last 100 bytes, each in the
    ///      staging directory under its tag; once the upload completes the staging directory is empty
    ///
    func testEachPartSendsACopyOfItsOwnBytes() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let bytes = offsetPattern(Int(5 * mebibyte) + 100)
        let local = try harness.locals.file("video.mov", holding: bytes)

        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()

        let first = try XCTUnwrap(harness.requests[operation.partTag(1)]?.upload?.file)
        let second = try XCTUnwrap(harness.requests[operation.partTag(2)]?.upload?.file)
        XCTAssertEqual(try Data(contentsOf: first), bytes.prefix(Int(5 * mebibyte)))
        XCTAssertEqual(try Data(contentsOf: second), bytes.suffix(100))
        XCTAssertEqual(harness.stagedFiles, [first.lastPathComponent, second.lastPathComponent].sorted())
        XCTAssertEqual(first.lastPathComponent, "\(operation.transferID).1.1.part")
        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)
        await harness.coordinator.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.stagedFiles, [])
        harness.s3.assertConsumed()
    }

    /// A part's copy runs on the blocking-I/O queue a step at a time, and asks before each step whether its machine
    /// still wants it: one it no longer wants stops there, and leaves no file.
    ///
    /// - Given: transfers whose machines want the copy of part 1's first attempt for every ask, for one ask, and for
    ///   none, and a local file of 9 MiB in a pattern whose period divides no mebibyte
    /// - When:
    ///    - the coordinator copies the whole file as each one's part 1
    /// - Then:
    ///    - wanted for every ask, it asks twice, before steps of 8 MiB and 1 MiB, and its copy holds the file's bytes;
    ///      wanted for one, it asks twice and stops after the first step; wanted for none, it asks once and copies
    ///      nothing; the last two come back `.cancelled`, with no file left
    ///
    func testAPartsCopyStopsBeforeAStepItsMachineNoLongerWants() async throws {
        let harness = try MultipartUploadHarness(for: self)
        let bytes = offsetPattern(Int(9 * mebibyte))
        let local = try harness.locals.file("video.mov", holding: bytes)
        let slice = MultipartUploadMachine.PartSlice(
            source: local,
            offset: 0,
            length: Int64(bytes.count),
            attributes: try UploadSource.inspect(local)
        )
        let coordinator = harness.coordinator

        for (wanted, asks) in [(Int.max, 2), (1, 2), (0, 1)] {
            let machine = CopyingMachine(wanted: wanted)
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
            let tag = TaskTag(transfer: machine.id, part: 1, attempt: 1)
            let file = harness.staging.partFile(for: tag)

            let outcome = await TransferCoordinator.perform(.slice(tag, slice, harness.staging), on: coordinator)
            await coordinator.blockingIO.flush()

            XCTAssertEqual(machine.asks.count, asks, "wanted for \(wanted)")
            switch outcome {
            case .multipart(.sliced(let sliced, let copy)) where wanted == .max:
                XCTAssertEqual(sliced, tag)
                XCTAssertEqual(copy, file)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
                try FileManager.default.removeItem(at: file)
            case .multipart(.sliceFailed(let failed, let error)) where wanted < .max:
                XCTAssertEqual(failed, tag)
                XCTAssertEqual((error as? S3Error)?.caseName, "cancelled", "\(error)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "wanted for \(wanted)")
            default:
                XCTFail("Unexpected \(outcome) when wanted for \(wanted)")
            }
            coordinator.inbox.yield(.command(machine.id, .cancel, sender: handle))
            await harness.quiesce()
            withExtendedLifetime(handle) {}
        }
    }

    /// Progress counts the bytes S3 has and those the running parts have sent, out of the file's size.
    ///
    /// - Given: an upload of a file of 5 MiB and 100 bytes, in two parts whose tasks run
    /// - When:
    ///    - part 1's task reports 1 MiB, then completes; part 2's completes; the Complete returns
    /// - Then:
    ///    - the snapshots show 1 MiB, then 5 MiB, in progress; then every byte completed
    ///
    func testProgressCountsThePartsBytesOutOfTheFilesSize() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete()
        let size = 5 * mebibyte + 100
        let local = try harness.locals.file("video.mov", size: size)
        let operation = harness.client.uploadFile(path: .fromString("public/video.mov"), local: local)
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 0, totalBytes: size, state: .inProgress))

        harness.transport.emit(.progress(operation.partTag(1), bytes: mebibyte, total: 5 * mebibyte))
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: mebibyte, totalBytes: size, state: .inProgress))
        harness.upload(1, of: operation)
        await harness.coordinator.quiesce()
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 5 * mebibyte, totalBytes: size, state: .inProgress))
        harness.upload(2, of: operation)
        _ = try await boundedValue(of: operation)

        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: size, totalBytes: size, state: .completed))
        harness.s3.assertConsumed()
    }

    // MARK: - The value

    /// The value's item has the ETag and version ID from CompleteMultipartUpload's output, and the rest from the
    /// request: S3 returns no date, content type or metadata.
    ///
    /// - Given: a client whose CompleteMultipartUpload returns the ETag `"3858f62230ac3c915f300c664312c11f-2"` and the
    ///   version ID `version-2`, and a local file of 5 MiB and 100 bytes
    /// - When:
    ///    - it uploads the file to `public/video.mov` as `video/quicktime` with the metadata `camera: X100`, and both
    ///      parts complete
    /// - Then:
    ///    - the item has the key, the file's size, that ETag with its quotes, the content type, the metadata and that
    ///      version ID, and no date
    ///
    func testTheValueIsTheObjectFromTheCompleteOutput() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptComplete(eTag: "\"3858f62230ac3c915f300c664312c11f-2\"", versionID: "version-2")
        let local = try harness.locals.file("video.mov", size: 5 * mebibyte + 100)
        let operation = harness.client.uploadFile(
            path: .fromString("public/video.mov"),
            local: local,
            options: S3UploadFileOptions(metadata: ["camera": "X100"], contentType: "video/quicktime")
        )
        await harness.coordinator.quiesce()

        harness.upload(1, of: operation)
        harness.upload(2, of: operation)
        let result = try await boundedValue(of: operation)

        XCTAssertEqual(result.item, S3Item(
            path: "public/video.mov",
            size: 5 * mebibyte + 100,
            eTag: "\"3858f62230ac3c915f300c664312c11f-2\"",
            contentType: "video/quicktime",
            metadata: ["camera": "X100"],
            versionID: "version-2"
        ))
        let create = try XCTUnwrap(harness.s3.inputs("CreateMultipartUpload", as: CreateMultipartUploadInput.self).first)
        XCTAssertEqual(create.bucket, "my-app-bucket")
        XCTAssertEqual(create.key, "public/video.mov")
        XCTAssertEqual(create.contentType, "video/quicktime")
        XCTAssertEqual(create.metadata, ["camera": "X100"])
        XCTAssertNil(create.serverSideEncryption)
        harness.s3.assertConsumed()
    }
}

// MARK: - A machine that wants a copy

/// Counts the coordinator's asks whether a part's copy is still wanted, and answers yes to the first `wanted`.
///
/// - Note: `@unchecked Sendable`: `asked` is only touched while holding `lock`.
private final class CopyAsks: @unchecked Sendable {
    private let lock = NSLock()
    private let wanted: Int
    private var asked = 0

    init(wanted: Int) {
        self.wanted = wanted
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func ask() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asked += 1
        return asked <= wanted
    }
}

/// A transfer that wants a part's copy as `asks` answers, and finishes cancelled when cancelled.
private struct CopyingMachine: TransferMachine {
    let id = TransferID.new()
    let asks: CopyAsks
    var finished = false

    init(wanted: Int) {
        self.asks = CopyAsks(wanted: wanted)
    }

    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: finished ? .cancelled : .waiting)
    }

    var deadline: UInt64? {
        nil
    }

    func wantsCopy(for tag: TaskTag) -> Bool {
        asks.ask()
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        guard case .command(.cancel) = event, !finished else {
            return []
        }
        finished = true
        return [.finish(.failure(UploadMachine.cancelled))]
    }
}
