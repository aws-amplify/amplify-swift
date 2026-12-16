//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import ClientRuntime
import Foundation
import Smithy
import SmithyHTTPAPI
import XCTest

final class CopyTests: XCTestCase {

    /// A key with characters the copy source must escape is copied as given: the copy has the source's bytes, size,
    /// content type and metadata.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, with a content type and two metadata
    ///   entries, at a key with a space, "+", "#", "%20", "?", "é" and an emoji
    /// - When:
    ///    - `copy` copies it to another key with the same characters, in the same bucket
    /// - Then:
    ///    - the item has the destination key, an ETag, and a last-modified date from the last hour
    ///    - `getProperties` on the copy shows the source's size, content type and metadata, and the item's ETag and
    ///      version ID, and `s3Client` reads the source's bytes back from it; in a versioned bucket the version ID is
    ///      the copy's own, not the source's, while in the Gen1 backend's unversioned bucket both are `nil`, so there
    ///      only the unit tests check where it comes from
    ///    - the source is still there, with the ETag of its upload
    ///
    func testCopyKeepsAKeyThatNeedsEscaping() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let source = prefix + "a b+c#d%20e?f é😀.txt"
        let destination = prefix + "copy of a b+c#d%20e?f é😀.txt"
        let data = Data("copy reads this object on the server side.".utf8)
        let metadata = ["color": "blue", "camera-model": "X100"]
        let stored = try await put(data, at: source, metadata: metadata, with: client)
        deleteAtTeardown(destination, with: client)

        let item = try await client.copy(source: .fromString(source), destination: .fromString(destination))

        XCTAssertEqual(item.path, destination)
        XCTAssertNotNil(item.eTag)
        let lastModified = try XCTUnwrap(item.lastModified)
        XCTAssertLessThan(abs(lastModified.timeIntervalSinceNow), 3_600)
        let copied = try await client.getProperties(path: .fromString(destination))
        XCTAssertEqual(copied.size, Int64(data.count))
        XCTAssertEqual(copied.contentType, "text/plain")
        XCTAssertEqual(copied.metadata, metadata)
        XCTAssertEqual(copied.eTag, item.eTag)
        XCTAssertEqual(copied.versionID, item.versionID)
        // A versioned bucket gives the copy a version of its own; with versioning suspended both are "null".
        if let sourceVersion = stored.versionId, sourceVersion != "null" {
            XCTAssertNotEqual(item.versionID, sourceVersion)
            XCTAssertNotNil(item.versionID)
        }
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let output = try await client.s3Client.getObject(input: GetObjectInput(bucket: bucket, key: destination))
        let body = try await output.body?.readData()
        XCTAssertEqual(body, data)
        let original = try await client.getProperties(path: .fromString(source))
        XCTAssertEqual(original.eTag, stored.eTag)
    }

    /// Copying a key that has no object is `.notFound`, with S3's `NoSuchKey`, and makes no copy.
    ///
    /// - Given: a key under a new, empty prefix
    /// - When:
    ///    - `copy` copies it to another key under the prefix
    /// - Then:
    ///    - it throws `.notFound`, with status 404 and the code `NoSuchKey`
    ///    - `getProperties` for the destination key then throws `.notFound`
    ///
    func testCopyingAMissingSourceIsNotFound() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let destination = prefix + "copy.txt"
        deleteAtTeardown(destination, with: client)

        do {
            let item = try await client.copy(source: .fromString(prefix + "missing.txt"), destination: .fromString(destination))
            XCTFail("Expected .notFound, not \(item)")
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)")
            }
            XCTAssertEqual((error as? S3Error)?.statusCode, 404)
            XCTAssertEqual((error as? S3Error)?.s3ErrorCode, "NoSuchKey")
        }
        await assertNotFound(destination, with: client)
    }

    /// A copy onto the source is refused before it is sent, and S3 itself refuses the same request, which is what
    /// the client's check relies on.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix
    /// - When:
    ///    - `copy` copies it onto itself
    ///    - `s3Client` sends the CopyObject that `copy` would have sent: the same bucket and key, and the metadata
    ///      directive COPY
    /// - Then:
    ///    - `copy` throws `.validation` saying the source and the destination are the same object
    ///    - S3 refuses the CopyObject with 400
    ///    - `getProperties` still shows the ETag of the upload
    ///
    func testACopyOntoTheSourceIsRefused() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "self-copy.txt"
        let data = Data("copy refuses to copy this object onto itself.".utf8)
        let stored = try await put(data, at: key, metadata: [:], with: client)

        do {
            let item = try await client.copy(source: .fromString(key), destination: .fromString(key))
            XCTFail("Expected .validation, not \(item)")
        } catch {
            guard case .validation = error as? S3Error else {
                return XCTFail("Expected .validation, not \(error)")
            }
            XCTAssertEqual((error as? S3Error)?.errorDescription, "The source and the destination are the same object.")
            XCTAssertEqual(
                (error as? S3Error)?.recoverySuggestion,
                "Copy to another key or bucket. S3 copies an object onto itself only to change its metadata, storage class "
                    + "or encryption, which copy does not do."
            )
        }
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        do {
            // The key has only unreserved characters, so the copy source needs no escapes.
            _ = try await client.s3Client.copyObject(input: CopyObjectInput(
                bucket: bucket,
                copySource: "\(bucket)/\(key)",
                key: key,
                metadataDirective: .copy
            ))
            XCTFail("Expected S3 to refuse a copy onto the source")
        } catch let error as any HTTPError {
            XCTAssertEqual(error.httpResponse.statusCode, .badRequest)
        }
        let properties = try await client.getProperties(path: .fromString(key))
        XCTAssertEqual(properties.eTag, stored.eTag)
    }

    /// A folder marker, a zero-byte object whose key ends in "/", is copied to a key that ends in "/" too, and S3
    /// stores the copy at that key, with its "/".
    ///
    /// - Given: a zero-byte object stored with `s3Client.putObject` at "folder/" under a new prefix
    /// - When:
    ///    - `copy` copies it to "copied/" under the prefix
    /// - Then:
    ///    - the item's path is the prefix and "copied/"
    ///    - `s3Client` lists exactly the prefix's "copied/" and "folder/", each with its "/"
    ///
    func testAFolderMarkerIsCopiedWithItsSlash() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let marker = prefix + "folder/"
        let destination = prefix + "copied/"
        deleteAtTeardown(marker, with: client)
        deleteAtTeardown(destination, with: client)
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        _ = try await client.s3Client.putObject(input: PutObjectInput(body: .data(Data()), bucket: bucket, key: marker))

        let item = try await client.copy(source: .fromString(marker), destination: .fromString(destination))

        XCTAssertEqual(item.path, destination)
        let listed = try await client.s3Client.listObjectsV2(input: ListObjectsV2Input(bucket: bucket, prefix: prefix))
        XCTAssertEqual((listed.contents ?? []).compactMap(\.key), [destination, marker])
    }

    /// A copy to a second bucket goes to that bucket's region, and names the source's bucket.
    ///
    /// It needs a second bucket in `clientConfiguration.buckets`, and takes one in another region if there is one, so
    /// the copy also goes through that region's SDK client. The Gen1 backend has none, so there it is skipped.
    ///
    /// - Given: a second bucket in `clientConfiguration.buckets`, in another region if one is, and an object stored
    ///   with `s3Client.putObject` in the default bucket under a new prefix, with a content type and metadata
    /// - When:
    ///    - `copy` copies it to the same key in the second bucket, named with `fromOutputs`
    /// - Then:
    ///    - the item has the key, and `getProperties` in the second bucket shows the source's size, content type and
    ///      metadata, and the item's ETag
    ///
    func testCopyToASecondBucket() async throws {
        let configuration = try S3IntegrationEnvironment.shared().clientConfiguration
        let others = configuration.buckets.sorted { $0.key < $1.key }.filter { $0.value.bucketName != configuration.bucket }
        let second = others.first { $0.value.region != configuration.region } ?? others.first
        guard let second else {
            throw XCTSkip("Needs a second bucket in clientConfiguration.buckets, which the Gen1 test backend does not have.")
        }
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "copied between buckets.txt"
        let data = Data("copy writes this object to another bucket on the server side.".utf8)
        let metadata = ["color": "blue"]
        try await put(data, at: key, metadata: metadata, with: client)
        let bucket = S3Bucket.fromOutputs(name: second.key)
        // Through remove, which uses the client for the second bucket's region.
        addTeardownBlock {
            _ = try await client.remove(path: .fromString(key), options: S3RemoveOptions(bucket: bucket))
        }

        let item = try await client.copy(
            source: .fromString(key),
            destination: .fromString(key),
            options: S3CopyOptions(destinationBucket: bucket)
        )

        XCTAssertEqual(item.path, key)
        let copied = try await client.getProperties(path: .fromString(key), options: S3GetPropertiesOptions(bucket: bucket))
        XCTAssertEqual(copied.size, Int64(data.count))
        XCTAssertEqual(copied.contentType, "text/plain")
        XCTAssertEqual(copied.metadata, metadata)
        XCTAssertEqual(copied.eTag, item.eTag)
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Stores `data` at `key` in the default bucket as "text/plain" with `metadata`, with `s3Client`. Its deletion is
    /// registered first, so it runs when the test ends, whether the test passes or fails.
    @discardableResult
    private func put(
        _ data: Data,
        at key: String,
        metadata: [String: String],
        with client: AmplifyS3Client
    ) async throws -> PutObjectOutput {
        deleteAtTeardown(key, with: client)
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        return try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(data),
            bucket: bucket,
            contentType: "text/plain",
            key: key,
            metadata: metadata
        ))
    }

    /// Deletes `key` from the default bucket with `s3Client` when the test ends, whether it passes or fails.
    private func deleteAtTeardown(_ key: String, with client: AmplifyS3Client) {
        addTeardownBlock {
            let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
    }

    /// Fails unless `getProperties` throws `.notFound` for `key`, with status 404 and the SDK's `NotFound` code.
    private func assertNotFound(
        _ key: String,
        with client: AmplifyS3Client,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let item = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound, not \(item)", file: file, line: line)
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)", file: file, line: line)
            }
            XCTAssertEqual((error as? S3Error)?.statusCode, 404, file: file, line: line)
            XCTAssertEqual((error as? S3Error)?.s3ErrorCode, "NotFound", file: file, line: line)
        }
    }
}
