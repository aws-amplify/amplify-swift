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

final class ListTests: XCTestCase {

    /// With `.exclude` and a page size of 1, each page holds one entry of the top level: the three objects in turn,
    /// then the sub-prefix, since S3 counts a grouped prefix as one entry against the page size.
    ///
    /// - Given: "1.txt", "2.txt" and "3.txt" stored under a new prefix, and "sub/4.txt" under its "sub/" prefix, each
    ///   with `s3Client.putObject`
    /// - When:
    ///    - `list` walks the prefix with `.exclude` and a page size of 1, passing each page's `nextToken` to the next
    ///      call until a page has none
    /// - Then:
    ///    - it takes four pages: the first three hold "1.txt", "2.txt" and "3.txt" in turn, each with the size and ETag
    ///      of its upload, and the last holds no object and "<prefix>sub/" as its one excluded subpath
    ///    - every page but the last has a next token
    ///
    func testAPageSizeOfOneWalksTheTopLevel() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client)

        var pages: [S3ListResult] = []
        var token: String?
        repeat {
            let page = try await client.list(
                path: .fromString(fixture.prefix),
                options: S3ListOptions(subpathStrategy: .exclude, pageSize: 1, nextToken: token)
            )
            pages.append(page)
            token = page.nextToken
        } while token != nil && pages.count < 10

        let prefix = fixture.prefix
        XCTAssertEqual(pages.map { $0.items.map(\.path) }, [[prefix + "1.txt"], [prefix + "2.txt"], [prefix + "3.txt"], []])
        XCTAssertEqual(pages.map(\.excludedSubpaths), [[], [], [], [prefix + "sub/"]])
        XCTAssertEqual(pages.map(\.hasNextPage), [true, true, true, false])
        for item in pages.flatMap(\.items) {
            assertIsUpload(item, of: fixture)
        }
    }

    /// `.include` lists every object under the prefix, nested ones too, on one page.
    ///
    /// - Given: the same four objects under a new prefix
    /// - When:
    ///    - `list` is called for the prefix with the default options
    /// - Then:
    ///    - the one page holds all four in key order, "sub/4.txt" included, each with the size and ETag of its upload,
    ///      a last-modified date from the last hour, and no content type, metadata or version ID
    ///    - it has no excluded subpaths and no next token
    ///
    func testIncludeListsEveryObject() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client)

        let page = try await client.list(path: .fromString(fixture.prefix))

        let prefix = fixture.prefix
        XCTAssertEqual(page.items.map(\.path), ["1.txt", "2.txt", "3.txt", "sub/4.txt"].map { prefix + $0 })
        for item in page.items {
            assertIsUpload(item, of: fixture)
            XCTAssertNil(item.contentType)
            XCTAssertEqual(item.metadata, [:])
            XCTAssertNil(item.versionId)
        }
        XCTAssertEqual(page.excludedSubpaths, [])
        XCTAssertNil(page.nextToken)
    }

    /// A page size of 0 is sent to S3 as `max-keys=0`. This pins what S3 answers today: an empty page that is not
    /// truncated, so no objects, no excluded subpaths and no next token, although four objects are under the prefix.
    /// If S3 answers otherwise, change this test and what `S3ListOptions.pageSize`'s doc says 0 gives to match.
    ///
    /// - Given: the same four objects under a new prefix
    /// - When:
    ///    - `list` is called for the prefix with a page size of 0
    /// - Then:
    ///    - the page has no items, no excluded subpaths and no next token
    ///
    func testAPageSizeOfZeroGivesAnEmptyPage() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client)

        let page = try await client.list(path: .fromString(fixture.prefix), options: S3ListOptions(pageSize: 0))

        XCTAssertEqual(page.items, [])
        XCTAssertEqual(page.excludedSubpaths, [])
        XCTAssertNil(page.nextToken)
        XCTAssertFalse(page.hasNextPage)
    }

    /// A page size above 2,147,483,647, the most S3's `max-keys` holds, is sent as given. This pins what S3 answers
    /// today: 400 `InvalidArgument`, which is `.service`. If S3 answers otherwise, change this test and what
    /// `S3ListOptions.pageSize`'s doc says such a size gives to match.
    ///
    /// - Given: a new, empty prefix
    /// - When:
    ///    - `list` is called for it with a page size of 2,147,483,648
    /// - Then:
    ///    - it throws `.service`, with status 400 and the code `InvalidArgument`
    ///
    func testAPageSizeAboveInt32MaxIsRefused() async throws {
        let client = try makeClient()
        let options = S3ListOptions(pageSize: Int(Int32.max) + 1)

        do {
            let page = try await client.list(path: .fromString(S3IntegrationEnvironment.makePrefix()), options: options)
            XCTFail("Expected .service, not \(page)")
        } catch {
            guard case .service = error as? S3Error else {
                return XCTFail("Expected .service, not \(error)")
            }
            XCTAssertEqual((error as? S3Error)?.statusCode, 400)
            XCTAssertEqual((error as? S3Error)?.s3ErrorCode, "InvalidArgument")
        }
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
            let data = Data("list reads \(name)".utf8)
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
