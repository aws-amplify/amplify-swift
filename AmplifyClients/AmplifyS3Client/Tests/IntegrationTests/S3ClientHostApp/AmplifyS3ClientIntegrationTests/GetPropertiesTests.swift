//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import Foundation
import Smithy
import XCTest

final class GetPropertiesTests: XCTestCase {

    /// `getProperties` reads back what `putObject` stored.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, with a content type and two metadata
    ///   entries, one named in mixed case
    /// - When:
    ///    - `getProperties` reads it
    /// - Then:
    ///    - the item has the key, the size, the content type, the metadata with its names in lowercase, the ETag and
    ///      version ID S3 gave the upload, and a last-modified date from the last hour
    ///
    func testGetPropertiesReadsWhatPutObjectStored() async throws {
        let environment = try S3IntegrationEnvironment.shared()
        let client = try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
        let key = S3IntegrationEnvironment.makePrefix() + "properties.txt"
        let data = Data("getProperties reads this object.".utf8)
        let stored = try await put(data, at: key, metadata: ["color": "blue", "Camera-Model": "X100"], with: client)

        let item = try await client.getProperties(path: .fromString(key))

        XCTAssertEqual(item.path, key)
        XCTAssertEqual(item.size, Int64(data.count))
        XCTAssertEqual(item.contentType, "text/plain")
        XCTAssertEqual(item.metadata, ["color": "blue", "camera-model": "X100"])
        XCTAssertNotNil(item.eTag)
        XCTAssertEqual(item.eTag, stored.eTag)
        // Both nil on the test bucket, which isn't versioned; the unit tests read x-amz-version-id from a response.
        XCTAssertEqual(item.versionID, stored.versionId)
        let lastModified = try XCTUnwrap(item.lastModified)
        XCTAssertLessThan(abs(lastModified.timeIntervalSinceNow), 3_600)
    }

    /// A key that does not exist is `.notFound`.
    ///
    /// - Given: a key under a new, empty prefix
    /// - When:
    ///    - `getProperties` reads it
    /// - Then:
    ///    - it throws `.notFound`, with status 404 and the SDK's `NotFound` code
    ///
    func testGetPropertiesOfAMissingKeyIsNotFound() async throws {
        let environment = try S3IntegrationEnvironment.shared()
        let client = try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
        let key = S3IntegrationEnvironment.makePrefix() + "missing.txt"

        do {
            let item = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound, not \(item)")
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)")
            }
            XCTAssertEqual((error as? S3Error)?.statusCode, 404)
            XCTAssertEqual((error as? S3Error)?.s3ErrorCode, "NotFound")
        }
    }

    /// An identity path reads the object under the guest's identity ID.
    ///
    /// - Given: a client with the guest's identity ID provider, and an object stored under a new prefix at
    ///   `<prefix><identity ID>/identity.txt`
    /// - When:
    ///    - `getProperties` reads `fromIdentityID { "<prefix>\($0)/identity.txt" }`
    /// - Then:
    ///    - the item has that key, with the identity ID in it, and the object's size and ETag
    ///
    func testGetPropertiesResolvesAnIdentityPath() async throws {
        let environment = try S3IntegrationEnvironment.shared()
        let client = try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration,
            options: AmplifyS3ClientOptions(identityIDProvider: environment.identityIDProvider)
        )
        let prefix = S3IntegrationEnvironment.makePrefix()
        let identityID = try await environment.identityIDProvider()
        let key = "\(prefix)\(identityID)/identity.txt"
        let data = Data("An identity path reads this object.".utf8)
        let stored = try await put(data, at: key, metadata: [:], with: client)

        let item = try await client.getProperties(path: .fromIdentityID { "\(prefix)\($0)/identity.txt" })

        XCTAssertEqual(item.path, key)
        XCTAssertEqual(item.size, Int64(data.count))
        XCTAssertEqual(item.eTag, stored.eTag)
    }

    // MARK: - Helpers

    /// Stores `data` at `key` as "text/plain" with `s3Client`. Its deletion is registered first, so it runs when the
    /// test ends, whether the test passes or fails.
    private func put(
        _ data: Data,
        at key: String,
        metadata: [String: String],
        with client: AmplifyS3Client
    ) async throws -> PutObjectOutput {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
        return try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(data),
            bucket: bucket,
            contentType: "text/plain",
            key: key,
            metadata: metadata
        ))
    }
}
