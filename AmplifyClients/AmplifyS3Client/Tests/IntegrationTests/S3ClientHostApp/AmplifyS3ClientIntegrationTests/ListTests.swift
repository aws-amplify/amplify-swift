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
            XCTAssertNil(item.versionID)
        }
        XCTAssertEqual(page.excludedSubpaths, [])
        XCTAssertNil(page.nextToken)
    }

    /// The largest page size, 2,147,483,647, the most S3's `max-keys` holds, is sent as given, and S3 takes it. If S3
    /// ever refuses it, lower the bound in `validate(pageSize:)` and in `S3ListOptions.pageSize`'s doc to match.
    ///
    /// - Given: a new, empty prefix
    /// - When:
    ///    - `list` is called for it with a page size of 2,147,483,647
    /// - Then:
    ///    - it returns an empty page with no next token
    ///
    func testTheLargestPageSizeIsAccepted() async throws {
        let client = try makeClient()

        let page = try await client.list(
            path: .fromString(S3IntegrationEnvironment.makePrefix()),
            options: S3ListOptions(pageSize: Int(Int32.max))
        )

        XCTAssertEqual(page, S3ListResult(items: [], excludedSubpaths: [], nextToken: nil))
        XCTAssertFalse(page.hasNextPage)
    }

    /// Keys and prefixes with characters XML 1.0 cannot carry, or that URL encoding changes, are listed as stored:
    /// S3 is asked to URL-encode them, and they are decoded. This pins S3's encoding of a space as "+" and of a "+" as
    /// "%2B", and its encoding of the prefix and the delimiter it echoes.
    ///
    /// - Given: "a b+c%41\u{1}\u{E9}.txt" and "d e+\u{1}/f.txt" stored under a new prefix with `s3Client.putObject`
    /// - When:
    ///    - `list` is called for the prefix with `.exclude`, then for the excluded subpath it lists with `.include`,
    ///      and then for the prefix with `.exclude(delimitedBy: "\u{1}")`
    /// - Then:
    ///    - the first page holds "<prefix>a b+c%41\u{1}\u{E9}.txt", with its upload's size and ETag, and
    ///      "<prefix>d e+\u{1}/" as its one excluded subpath
    ///    - the second holds "<prefix>d e+\u{1}/f.txt"
    ///    - the third holds no object, and "<prefix>a b+c%41\u{1}" and "<prefix>d e+\u{1}" as its excluded subpaths
    ///
    func testKeysWithAnyCharacterAreListed() async throws {
        let client = try makeClient()
        let fixture = try await storeFixture(with: client, names: ["a b+c%41\u{1}\u{E9}.txt", "d e+\u{1}/f.txt"])
        let prefix = fixture.prefix

        let top = try await client.list(path: .fromString(prefix), options: S3ListOptions(subpathStrategy: .exclude))
        XCTAssertEqual(top.items.map { Array($0.path.utf8) }, [Array((prefix + "a b+c%41\u{1}\u{E9}.txt").utf8)])
        for item in top.items {
            assertIsUpload(item, of: fixture)
        }
        XCTAssertEqual(top.excludedSubpaths.map { Array($0.utf8) }, [Array((prefix + "d e+\u{1}/").utf8)])

        let subpath = try XCTUnwrap(top.excludedSubpaths.first)
        let nested = try await client.list(path: .fromString(subpath))
        XCTAssertEqual(nested.items.map { Array($0.path.utf8) }, [Array((prefix + "d e+\u{1}/f.txt").utf8)])

        let grouped = try await client.list(
            path: .fromString(prefix),
            options: S3ListOptions(subpathStrategy: .exclude(delimitedBy: "\u{1}"))
        )
        XCTAssertEqual(grouped.items, [])
        XCTAssertEqual(grouped.excludedSubpaths, [prefix + "a b+c%41\u{1}", prefix + "d e+\u{1}"])
    }

    /// Keys and prefixes with a carriage return are listed as stored, not with a line feed in its place, and each
    /// listed path names its object.
    ///
    /// - Given: "Icon\r", "a\n.txt", "a\r\n.txt", "a\r.txt" and "b\r/c.txt" stored under a new prefix with
    ///   `s3Client.putObject`
    /// - When:
    ///    - `list` is called for the prefix with `.exclude`, then `getProperties` for each path it lists, and `list`
    ///      for the excluded subpath it lists with `.include`
    /// - Then:
    ///    - the page holds exactly "<prefix>Icon\r", "<prefix>a\n.txt", "<prefix>a\r\n.txt" and "<prefix>a\r.txt", in
    ///      that UTF-8 order, each with its upload's size and ETag, and "<prefix>b\r/" as its one excluded subpath
    ///    - `getProperties` finds each listed path, with its upload's ETag
    ///    - the last list holds "<prefix>b\r/c.txt"
    ///
    func testKeysWithCarriageReturnsAreListedAsStored() async throws {
        let client = try makeClient()
        let names = ["Icon\r", "a\n.txt", "a\r\n.txt", "a\r.txt", "b\r/c.txt"]
        let fixture = try await storeFixture(with: client, names: names)
        let prefix = fixture.prefix

        let page = try await client.list(path: .fromString(prefix), options: S3ListOptions(subpathStrategy: .exclude))

        let paths = ["Icon\r", "a\n.txt", "a\r\n.txt", "a\r.txt"].map { prefix + $0 }
        XCTAssertEqual(page.items.map { Array($0.path.utf8) }, paths.map { Array($0.utf8) })
        XCTAssertEqual(page.excludedSubpaths.map { Array($0.utf8) }, [Array((prefix + "b\r/").utf8)])
        for item in page.items {
            assertIsUpload(item, of: fixture)
            let properties = try await client.getProperties(path: .fromString(item.path))
            XCTAssertEqual(properties.eTag, fixture.uploads[item.path]?.eTag)
        }

        let subpath = try XCTUnwrap(page.excludedSubpaths.first)
        let nested = try await client.list(path: .fromString(subpath))
        XCTAssertEqual(nested.items.map { Array($0.path.utf8) }, [Array((prefix + "b\r/c.txt").utf8)])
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

    /// Stores `names` under a new prefix, each as "text/plain" with `s3Client`: by default "1.txt", "2.txt" and
    /// "3.txt", and "sub/4.txt" under its "sub/" prefix. Each deletion is registered before its upload, so every object
    /// is removed when the test ends, whether it passes or fails.
    private func storeFixture(
        with client: AmplifyS3Client,
        names: [String] = ["1.txt", "2.txt", "3.txt", "sub/4.txt"]
    ) async throws -> Fixture {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        let prefix = S3IntegrationEnvironment.makePrefix()
        var uploads: [String: Upload] = [:]
        for name in names {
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
