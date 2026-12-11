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

/// S3 pages at 1,000 entries, more objects than a test should write, so these listings fit on one page; the unit
/// tests cover listings of several pages.
final class ListAllTests: XCTestCase {

    /// `.include` lists every object under the prefix, nested ones too.
    ///
    /// - Given: "1.txt", "2.txt" and "3.txt" stored under a new prefix, and "sub/4.txt" under its "sub/" prefix, each
    ///   with `s3Client.putObject`
    /// - When:
    ///    - `listAll` is called for the prefix with the default options
    /// - Then:
    ///    - the result holds all four in key order, "sub/4.txt" included, each with the size and ETag of its upload, a
    ///      last-modified date from the last hour, and no content type, metadata or version ID
    ///    - it has no excluded subpaths
    ///
    func testIncludeListsEveryObject() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client)

        let result = try await client.listAll(path: .fromString(fixture.prefix))

        let prefix = fixture.prefix
        XCTAssertEqual(result.items.map(\.path), ["1.txt", "2.txt", "3.txt", "sub/4.txt"].map { prefix + $0 })
        for item in result.items {
            assertIsUpload(item, of: fixture)
            XCTAssertNil(item.contentType)
            XCTAssertEqual(item.metadata, [:])
            XCTAssertNil(item.versionId)
        }
        XCTAssertEqual(result.excludedSubpaths, [])
    }

    /// `.exclude` lists the top level: the objects directly under the prefix, and the nested prefix as an excluded
    /// subpath.
    ///
    /// - Given: the same four objects under a new prefix
    /// - When:
    ///    - `listAll` is called for the prefix with `.exclude`
    /// - Then:
    ///    - the result holds "1.txt", "2.txt" and "3.txt" in key order, each with the size and ETag of its upload, and
    ///      "<prefix>sub/" as its one excluded subpath
    ///
    func testExcludeListsTheTopLevel() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client)

        let result = try await client.listAll(
            path: .fromString(fixture.prefix),
            options: S3ListAllOptions(subpathStrategy: .exclude)
        )

        let prefix = fixture.prefix
        XCTAssertEqual(result.items.map(\.path), ["1.txt", "2.txt", "3.txt"].map { prefix + $0 })
        for item in result.items {
            assertIsUpload(item, of: fixture)
        }
        XCTAssertEqual(result.excludedSubpaths, [prefix + "sub/"])
    }

    // MARK: - Helpers

    /// What one upload stored.
    private struct Upload {
        let size: Int64
        let eTag: String?
    }

    /// A new prefix, and the uploads under it by key.
    private struct Fixture {
        let prefix: String
        let uploads: [String: Upload]
    }

    private func makeClient() throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration
        )
    }

    /// Stores "1.txt", "2.txt" and "3.txt" under a new prefix, and "sub/4.txt" under its "sub/" prefix, each as
    /// "text/plain" with `s3Client`. Each deletion is registered before its upload, so every object is removed when the
    /// test ends, whether it passes or fails.
    private func storeFixture(with client: AmplifyS3Client) async throws -> Fixture {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let prefix = S3IntegrationEnvironment.makePrefix()
        var uploads: [String: Upload] = [:]
        for name in ["1.txt", "2.txt", "3.txt", "sub/4.txt"] {
            let key = prefix + name
            let data = Data("listAll reads \(name)".utf8)
            addTeardownBlock {
                _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
            }
            let output = try await client.s3Client.putObject(input: PutObjectInput(
                body: .data(data),
                bucket: bucket,
                contentType: "text/plain",
                key: key
            ))
            uploads[key] = Upload(size: Int64(data.count), eTag: output.eTag)
        }
        return Fixture(prefix: prefix, uploads: uploads)
    }

    /// Fails unless `item` is one of the fixture's uploads, with its size and ETag, and was modified in the last hour.
    private func assertIsUpload(_ item: S3Item, of fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        guard let upload = fixture.uploads[item.path] else {
            return XCTFail("\(item.path) is not an upload of this test", file: file, line: line)
        }
        XCTAssertEqual(item.size, upload.size, file: file, line: line)
        XCTAssertNotNil(item.eTag, file: file, line: line)
        XCTAssertEqual(item.eTag, upload.eTag, file: file, line: line)
        let lastModified = item.lastModified ?? .distantPast
        XCTAssertLessThan(abs(lastModified.timeIntervalSinceNow), 3_600, file: file, line: line)
    }
}
