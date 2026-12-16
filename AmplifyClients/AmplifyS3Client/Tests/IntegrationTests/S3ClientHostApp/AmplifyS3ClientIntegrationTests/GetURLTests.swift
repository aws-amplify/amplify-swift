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

final class GetURLTests: XCTestCase {

    /// A GET URL downloads the object with URLSession.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix
    /// - When:
    ///    - `getURL` presigns a GET URL for it, and URLSession fetches the URL
    /// - Then:
    ///    - S3 answers 200 with the object's bytes, and `expiresAt` is about 15 minutes away
    ///
    func testAGetURLDownloadsTheObject() async throws {
        let client = try makeClient()
        let key = makeTestPrefix(for: client) + "download.txt"
        let data = Data("A presigned GET URL downloads this object.".utf8)
        try await put(data, at: key, with: client)

        let result = try await client.getURL(path: .fromString(key))
        let (body, response) = try await URLSession.shared.data(from: result.url)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(body, data)
        XCTAssertEqual(result.expiresAt.timeIntervalSinceNow, 900, accuracy: 60)
    }

    /// A PUT URL uploads an object with URLSession.
    ///
    /// - Given: a key under a new prefix with no object
    /// - When:
    ///    - `getURL` presigns a PUT URL for it, and URLSession uploads bytes to the URL
    /// - Then:
    ///    - S3 answers 200, and `getProperties` finds the object with the bytes' size, and `s3Client` reads back the
    ///      bytes
    ///
    func testAPutURLUploadsTheObject() async throws {
        let client = try makeClient()
        let key = makeTestPrefix(for: client) + "upload.txt"
        let data = Data("A presigned PUT URL uploads this object.".utf8)

        let result = try await client.getURL(path: .fromString(key), options: S3GetURLOptions(method: .put))
        var request = URLRequest(url: result.url)
        request.httpMethod = "PUT"
        let (_, response) = try await URLSession.shared.upload(for: request, from: data)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let item = try await client.getProperties(path: .fromString(key))
        XCTAssertEqual(item.size, Int64(data.count))
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let output = try await client.s3Client.getObject(input: GetObjectInput(bucket: bucket, key: key))
        let stored = try await output.body?.readData()
        XCTAssertEqual(stored, data)
    }

    /// An expired URL is refused with 403.
    ///
    /// - Given: an object stored under a new prefix, and a GET URL for it that is valid for 1 second
    /// - When:
    ///    - URLSession fetches the URL about 10 seconds later, so it has expired by S3's clock even if the device's
    ///      runs several seconds ahead
    /// - Then:
    ///    - S3 answers 403 with `AccessDenied` and "Request has expired", the response a later transfer retry looks for
    ///
    func testAnExpiredURLIsForbidden() async throws {
        let client = try makeClient()
        let key = makeTestPrefix(for: client) + "expired.txt"
        try await put(Data("This object outlives its URL.".utf8), at: key, with: client)

        let result = try await client.getURL(path: .fromString(key), options: S3GetURLOptions(expires: 1))
        try await Task.sleep(nanoseconds: 10_000_000_000)
        let (body, response) = try await URLSession.shared.data(from: result.url)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 403)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("<Code>AccessDenied</Code>"), text)
        XCTAssertTrue(text.contains("Request has expired"), text)
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// A new prefix, with a teardown block that removes every object under it, so a test that fails, or uploads through
    /// a URL, leaves nothing behind.
    private func makeTestPrefix(for client: AmplifyS3Client) -> String {
        let prefix = S3IntegrationEnvironment.makePrefix()
        addTeardownBlock {
            let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
            let listed = try await client.s3Client.listObjectsV2(input: ListObjectsV2Input(bucket: bucket, prefix: prefix))
            for key in listed.contents?.compactMap(\.key) ?? [] {
                _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
            }
        }
        return prefix
    }

    /// Stores `data` at `key` as "text/plain" with `s3Client`.
    private func put(_ data: Data, at key: String, with client: AmplifyS3Client) async throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        _ = try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(data),
            bucket: bucket,
            contentType: "text/plain",
            key: key
        ))
    }
}
