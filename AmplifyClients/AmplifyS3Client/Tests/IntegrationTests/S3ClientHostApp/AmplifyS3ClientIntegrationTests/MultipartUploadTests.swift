//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import ClientRuntime
import CryptoKit
import Foundation
import Smithy
import SmithyHTTPAPI
import XCTest

/// `uploadFile` as a multipart upload against the test bucket: three parts, pause and resume, a cancel that leaves no
/// upload, server-side encryption, with the multipart ETag S3 makes for each, and non-ASCII metadata values. Each test
/// registers the abort of any multipart upload S3 still lists under its prefix, and the removal of its object, before
/// it uploads, so both run when it ends, whether it passes or fails.
final class MultipartUploadTests: XCTestCase {

    private let mebibyte = 1_024 * 1_024

    // MARK: - Parts

    /// A file of 12 MiB goes up in three parts, of 5, 5 and 2 MiB, which S3 joins in order.
    ///
    /// - Given: a client with the default threshold and part size, 5 MiB, and a local file of 12 MiB in a pattern whose
    ///   period divides no mebibyte, so that a part cut at a wrong offset shows
    /// - When:
    ///    - `uploadFile` uploads it as `video/mp4` with the metadata `color: blue`, then `getProperties` reads the
    ///      object and `downloadData` downloads it
    /// - Then:
    ///    - the item has the key, 12 MiB, the content type, the metadata and an ETag that names three parts; the object
    ///      has the same size, ETag and version ID, the content type and the metadata, and the file's bytes; the final
    ///      snapshot is every byte, completed
    ///
    func testAFileOf12MiBGoesUpInThreeParts() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "multipart.mp4"
        try cleanUp(key, under: prefix, with: client)
        let bytes = makeBytes(12 * mebibyte)
        let local = try makeLocalFile(bytes)

        let operation = client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(metadata: ["color": "blue"], contentType: "video/mp4")
        )
        let result = try await operation.value
        let properties = try await client.getProperties(path: .fromString(key))
        let downloaded = try await client.downloadData(path: .fromString(key)).value

        XCTAssertEqual(result.item.path, key)
        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(result.item.contentType, "video/mp4")
        XCTAssertEqual(result.item.metadata, ["color": "blue"])
        XCTAssertEqual(result.item.eTag?.hasSuffix("-3\""), true, "\(String(describing: result.item.eTag))")
        XCTAssertEqual(properties.size, Int64(bytes.count))
        XCTAssertEqual(properties.eTag, result.item.eTag)
        XCTAssertEqual(properties.versionID, result.item.versionID)
        XCTAssertEqual(properties.contentType, "video/mp4")
        XCTAssertEqual(properties.metadata["color"], "blue")
        XCTAssertEqual(downloaded.data, bytes)
        let final = await finalSnapshot(of: operation)
        XCTAssertEqual(final, S3TransferProgress(transferredBytes: Int64(bytes.count), totalBytes: Int64(bytes.count), state: .completed))
    }

    /// A multipart upload paused once bytes are sent resumes, sends the parts S3 doesn't have yet, and completes with
    /// the whole file.
    ///
    /// - Given: a local file of 12 MiB
    /// - When:
    ///    - `uploadFile` starts, is paused once its progress shows bytes, and resumed once it shows `.paused`
    /// - Then:
    ///    - the value has the file's size, and the object downloaded has its bytes and the item's ETag; the test is
    ///      skipped if the upload completed before it paused, and fails if it failed or was cancelled first
    ///
    func testAPausedMultipartUploadResumesAndCompletes() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "paused.bin"
        try cleanUp(key, under: prefix, with: client)
        let bytes = makeBytes(12 * mebibyte)
        let local = try makeLocalFile(bytes)

        let operation = client.uploadFile(path: .fromString(key), local: local)
        guard try await snapshot(of: operation, where: { $0.transferredBytes > 0 }) != nil else {
            throw XCTSkip("The upload finished before it could be paused.")
        }
        operation.pause()
        guard try await snapshot(of: operation, where: { $0.state == .paused }) != nil else {
            throw XCTSkip("The upload finished before it paused.")
        }
        operation.resume()
        let result = try await boundedValue(of: operation)
        let downloaded = try await client.downloadData(path: .fromString(key)).value

        XCTAssertEqual(result.item.size, Int64(bytes.count))
        XCTAssertEqual(downloaded.data, bytes)
        XCTAssertEqual(downloaded.item.eTag, result.item.eTag)
    }

    /// A cancelled multipart upload is aborted, so S3 keeps no parts of it, and stores no object.
    ///
    /// - Given: a local file of 12 MiB
    /// - When:
    ///    - `uploadFile` starts, and is cancelled once its progress shows bytes
    /// - Then:
    ///    - the value throws `.cancelled`; `getProperties` throws `.notFound`, and S3 soon lists no multipart upload
    ///      under the test's prefix. The test is skipped if the upload completed before the cancel; a test role that
    ///      may not list multipart uploads, as under the Gen1 backend, skips only the last check
    ///
    func testACancelledMultipartUploadLeavesNoUpload() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "cancelled.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(makeBytes(12 * mebibyte))

        let operation = client.uploadFile(path: .fromString(key), local: local)
        guard try await snapshot(of: operation, where: { $0.transferredBytes > 0 }) != nil else {
            throw XCTSkip("The upload finished before it could be cancelled.")
        }
        operation.cancel()
        do {
            let result = try await boundedValue(of: operation)
            // A cancel while CompleteMultipartUpload is in flight lets it decide.
            throw XCTSkip("The upload completed before the cancel could stop it: \(result.item.path)")
        } catch let error as S3Error {
            guard case .cancelled = error else {
                return XCTFail("Expected .cancelled, not \(error)")
            }
        }

        do {
            let item = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound, not \(item)")
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)")
            }
        }
        // Last: a role that may not list multipart uploads skips here.
        let left = try await uploadsLeft(under: prefix, with: client)
        XCTAssertEqual(left, [], "S3 still lists the cancelled upload, so its abort failed; can the test role s3:AbortMultipartUpload?")
    }

    // MARK: - Server-side encryption

    /// An upload with SSE-S3 at or below the threshold is one part, and S3 stores the object encrypted with AES256.
    ///
    /// - Given: a local file of 64 KiB, below the default threshold
    /// - When:
    ///    - `uploadFile` uploads it with `.aes256`, then `s3Client` reads the object's headers
    /// - Then:
    ///    - the object has the file's size, `AES256`, and the item's ETag, which names one part
    ///
    func testAnUploadWithSSES3IsOnePartEncryptedWithAES256() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "sse-s3.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(makeBytes(64 * 1_024))

        let result = try await client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(serverSideEncryption: .aes256)
        ).value
        let head = try await headObject(key, with: client)

        XCTAssertEqual(head.contentLength, 64 * 1_024)
        XCTAssertEqual(head.serverSideEncryption, .aes256)
        XCTAssertEqual(head.eTag, result.item.eTag)
        XCTAssertEqual(result.item.eTag?.hasSuffix("-1\""), true, "\(String(describing: result.item.eTag))")
    }

    /// An empty file with SSE-S3 goes up as one empty part, which S3 takes: an upload with server-side encryption is
    /// multipart whatever its size. S3 encrypts every new object with SSE-S3 by default, so `AES256` alone doesn't
    /// show the route; the ETag, which names one part, does.
    ///
    /// - Given: an empty local file
    /// - When:
    ///    - `uploadFile` uploads it with `.aes256`, then `s3Client` reads the object's headers
    /// - Then:
    ///    - the item and the object have no bytes, the object `AES256`, and both the item's ETag, which names one part
    ///
    func testAnEmptyUploadWithSSES3IsOneEmptyPart() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "empty.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(Data())

        let result = try await client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(serverSideEncryption: .aes256)
        ).value
        let head = try await headObject(key, with: client)

        XCTAssertEqual(result.item.size, 0)
        XCTAssertEqual(head.contentLength, 0)
        XCTAssertEqual(head.serverSideEncryption, .aes256)
        XCTAssertEqual(result.item.eTag?.hasSuffix("-1\""), true, "\(String(describing: result.item.eTag))")
        XCTAssertEqual(head.eTag, result.item.eTag)
    }

    /// An upload with SSE-KMS and the AWS managed key is stored encrypted with KMS.
    ///
    /// - Given: a local file of 64 KiB
    /// - When:
    ///    - `uploadFile` uploads it with `.awsKMS`, then `s3Client` reads the object's headers
    /// - Then:
    ///    - the object has `aws:kms` and names the key it is encrypted with
    ///
    func testAnUploadWithSSEKMSIsEncryptedWithKMS() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "sse-kms.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(makeBytes(64 * 1_024))

        _ = try await client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(serverSideEncryption: .awsKMS)
        ).value
        let head = try await headObject(key, with: client)

        XCTAssertEqual(head.serverSideEncryption, .awsKms)
        XCTAssertNotNil(head.ssekmsKeyId)
    }

    /// An upload with SSE-KMS and a customer managed key is stored encrypted with that key. Only backend (a) has one.
    ///
    /// - Given: a customer managed KMS key on which the test role has `kms:GenerateDataKey` and `kms:Decrypt`, which
    ///   any multipart upload with the key needs, and a local file of 64 KiB; the test is skipped without such a key
    /// - When:
    ///    - `uploadFile` uploads it with `.awsKMS(keyID:)` and the key, then `s3Client` reads the object's headers
    /// - Then:
    ///    - the object has `aws:kms`, and its key's ARN names the key
    ///
    func testAnUploadWithSSEKMSAndACustomerManagedKeyIsEncryptedWithIt() async throws {
        guard let keyID = try S3IntegrationEnvironment.shared().customerManagedKeyID else {
            throw XCTSkip("Needs a customer managed KMS key, which the Gen1 test backend does not have.")
        }
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "sse-kms-customer.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(makeBytes(64 * 1_024))

        _ = try await client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(serverSideEncryption: .awsKMS(keyID: keyID))
        ).value
        let head = try await headObject(key, with: client)

        XCTAssertEqual(head.serverSideEncryption, .awsKms)
        XCTAssertEqual(head.ssekmsKeyId?.contains(keyID), true, "\(String(describing: head.ssekmsKeyId))")
    }

    /// The ETag S3 gives a multipart upload's object is the MD5 of its parts' 16-byte ETag digests, in part order, then
    /// "-" and the parts' count: the client computes it to check the object HeadObject finds after a Complete that S3
    /// answered with `NoSuchUpload`. AWS doesn't document it for each encryption, so this checks it for each.
    ///
    /// - Given: for no encryption, SSE-S3 and SSE-KMS with the AWS managed key, a multipart upload made with `s3Client`
    /// - When:
    ///    - a part of 5 MiB and one of 1 byte are uploaded, and the upload is completed
    /// - Then:
    ///    - each Complete's ETag, quotes trimmed, is the MD5 of the two parts' ETag digests, then "-2"; the test attaches
    ///      every part's and object's ETag
    ///
    func testTheMultipartETagFormulaHoldsForEachEncryption() async throws {
        let client = try makeClient()
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let prefix = S3IntegrationEnvironment.makePrefix()
        let parts = [makeBytes(5 * mebibyte), makeBytes(1)]
        let encryptions: [(String, S3ClientTypes.ServerSideEncryption?)] = [("none", nil), ("sse-s3", .aes256), ("sse-kms", .awsKms)]
        var seen: [String] = []

        for (name, encryption) in encryptions {
            let key = prefix + "etag-\(name).bin"
            try cleanUp(key, under: prefix, with: client)
            let created = try await client.s3Client.createMultipartUpload(input: CreateMultipartUploadInput(
                bucket: bucket,
                key: key,
                serverSideEncryption: encryption
            ))
            let uploadId = try XCTUnwrap(created.uploadId, name)
            var completed: [S3ClientTypes.CompletedPart] = []
            for (index, bytes) in parts.enumerated() {
                let part = try await client.s3Client.uploadPart(input: UploadPartInput(
                    body: .data(bytes),
                    bucket: bucket,
                    key: key,
                    partNumber: index + 1,
                    uploadId: uploadId
                ))
                completed.append(S3ClientTypes.CompletedPart(eTag: part.eTag, partNumber: index + 1))
            }
            let output = try await client.s3Client.completeMultipartUpload(input: CompleteMultipartUploadInput(
                bucket: bucket,
                key: key,
                multipartUpload: S3ClientTypes.CompletedMultipartUpload(parts: completed),
                uploadId: uploadId
            ))

            let expected = multipartETag(of: completed.map { $0.eTag ?? "" })
            seen.append("\(name): parts \(completed.map { $0.eTag ?? "none" }), object \(output.eTag ?? "none")")
            XCTAssertNotNil(expected, "\(name): a part's ETag isn't the hex of an MD5: \(completed.map(\.eTag))")
            XCTAssertEqual(output.eTag.map(unquoted), expected, name)
        }
        let record = XCTAttachment(string: seen.joined(separator: "\n"))
        record.name = "Multipart ETags by encryption"
        record.lifetime = .keepAlways
        add(record)
    }

    // MARK: - Metadata

    /// A multipart upload sends its metadata as headers of its CreateMultipartUpload, a value that isn't printable
    /// ASCII as an RFC 2047 encoded word, which S3 decodes; sent as given, URLSession would put "Zürich" on the wire as
    /// Latin-1 and "東京" as nothing. Each comes back as S3 returns it, verbatim or RFC 2047-encoded, and the test
    /// records which (Q9).
    ///
    /// - Given: a local file of 6 MiB, over the threshold
    /// - When:
    ///    - `uploadFile` uploads it with the metadata `city: Zürich` and `tokyo: 東京`, then `getProperties` reads the
    ///      object
    /// - Then:
    ///    - the item has the metadata as given; the object's `city` is "Zürich" and its `tokyo` "東京", either one
    ///      verbatim or an RFC 2047 encoding of it, and the test attaches the values S3 returned
    ///
    func testAMultipartUploadStoresANonASCIIMetadataValue() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "metadata.bin"
        try cleanUp(key, under: prefix, with: client)
        let local = try makeLocalFile(makeBytes(6 * mebibyte))
        let metadata = ["city": "Zürich", "tokyo": "東京"]

        let result = try await client.uploadFile(
            path: .fromString(key),
            local: local,
            options: S3UploadFileOptions(metadata: metadata)
        ).value
        let properties = try await client.getProperties(path: .fromString(key))

        XCTAssertEqual(result.item.metadata, metadata)
        let city = try XCTUnwrap(properties.metadata["city"])
        let tokyo = try XCTUnwrap(properties.metadata["tokyo"])
        // For the metadata-encoding question (Q9): how a value sent RFC 2047-encoded in a Create's header comes back.
        let record = XCTAttachment(
            string: "getProperties returned the multipart metadata values \"Zürich\" as: \(city), and \"東京\" as: \(tokyo)"
        )
        record.name = "Non-ASCII multipart metadata round trip"
        record.lifetime = .keepAlways
        add(record)
        XCTAssertTrue(city == "Zürich" || decodingRFC2047(city) == "Zürich", "S3 returned \(city)")
        XCTAssertTrue(tokyo == "東京" || decodingRFC2047(tokyo) == "東京", "S3 returned \(tokyo)")
    }

    /// S3 decodes an RFC 2047 encoded word in a metadata header before it stores the value, which a multipart upload's
    /// Create counts on. The Q9 round trip can't show it, since S3 may return a decoded value B-encoded, as the client
    /// sent it; a Q-encoded word, sent with `s3Client`, does: it comes back decoded, not as the word sent.
    ///
    /// - Given: the metadata `city` as a Q-encoded word of "Zürich" that encodes its "Z" too,
    ///   `=?UTF-8?Q?=5A=C3=BCrich?=`, which no encoding S3 returns would give back
    /// - When:
    ///    - `s3Client` puts a 1-byte object with it, then reads the object's headers
    /// - Then:
    ///    - the object's `city` is "Zürich", verbatim or RFC 2047-encoded, and not the Q word sent; the test attaches
    ///      the value S3 returned
    ///
    func testS3DecodesAnRFC2047EncodedMetadataValue() async throws {
        let client = try makeClient()
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "decoded.bin"
        try cleanUp(key, under: prefix, with: client)
        let sent = "=?UTF-8?Q?=5A=C3=BCrich?="

        _ = try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(Data("x".utf8)),
            bucket: bucket,
            key: key,
            metadata: ["city": sent]
        ))
        let head = try await headObject(key, with: client)

        let city = try XCTUnwrap(head.metadata?["city"])
        let record = XCTAttachment(string: "HeadObject returned the metadata value sent as \(sent) as: \(city)")
        record.name = "RFC 2047 decoding of a metadata header"
        record.lifetime = .keepAlways
        add(record)
        XCTAssertNotEqual(city, sent, "S3 stored the encoded word as sent, so it doesn't decode RFC 2047")
        XCTAssertTrue(city == "Zürich" || decodingRFC2047(city) == "Zürich", "S3 returned \(city)")
    }

    /// S3 counts an RFC 2047-encoded metadata value at its encoded size against its 2 KB limit, so a multipart upload
    /// refuses metadata over 2 KB as its Create sends it, before any request, while one PUT, which sends the UTF-8,
    /// takes the same metadata.
    ///
    /// - Given: the metadata `description` of 560 "東": 1,691 bytes of UTF-8, and 2,263 as the encoded word a
    ///   multipart upload sends
    /// - When:
    ///    - `s3Client` sends a CreateMultipartUpload with the encoded word; `uploadFile` uploads a file of 6 MiB with
    ///      the metadata, then one of 10 bytes
    /// - Then:
    ///    - S3 refuses the Create with HTTP 400 `MetadataTooLarge`; the 6 MiB upload throws `.validation`; the 10-byte
    ///      one, one PUT, succeeds, and `getProperties` returns the value, verbatim or RFC 2047-encoded
    ///
    func testS3CountsAnEncodedMetadataValueAtItsEncodedSize() async throws {
        let client = try makeClient()
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let prefix = S3IntegrationEnvironment.makePrefix()
        let key = prefix + "metadata-size.bin"
        try cleanUp(key, under: prefix, with: client)
        let value = String(repeating: "東", count: 560)
        let encoded = "=?UTF-8?B?" + Data(value.utf8).base64EncodedString() + "?="
        XCTAssertEqual("description".utf8.count + encoded.utf8.count, 2_263)
        let large = try makeLocalFile(makeBytes(6 * mebibyte))
        let small = try makeLocalFile(makeBytes(10))

        do {
            let output = try await client.s3Client.createMultipartUpload(input: CreateMultipartUploadInput(
                bucket: bucket,
                key: key,
                metadata: ["description": encoded]
            ))
            // `cleanUp` aborts it. S3 counting the decoded value would let the client count the UTF-8.
            XCTFail("S3 took 2,263 bytes of encoded metadata: upload \(String(describing: output.uploadId))")
        } catch {
            XCTAssertEqual((error as? HTTPError)?.httpResponse.statusCode, .badRequest, "\(error)")
            XCTAssertEqual((error as? ServiceError)?.typeName, "MetadataTooLarge", "\(error)")
        }
        do {
            let result = try await client.uploadFile(
                path: .fromString(key),
                local: large,
                options: S3UploadFileOptions(metadata: ["description": value])
            ).value
            XCTFail("Expected .validation, not an upload of \(result.item.path)")
        } catch let error as S3Error {
            guard case .validation = error else {
                return XCTFail("Expected .validation, not \(error)")
            }
        }
        let result = try await client.uploadFile(
            path: .fromString(key),
            local: small,
            options: S3UploadFileOptions(metadata: ["description": value])
        ).value
        let properties = try await client.getProperties(path: .fromString(key))

        XCTAssertEqual(result.item.metadata, ["description": value])
        let stored = try XCTUnwrap(properties.metadata["description"])
        XCTAssertTrue(stored == value || decodingRFC2047(stored) == value, "S3 returned \(stored.prefix(40))…")
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Registers the abort of each multipart upload S3 lists under `prefix`, and then the removal of `key`, with
    /// `s3Client`, before anything is uploaded there, so both run when the test ends, whether it passes or fails: the
    /// aborts first, so a removal that throws can't skip them. A role that may not list multipart uploads leaves them
    /// to the bucket's lifecycle rule.
    private func cleanUp(_ key: String, under prefix: String, with client: AmplifyS3Client) throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            let listed = try? await client.s3Client.listMultipartUploads(input: ListMultipartUploadsInput(bucket: bucket, prefix: prefix))
            for upload in listed?.uploads ?? [] {
                _ = try? await client.s3Client.abortMultipartUpload(input: AbortMultipartUploadInput(
                    bucket: bucket,
                    key: upload.key,
                    uploadId: upload.uploadId
                ))
            }
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// The keys of the multipart uploads S3 lists under `prefix`, once it lists none or `timeout` seconds have passed:
    /// the abort follows the cancel.
    ///
    /// - Throws: `XCTSkip` if the test role may not list multipart uploads.
    private func uploadsLeft(under prefix: String, with client: AmplifyS3Client, timeout: TimeInterval = 30) async throws -> [String] {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let listed: ListMultipartUploadsOutput
            do {
                listed = try await client.s3Client.listMultipartUploads(input: ListMultipartUploadsInput(bucket: bucket, prefix: prefix))
            } catch let error as HTTPError where error.httpResponse.statusCode == .forbidden {
                throw XCTSkip("The test role may not list multipart uploads (s3:ListBucketMultipartUploads), so the abort can't be checked.")
            }
            let keys = (listed.uploads ?? []).compactMap(\.key)
            if keys.isEmpty || Date() >= deadline {
                return keys
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func headObject(_ key: String, with client: AmplifyS3Client) async throws -> HeadObjectOutput {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        return try await client.s3Client.headObject(input: HeadObjectInput(bucket: bucket, key: key))
    }

    /// A new file holding `bytes`, in a new directory whose removal is registered at once, so it runs when the test
    /// ends, whether the test passes or fails.
    private func makeLocalFile(_ bytes: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3-client-integ-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("upload.bin", isDirectory: false)
        try bytes.write(to: file)
        return file
    }

    /// Iterates `operation`'s progress until a snapshot meets `condition`, and returns it; `nil` if the upload
    /// completes first. One that fails or is cancelled first throws its error, so that the test fails instead of
    /// skipping.
    private func snapshot(
        of operation: S3Operation<S3UploadResult>,
        where condition: (S3TransferProgress) -> Bool
    ) async throws -> S3TransferProgress? {
        for await snapshot in operation.progress {
            if condition(snapshot) {
                return snapshot
            }
            if [.completed, .failed, .cancelled].contains(snapshot.state) {
                break
            }
        }
        _ = try await boundedValue(of: operation)
        return nil
    }

    /// `operation`'s value, or a test failure once `timeout` seconds pass without it, so that an upload a regression
    /// leaves paused or waiting fails its test instead of holding the job until CI stops it.
    private func boundedValue(of operation: S3Operation<S3UploadResult>, timeout: TimeInterval = 300) async throws -> S3UploadResult {
        try await withThrowingTaskGroup(of: S3UploadResult?.self) { group in
            group.addTask {
                try await operation.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else {
                XCTFail("The upload had no result after \(timeout) s")
                throw TimedOut()
            }
            return value
        }
    }

    /// `operation`'s last snapshot, once it has ended.
    private func finalSnapshot(of operation: S3Operation<S3UploadResult>) async -> S3TransferProgress? {
        var last: S3TransferProgress?
        for await snapshot in operation.progress {
            last = snapshot
        }
        return last
    }

    /// The ETag S3 gives the object of a multipart upload of parts with `eTags`, computed apart from the client's: the
    /// MD5 of their 16-byte digests, then "-" and their count; `nil` if an ETag isn't the hex of an MD5.
    private func multipartETag(of eTags: [String]) -> String? {
        var digests = Data()
        for eTag in eTags {
            let hex = Array(unquoted(eTag).utf8)
            guard hex.count == 32 else {
                return nil
            }
            for index in stride(from: 0, to: 32, by: 2) {
                guard let byte = UInt8(String(decoding: hex[index ..< index + 2], as: UTF8.self), radix: 16) else {
                    return nil
                }
                digests.append(byte)
            }
        }
        let hash = Insecure.MD5.hash(data: digests).map { String(format: "%02x", $0) }.joined()
        return "\(hash)-\(eTags.count)"
    }

    private func unquoted(_ eTag: String) -> String {
        eTag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// `count` bytes in a pattern of period 251, a prime, which divides no mebibyte, part size or copy step: bytes
    /// read from an offset a whole number of those away from the right one differ from the right ones.
    private func makeBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0 ..< count {
                buffer[index] = UInt8(truncatingIfNeeded: index % 251)
            }
        }
        return data
    }
}

/// A bounded wait ran out.
private struct TimedOut: Error {}
