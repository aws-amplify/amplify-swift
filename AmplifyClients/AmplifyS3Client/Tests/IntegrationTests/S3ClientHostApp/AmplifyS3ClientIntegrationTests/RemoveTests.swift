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

final class RemoveTests: XCTestCase {

    /// `remove` deletes an object that `putObject` stored, so `getProperties` no longer finds it.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, which `getProperties` finds
    /// - When:
    ///    - `remove` is called for its key
    /// - Then:
    ///    - the item has the key as its path
    ///    - `getProperties` for the key then throws `.notFound`, with status 404 and the SDK's `NotFound` code
    ///
    func testRemoveDeletesTheObject() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "remove.txt"
        try await put(Data("remove deletes this object.".utf8), at: key, with: client)
        let stored = try await client.getProperties(path: .fromString(key))
        XCTAssertEqual(stored.path, key)

        let item = try await client.remove(path: .fromString(key))

        XCTAssertEqual(item.path, key)
        await assertNotFound(key, with: client)
    }

    /// Removing a key that never existed succeeds: S3 answers it as it answers a key it removed.
    ///
    /// - Given: a key under a new, empty prefix
    /// - When:
    ///    - `remove` is called for it
    /// - Then:
    ///    - it returns an item with the key as its path
    ///    - `getProperties` for the key still throws `.notFound`
    ///
    func testRemovingAKeyThatNeverExistedSucceeds() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "never-existed.txt"

        let item = try await client.remove(path: .fromString(key))

        XCTAssertEqual(item.path, key)
        await assertNotFound(key, with: client)
    }

    // MARK: - Helpers

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Stores `data` at `key` as "text/plain" with `s3Client`. Its deletion is registered first, so it runs when the
    /// test ends, whether the test passes or fails.
    private func put(_ data: Data, at key: String, with client: AmplifyS3Client) async throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
        _ = try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(data),
            bucket: bucket,
            contentType: "text/plain",
            key: key
        ))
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
