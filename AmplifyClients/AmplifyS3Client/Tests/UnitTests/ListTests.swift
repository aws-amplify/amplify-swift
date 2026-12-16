//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import Foundation
import SmithyHTTPAPI
import XCTest

final class ListTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// A continuation token with the "+", "/" and "=" of base64.
    private let token = "1ueGcxLPRx1Tr+XYExHnhbYLgveDs2J/wm36Hy4vbOwM="

    /// A page as S3 URL-encodes it, with the `EncodingType` echo: a key with a space, a "+", a literal "%41", U+0001
    /// and "\u{E9}", and a common prefix with a space, a "+" and U+0001.
    private let encodedPage = """
    <EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
    <Contents><Key>photos/a+b%2Bc%2541%01%C3%A9.jpg</Key><Size>3</Size></Contents>
    <CommonPrefixes><Prefix>photos/d+e%2B%01/</Prefix></CommonPrefixes>
    """

    /// With the default options, the request is one ListObjectsV2 for the bucket, with the path as its prefix.
    ///
    /// - Given: a client whose S3 calls are scripted, answering ListObjectsV2 with an output that has no field set
    /// - When:
    ///    - `list` is called for "photos/a b" with the default options
    /// - Then:
    ///    - one ListObjectsV2 is sent, for the default bucket, with the path byte for byte as the prefix, the URL
    ///      encoding type, `maxKeys` 1,000 and every other field unset, so no delimiter and no continuation token
    ///    - the page has no items, no excluded subpaths and no next token
    ///
    func testListSendsOneListObjectsV2ForTheBucketAndPrefix() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in ListObjectsV2Output() }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let page = try await client.list(path: .fromString("photos/a b"))

        XCTAssertEqual(scripted.operations, ["ListObjectsV2"])
        let input = try XCTUnwrap(scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).first)
        XCTAssertEqual(
            String(reflecting: input),
            String(reflecting: ListObjectsV2Input(
                bucket: "my-app-bucket",
                encodingType: .url,
                maxKeys: 1_000,
                prefix: "photos/a b"
            ))
        )
        XCTAssertEqual(page, S3ListResult(items: [], excludedSubpaths: [], nextToken: nil))
        XCTAssertFalse(page.hasNextPage)
        scripted.assertConsumed()
    }

    /// The subpath strategy, the page size and the token become the delimiter, `maxKeys` and the continuation token,
    /// as given.
    ///
    /// - Given: a client whose S3 calls are scripted, answering every ListObjectsV2 with an empty output
    /// - When:
    ///    - `list` is called for "photos/" with `.include`, `.exclude`, `.exclude(delimitedBy:)` with "-", "::" and a
    ///      space, page sizes of 1, 1,001 and 2,147,483,647, a token, and `.exclude` with a page size and a token
    /// - Then:
    ///    - `.include` sends no delimiter, and `.exclude` sends "/" or the delimiter given, unchanged
    ///    - each page size is sent unchanged, sizes above 1,000 included, up to 2,147,483,647, the most S3's
    ///      `max-keys` holds
    ///    - the token is sent byte for byte as the continuation token
    ///    - every other field is as with the default options
    ///
    func testTheOptionsMapToTheRequest() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.always("ListObjectsV2") { (_: ListObjectsV2Input) in ListObjectsV2Output() }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let cases: [(S3ListOptions, ListObjectsV2Input)] = [
            (S3ListOptions(subpathStrategy: .include), expectedInput()),
            (S3ListOptions(subpathStrategy: .exclude), expectedInput(delimiter: "/")),
            (S3ListOptions(subpathStrategy: .exclude(delimitedBy: "-")), expectedInput(delimiter: "-")),
            (S3ListOptions(subpathStrategy: .exclude(delimitedBy: "::")), expectedInput(delimiter: "::")),
            (S3ListOptions(subpathStrategy: .exclude(delimitedBy: " ")), expectedInput(delimiter: " ")),
            (S3ListOptions(pageSize: 1), expectedInput(maxKeys: 1)),
            (S3ListOptions(pageSize: 1_001), expectedInput(maxKeys: 1_001)),
            (S3ListOptions(pageSize: Int(Int32.max)), expectedInput(maxKeys: Int(Int32.max))),
            (S3ListOptions(nextToken: token), expectedInput(token: token)),
            (
                S3ListOptions(subpathStrategy: .exclude, pageSize: 2, nextToken: token),
                expectedInput(delimiter: "/", maxKeys: 2, token: token)
            )
        ]
        for (options, _) in cases {
            _ = try await client.list(path: .fromString("photos/"), options: options)
        }

        let inputs = scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self)
        XCTAssertEqual(inputs.map { String(reflecting: $0) }, cases.map { String(reflecting: $0.1) })
        scripted.assertConsumed()
    }

    /// The request reaches S3 as a GET of the bucket with ListObjectsV2's query, each value encoded by the SDK.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with an empty page
    /// - When:
    ///    - `list` is called for "photos/a b/" with the default options, and then with `.exclude`, a page size of 2
    ///      and a token that holds "+", "/" and "="
    /// - Then:
    ///    - both are GETs of "/" on the default bucket's regional host, signed for us-east-1
    ///    - the first query is `list-type` 2, the prefix, `encoding-type` url and `max-keys` 1000, with no delimiter
    ///      or token
    ///    - the second also has the delimiter "/" and the token as `continuation-token`, with `max-keys` 2; the token is
    ///      sent percent-encoded, so its "+" is not read as a space
    ///
    func testTheRequestIsAListObjectsV2Query() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("<IsTruncated>false</IsTruncated>"))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        _ = try await client.list(path: .fromString("photos/a b/"))
        _ = try await client.list(
            path: .fromString("photos/a b/"),
            options: S3ListOptions(subpathStrategy: .exclude, pageSize: 2, nextToken: token)
        )

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.get, .get])
        let urls = requests.compactMap(\.destination.url)
        XCTAssertEqual(urls.map(\.host), ["my-app-bucket.s3.us-east-1.amazonaws.com", "my-app-bucket.s3.us-east-1.amazonaws.com"])
        XCTAssertEqual(urls.map(\.path), ["/", "/"])
        for request in requests {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/us-east-1/s3/aws4_request"), authorization)
        }
        XCTAssertEqual(queryItems(of: urls[0]), [
            "list-type": "2", "prefix": "photos/a b/", "encoding-type": "url", "max-keys": "1000"
        ])
        XCTAssertEqual(queryItems(of: urls[1]), [
            "list-type": "2", "prefix": "photos/a b/", "delimiter": "/", "encoding-type": "url", "max-keys": "2",
            "continuation-token": token
        ])
        XCTAssertEqual(percentEncodedQueryItem("prefix", of: urls[0]), "photos%2Fa%20b%2F")
        XCTAssertEqual(
            percentEncodedQueryItem("continuation-token", of: urls[1]),
            "1ueGcxLPRx1Tr%2BXYExHnhbYLgveDs2J%2Fwm36Hy4vbOwM%3D"
        )
    }

    /// Every field of each object, the excluded subpaths and the next token come from S3's response, through the SDK.
    ///
    /// - Given: S3 answering, URL-encoded as it says with `EncodingType`, with two objects that have every field,
    ///   among them a key with a space, sent as "+", a 5 TiB size, a quoted multipart ETag and fields the item has none
    ///   for (checksum, owner, storage class, restore status); two common prefixes; and both a `ContinuationToken` and
    ///   a `NextContinuationToken`
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - the items have the keys, decoded, the sizes as `Int64`, the dates and the ETags with their quotes, and no
    ///      content type, metadata or version ID
    ///    - the excluded subpaths are the two prefixes in full, in S3's order
    ///    - the next token is `NextContinuationToken`, not the `ContinuationToken` S3 echoes, and `hasNextPage` is true
    ///
    func testEveryFieldComesFromTheResponse() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("""
        <Name>my-app-bucket</Name><Prefix>photos/</Prefix><Delimiter>/</Delimiter><MaxKeys>4</MaxKeys>
        <EncodingType>url</EncodingType><KeyCount>4</KeyCount><IsTruncated>true</IsTruncated>
        <ContinuationToken>token-1</ContinuationToken><NextContinuationToken>token-2</NextContinuationToken>
        <Contents><Key>photos/a+b.jpg</Key><LastModified>2015-10-21T07:28:00.000Z</LastModified>
        <ETag>&quot;3858f62230ac3c915f300c664312c11f-9&quot;</ETag><ChecksumAlgorithm>CRC32</ChecksumAlgorithm>
        <ChecksumType>COMPOSITE</ChecksumType><Size>5497558138880</Size>
        <Owner><DisplayName>owner</DisplayName><ID>0123456789abcdef</ID></Owner><StorageClass>STANDARD</StorageClass>
        </Contents>
        <Contents><Key>photos/c.txt</Key><LastModified>2024-02-29T23:59:59Z</LastModified>
        <ETag>&quot;d41d8cd98f00b204e9800998ecf8427e&quot;</ETag><Size>0</Size><StorageClass>GLACIER</StorageClass>
        <RestoreStatus><IsRestoreInProgress>true</IsRestoreInProgress></RestoreStatus></Contents>
        <CommonPrefixes><Prefix>photos/2015/</Prefix></CommonPrefixes>
        <CommonPrefixes><Prefix>photos/2016/</Prefix></CommonPrefixes>
        """))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let page = try await client.list(path: .fromString("photos/"), options: S3ListOptions(subpathStrategy: .exclude))

        XCTAssertEqual(page, S3ListResult(
            items: [
                S3Item(
                    path: "photos/a b.jpg",
                    size: 5_497_558_138_880,
                    lastModified: Date(timeIntervalSince1970: 1_445_412_480),
                    eTag: "\"3858f62230ac3c915f300c664312c11f-9\""
                ),
                S3Item(
                    path: "photos/c.txt",
                    size: 0,
                    lastModified: Date(timeIntervalSince1970: 1_709_251_199),
                    eTag: "\"d41d8cd98f00b204e9800998ecf8427e\""
                )
            ],
            excludedSubpaths: ["photos/2015/", "photos/2016/"],
            nextToken: "token-2"
        ))
        XCTAssertTrue(page.hasNextPage)
    }

    /// An object with only its key, or with values the SDK cannot read, has `nil` fields.
    ///
    /// - Given: S3 answering with an object that has only its key, and one whose `Size` is "twelve" and whose
    ///   `LastModified` is "yesterday", with no common prefixes and no next token
    /// - When:
    ///    - `list` is called
    /// - Then:
    ///    - both items have only their key: an unreadable size is `nil`, where a HEAD's unreadable `Content-Length` is 0
    ///    - there are no excluded subpaths and no next token
    ///
    func testMissingAndUnreadableFieldsGiveNils() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("""
        <IsTruncated>false</IsTruncated><Contents><Key>a.txt</Key></Contents>
        <Contents><Key>b.txt</Key><Size>twelve</Size><LastModified>yesterday</LastModified></Contents>
        """))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let page = try await client.list(path: .fromString("photos/"))

        XCTAssertEqual(page, S3ListResult(items: [S3Item(path: "a.txt"), S3Item(path: "b.txt")], excludedSubpaths: [], nextToken: nil))
    }

    /// The excluded subpaths are S3's common prefixes, verbatim and in the order S3 sent them; one without a prefix is
    /// skipped, as in V2.
    ///
    /// - Given: a client whose S3 calls are scripted, answering with three common prefixes out of key order, one of
    ///   them without a prefix, and no objects
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude(delimitedBy: "-")`
    /// - Then:
    ///    - the excluded subpaths are the two prefixes, in full and in the order given, and there are no items
    ///
    func testExcludedSubpathsAreTheCommonPrefixesAsSent() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            ListObjectsV2Output(commonPrefixes: [
                S3ClientTypes.CommonPrefix(prefix: "photos/2016-"),
                S3ClientTypes.CommonPrefix(),
                S3ClientTypes.CommonPrefix(prefix: "photos/2015-")
            ])
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let page = try await client.list(
            path: .fromString("photos/"),
            options: S3ListOptions(subpathStrategy: .exclude(delimitedBy: "-"))
        )

        XCTAssertEqual(page, S3ListResult(items: [], excludedSubpaths: ["photos/2016-", "photos/2015-"], nextToken: nil))
        scripted.assertConsumed()
    }

    /// The next token is S3's `NextContinuationToken`, and passing it back as `nextToken` reads the next page.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with a truncated first page whose
    ///   `NextContinuationToken` is "token-2", and then a last page that echoes "token-2" as its `ContinuationToken`
    ///   and has no `NextContinuationToken`
    /// - When:
    ///    - `list` is called with a page size of 1, and again with the first page's `nextToken`
    /// - Then:
    ///    - the first page has its object, "token-2" and `hasNextPage` true; the second has its object, no next token
    ///      and `hasNextPage` false
    ///    - the first request has no continuation token, and the second has "token-2"
    ///
    func testTheNextTokenReadsTheNextPage() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            ListObjectsV2Output(
                contents: [S3ClientTypes.Object(key: "photos/a.jpg")],
                isTruncated: true,
                nextContinuationToken: "token-2"
            )
        }
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            ListObjectsV2Output(
                contents: [S3ClientTypes.Object(key: "photos/b.jpg")],
                continuationToken: "token-2",
                isTruncated: false
            )
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let first = try await client.list(path: .fromString("photos/"), options: S3ListOptions(pageSize: 1))
        let second = try await client.list(
            path: .fromString("photos/"),
            options: S3ListOptions(pageSize: 1, nextToken: first.nextToken)
        )

        XCTAssertEqual(first, S3ListResult(items: [S3Item(path: "photos/a.jpg")], excludedSubpaths: [], nextToken: "token-2"))
        XCTAssertTrue(first.hasNextPage)
        XCTAssertEqual(second, S3ListResult(items: [S3Item(path: "photos/b.jpg")], excludedSubpaths: [], nextToken: nil))
        XCTAssertFalse(second.hasNextPage)
        let tokens = scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.continuationToken)
        XCTAssertEqual(tokens, [nil, "token-2"])
        scripted.assertConsumed()
    }

    /// A page S3 marks as truncated but sends without a continuation token, or with an empty one, which counts as none,
    /// is `.unknown`: returned as the last page, it would end a paging loop early, as if the listing were complete.
    ///
    /// - Given: S3 answering with a page that is marked as truncated, holds an object and has no
    ///   `NextContinuationToken`, and then with one whose token is empty, written as `<NextContinuationToken/>` and as
    ///   an element with no content
    /// - When:
    ///    - `list` is called once for each
    /// - Then:
    ///    - each throws `.unknown` saying S3 marked a page as truncated but sent no continuation token, suggesting a
    ///      retry, with no status, no S3 error code and nothing underneath, after one request
    ///
    func testATruncatedPageWithoutATokenIsUnknown() async throws {
        for element in ["", "<NextContinuationToken/>", "<NextContinuationToken></NextContinuationToken>"] {
            let engine = CapturingHTTPClient(respond: listResponse(
                "<IsTruncated>true</IsTruncated>\(element)<Contents><Key>photos/a.jpg</Key></Contents>"
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let error = try await failure { try await client.list(path: .fromString("photos/")) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "S3 marked a page as truncated but sent no continuation token.",
                suggestion: "Retry the operation."
            ))
            XCTAssertNil((error as? S3Error)?.underlyingError, element)
            XCTAssertEqual(engine.requests.count, 1, element)
        }
    }

    /// An empty next token is no next token, as Smithy's paginated trait says, so the page is the last: passed back, it
    /// would send a `continuation-token` with no value.
    ///
    /// - Given: S3 answering with a page that has an object and an empty `NextContinuationToken`, written as
    ///   `<NextContinuationToken/>` and as an element with no content
    /// - When:
    ///    - `list` is called once for each
    /// - Then:
    ///    - each page has its object, no next token and `hasNextPage` false
    ///
    func testAnEmptyNextTokenIsNoNextToken() async throws {
        for element in ["<NextContinuationToken/>", "<NextContinuationToken></NextContinuationToken>"] {
            let engine = CapturingHTTPClient(respond: listResponse(
                "<IsTruncated>false</IsTruncated>\(element)<Contents><Key>photos/a.jpg</Key></Contents>"
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let page = try await client.list(path: .fromString("photos/"))

            XCTAssertEqual(page, S3ListResult(items: [S3Item(path: "photos/a.jpg")], excludedSubpaths: [], nextToken: nil), element)
            XCTAssertFalse(page.hasNextPage, element)
        }
    }

    /// An object without a key is `.unknown`, since no item could name it.
    ///
    /// - Given: a client whose S3 calls are scripted, answering with an object that has a key and one that has only a
    ///   size and an ETag
    /// - When:
    ///    - `list` is called
    /// - Then:
    ///    - it throws `.unknown` saying S3's list response has an object without a key, with no status, no S3 error
    ///      code and nothing underneath; it suggests checking any endpoint set in `configureClient` rather than a
    ///      retry, which would get the same answer
    ///
    func testAnObjectWithoutAKeyIsUnknown() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            ListObjectsV2Output(contents: [
                S3ClientTypes.Object(key: "photos/a.jpg"),
                S3ClientTypes.Object(eTag: "\"d41d8cd98f00b204e9800998ecf8427e\"", size: 3)
            ])
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let error = try await failure { try await client.list(path: .fromString("photos/")) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "unknown",
            description: "S3's list response has an object without a key.",
            suggestion: "Check any endpoint set in configureClient: S3 itself sends every key and prefix, "
                + "URL-encoded as asked."
        ))
        XCTAssertNil((error as? S3Error)?.underlyingError)
        XCTAssertEqual(scripted.operations, ["ListObjectsV2"])
        scripted.assertConsumed()
    }

    /// Keys and common prefixes that S3 URL-encoded, as its `EncodingType` echo says, are decoded as botocore's
    /// `unquote_plus` decodes them: "+" becomes a space, then one percent-decoding pass.
    ///
    /// - Given: S3 answering with `EncodingType` url, the key "photos/a+b%2Bc%2541%01%C3%A9.jpg" and the common prefix
    ///   "photos/d+e%2B%01/"
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - the item's path is "photos/a b+c%41\u{1}\u{E9}.jpg", byte for byte: "+" is a space, "%2B" a "+", "%2541"
    ///      "%41", decoded once, and "%01" and "%C3%A9" are U+0001 and "\u{E9}"
    ///    - the excluded subpath is "photos/d e+\u{1}/", decoded the same way, after one request
    ///
    func testURLEncodedKeysAndPrefixesAreDecoded() async throws {
        let engine = CapturingHTTPClient(respond: listResponse(encodedPage))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let page = try await client.list(path: .fromString("photos/"), options: S3ListOptions(subpathStrategy: .exclude))

        let path = "photos/a b+c%41\u{1}\u{E9}.jpg"
        XCTAssertEqual(page, S3ListResult(
            items: [S3Item(path: path, size: 3)],
            excludedSubpaths: ["photos/d e+\u{1}/"],
            nextToken: nil
        ))
        XCTAssertEqual(page.items.map { Array($0.path.utf8) }, [Array(path.utf8)])
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// Without an `EncodingType` echo, keys and prefixes are used as sent, as botocore and amplify-js do: an
    /// S3-compatible endpoint that ignores `encoding-type` keeps its keys, "+" and "%" included.
    ///
    /// - Given: an answer with no `EncodingType`, holding the key "photos/a+b%2Bc%2541%01%C3%A9.jpg" and the common
    ///   prefix "photos/d+e%2B%01/"
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - the item's path and the excluded subpath are those texts, byte for byte
    ///
    func testKeysAreUsedAsSentWithoutAnEncodingTypeEcho() async throws {
        let engine = CapturingHTTPClient(respond: listResponse(encodedPage.replacingOccurrences(
            of: "<EncodingType>url</EncodingType>",
            with: ""
        )))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let page = try await client.list(path: .fromString("photos/"), options: S3ListOptions(subpathStrategy: .exclude))

        XCTAssertEqual(page.items.map { Array($0.path.utf8) }, [Array("photos/a+b%2Bc%2541%01%C3%A9.jpg".utf8)])
        XCTAssertEqual(page.excludedSubpaths.map { Array($0.utf8) }, [Array("photos/d+e%2B%01/".utf8)])
    }

    /// A key or common prefix that does not URL-decode is `.unknown`, rather than returned encoded, as a path that
    /// names another object.
    ///
    /// - Given: S3 answering with `EncodingType` url and, in turn, the key "photos/a%2", the key "photos/%FF.jpg" and
    ///   the common prefix "photos/%G1/": an escape cut short, a byte that is not UTF-8 and an escape that is not hex
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude` for each
    /// - Then:
    ///    - each throws `.unknown` saying S3's list response has a key or prefix that could not be URL-decoded,
    ///      suggesting checking any endpoint set in `configureClient`, with nothing underneath, after one request;
    ///      neither text holds the path
    ///
    func testAKeyOrPrefixThatDoesNotDecodeIsUnknown() async throws {
        let pages = [
            "<Contents><Key>photos/a%2</Key></Contents>",
            "<Contents><Key>photos/%FF.jpg</Key></Contents>",
            "<CommonPrefixes><Prefix>photos/%G1/</Prefix></CommonPrefixes>"
        ]
        for page in pages {
            let engine = CapturingHTTPClient(respond: listResponse(
                "<EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>" + page
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let error = try await failure {
                try await client.list(path: .fromString("photos/"), options: S3ListOptions(subpathStrategy: .exclude))
            }

            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "S3's list response has a key or prefix that could not be URL-decoded.",
                suggestion: "Check any endpoint set in configureClient: S3 itself sends every key and prefix, "
                    + "URL-encoded as asked."
            ))
            let s3Error = try XCTUnwrap(error as? S3Error)
            XCTAssertNil(s3Error.underlyingError, page)
            XCTAssertFalse(s3Error.errorDescription.contains("photos"), page)
            XCTAssertFalse(s3Error.recoverySuggestion.contains("photos"), page)
            XCTAssertEqual(engine.requests.count, 1, page)
        }
    }

    /// A carriage return in a key or common prefix comes back as one: S3 sends it URL-encoded, as "%0D", which XML
    /// parsing leaves alone, where it would read a raw one as a line feed. CR, LF and CRLF stay apart.
    ///
    /// - Given: S3 answering with `EncodingType` url, the keys "photos/Icon%0D", "photos/a%0A.txt",
    ///   "photos/a%0D%0A.txt" and "photos/a%0D.txt", in S3's byte order, and the common prefix "photos/b%0D/"
    /// - When:
    ///    - `list` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - the items are "photos/Icon\r", "photos/a\n.txt", "photos/a\r\n.txt" and "photos/a\r.txt", byte for byte,
    ///      and the excluded subpath is "photos/b\r/"
    ///
    func testCarriageReturnsInKeysAndPrefixesAreKept() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("""
        <EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
        <Contents><Key>photos/Icon%0D</Key></Contents><Contents><Key>photos/a%0A.txt</Key></Contents>
        <Contents><Key>photos/a%0D%0A.txt</Key></Contents><Contents><Key>photos/a%0D.txt</Key></Contents>
        <CommonPrefixes><Prefix>photos/b%0D/</Prefix></CommonPrefixes>
        """))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let page = try await client.list(path: .fromString("photos/"), options: S3ListOptions(subpathStrategy: .exclude))

        let paths = ["photos/Icon\r", "photos/a\n.txt", "photos/a\r\n.txt", "photos/a\r.txt"]
        XCTAssertEqual(page, S3ListResult(
            items: paths.map { S3Item(path: $0) },
            excludedSubpaths: ["photos/b\r/"],
            nextToken: nil
        ))
        XCTAssertEqual(page.items.map { Array($0.path.utf8) }, paths.map { Array($0.utf8) })
        XCTAssertEqual(page.excludedSubpaths.map { Array($0.utf8) }, [Array("photos/b\r/".utf8)])
    }

    /// Invalid options, paths and buckets fail before anything is sent, checked in this order: the delimiter, the page
    /// size, the bucket, the path.
    ///
    /// - Given: a client whose credentials provider and identity ID provider count their calls, and whose HTTP engine
    ///   records requests
    /// - When:
    ///    - `list` is called with page sizes of 0, -1 and `Int.min`, and where `Int` has 64 bits 2,147,483,648 and
    ///      `Int.max`, an empty `.exclude` delimiter, an empty path, a path that starts with "/", and a `fromOutputs`
    ///      name that `buckets` does not have; then for an identity path with all of an empty delimiter, a page size of
    ///      -1 and that name, with the last two, and with the name alone; and for an empty path with that name
    /// - Then:
    ///    - each throws `.validation` with the texts of its first failing check; each page size's names it and the
    ///      range from 1 to 2,147,483,647
    ///    - nothing is sent, no credentials are resolved, and the identity ID provider is never called
    ///
    func testInvalidInputSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: listResponse("<IsTruncated>false</IsTruncated>"))
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let photos = S3Path.fromString("photos/")
        let identityPath = S3Path.fromIdentityID { "private/\($0)/" }
        let unknownName = S3Bucket.fromOutputs(name: "videos")
        let emptyDelimiter = ExpectedS3Error(
            caseName: "validation",
            description: "The delimiter is empty.",
            suggestion: "Pass a delimiter such as \"/\", or use S3SubpathStrategy.include."
        )
        let unknownBucket = ExpectedS3Error(
            caseName: "validation",
            description: "No bucket named \"videos\" is in AmplifyS3ClientConfiguration.buckets.",
            suggestion: "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
        )
        var cases: [(S3Path, S3ListOptions, ExpectedS3Error)] = [
            (photos, S3ListOptions(pageSize: 0), pageSizeOutOfRange("0")),
            (photos, S3ListOptions(pageSize: -1), pageSizeOutOfRange("-1")),
            (photos, S3ListOptions(pageSize: .min), pageSizeOutOfRange("\(Int.min)")),
            (photos, S3ListOptions(subpathStrategy: .exclude(delimitedBy: "")), emptyDelimiter),
            (.fromString(""), S3ListOptions(), ExpectedS3Error(
                caseName: "validation",
                description: "The path is empty.",
                suggestion: "Pass a key prefix, such as \"public/\"."
            )),
            (.fromString("/photos/"), S3ListOptions(), ExpectedS3Error(
                caseName: "validation",
                description: "The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of "
                    + "the key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (photos, S3ListOptions(bucket: unknownName), unknownBucket),
            (
                identityPath,
                S3ListOptions(subpathStrategy: .exclude(delimitedBy: ""), pageSize: -1, bucket: unknownName),
                emptyDelimiter
            ),
            (identityPath, S3ListOptions(pageSize: -1, bucket: unknownName), pageSizeOutOfRange("-1")),
            (identityPath, S3ListOptions(bucket: unknownName), unknownBucket),
            (.fromString(""), S3ListOptions(bucket: unknownName), unknownBucket)
        ]
        // Sizes that arm64_32's 32-bit `Int` can't hold.
        if let justAboveInt32Max = Int(exactly: Int64(Int32.max) + 1) {
            cases.append((photos, S3ListOptions(pageSize: justAboveInt32Max), pageSizeOutOfRange("2147483648")))
        }
        if Int.max > Int(Int32.max) {
            cases.append((photos, S3ListOptions(pageSize: .max), pageSizeOutOfRange("9223372036854775807")))
        }
        for (path, options, expected) in cases {
            let error = try await failure { try await client.list(path: path, options: options) }

            assertS3Error(error, expected)
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A missing bucket is `.notFound`, and neither the error's texts nor the log hold the path, though S3's message
    /// does.
    ///
    /// - Given: S3 answering with 404 `NoSuchBucket`, with a distinctive request ID and a message that holds the
    ///   path, and a sink recording every log line
    /// - When:
    ///    - `list` is called for a distinctive path
    /// - Then:
    ///    - it throws `.notFound` saying the bucket does not exist, with status 404 and the code `NoSuchBucket`, after
    ///      one request
    ///    - one debug line says the objects could not be listed, with the case, status, code and request ID, and
    ///      neither the description, the suggestion nor any log line holds the path
    ///
    func testAMissingBucketIsNotFound() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let prefix = "private/secret-\(UUID().uuidString)/"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 404,
            body: S3Responses.errorXML(
                code: "NoSuchBucket",
                message: "The specified bucket does not exist, so \(prefix) cannot be listed",
                requestId: requestId
            )
        ))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.list(path: .fromString(prefix)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "notFound",
            description: "The bucket does not exist. S3 returned HTTP 404 NoSuchBucket.",
            suggestion: "Check the bucket's name and region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in "
                + "the options.",
            statusCode: 404,
            s3ErrorCode: "NoSuchBucket"
        ))
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not list the objects: notFound, HTTP 404 NoSuchBucket, request \(requestId)."
        ])
        let s3Error = try XCTUnwrap(error as? S3Error)
        XCTAssertFalse(s3Error.errorDescription.contains(prefix))
        XCTAssertFalse(s3Error.recoverySuggestion.contains(prefix))
        XCTAssertFalse(sink.recorded.contains { $0.contains(prefix) })
    }

    /// Credentials that may not list the bucket get `.accessDenied`, with the error mapper's texts, none of which holds
    /// the path, though S3's message does.
    ///
    /// - Given: S3 answering with 403 `AccessDenied`, with a message that holds the path
    /// - When:
    ///    - `list` is called for a distinctive path
    /// - Then:
    ///    - it throws `.accessDenied` saying S3 denied access, with status 403 and the code `AccessDenied`, after one
    ///      request
    ///    - its suggestion says to check that the IAM and bucket policies allow this action on this path, and limits its
    ///      sentence about a missing object to reads, which a list is not; neither text holds the path
    ///
    func testADeniedListIsAccessDenied() async throws {
        let prefix = "private/secret-\(UUID().uuidString)/"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 403,
            body: S3Responses.errorXML(code: "AccessDenied", message: "Access Denied to \(prefix)")
        ))
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.list(path: .fromString(prefix)) }

        let s3Error = try XCTUnwrap(error as? S3Error, "\(error)")
        XCTAssertEqual(s3Error.caseName, "accessDenied")
        XCTAssertEqual(s3Error.errorDescription, "S3 denied access. S3 returned HTTP 403 AccessDenied.")
        XCTAssertEqual(
            s3Error.recoverySuggestion,
            "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this path. S3 "
                + "also answers 403 to a read of an object that does not exist when the credentials cannot list the "
                + "bucket."
        )
        XCTAssertEqual(s3Error.statusCode, 403)
        XCTAssertEqual(s3Error.s3ErrorCode, "AccessDenied")
        XCTAssertFalse(s3Error.errorDescription.contains(prefix))
        XCTAssertFalse(s3Error.recoverySuggestion.contains(prefix))
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// An identity path is listed with the identity ID in its prefix, and each call asks the provider once.
    ///
    /// - Given: a client whose S3 calls are scripted, and whose identity ID provider answers "us-east-1:identity-1"
    ///   and counts its calls
    /// - When:
    ///    - `list` is called twice for `fromIdentityID { "private/\($0)/" }`
    /// - Then:
    ///    - both requests have the prefix with the identity ID, and the provider was called twice
    ///
    func testAnIdentityPathUsesTheIdentityId() async throws {
        let identityCalls = Counter()
        let scripted = ScriptedS3ServiceClient()
        scripted.always("ListObjectsV2") { (_: ListObjectsV2Input) in ListObjectsV2Output() }
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )
        let path = S3Path.fromIdentityID { "private/\($0)/" }

        _ = try await client.list(path: path)
        _ = try await client.list(path: path)

        let prefix = "private/us-east-1:identity-1/"
        XCTAssertEqual(scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.prefix), [prefix, prefix])
        XCTAssertEqual(identityCalls.value, 2)
        scripted.assertConsumed()
    }

    /// The bucket option picks the bucket the request names, and the region's SDK client that sends it.
    ///
    /// - Given: a client whose default bucket is in us-east-1, with a `buckets` entry "archive" in eu-west-1, and
    ///   whose HTTP engine records requests and answers each with an empty page
    /// - When:
    ///    - `list` is called with a `fromBucketInfo` bucket in ap-south-1, with "archive", and with no bucket
    /// - Then:
    ///    - the requests go to each bucket's host, in ap-south-1, eu-west-1 and us-east-1, each signed for its region
    ///
    func testTheBucketOptionPicksTheBucketAndRegion() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("<IsTruncated>false</IsTruncated>"))
        let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(engine: engine))
        let buckets: [S3Bucket?] = [
            .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "ap-south-1")),
            .fromOutputs(name: "archive"),
            nil
        ]
        for bucket in buckets {
            _ = try await client.list(path: .fromString("photos/"), options: S3ListOptions(bucket: bucket))
        }

        let requests = engine.requests
        XCTAssertEqual(requests.compactMap(\.destination.url?.host), [
            "my-photos.s3.ap-south-1.amazonaws.com",
            "my-archive.s3.eu-west-1.amazonaws.com",
            "my-app-bucket.s3.us-east-1.amazonaws.com"
        ])
        for (request, region) in zip(requests, ["ap-south-1", "eu-west-1", "us-east-1"]) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/\(region)/s3/aws4_request"), authorization)
        }
    }

    /// The list never uses S3 Transfer Acceleration, which `useAccelerateEndpoint` turns on for data requests only.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on, whose HTTP engine records requests and answers with an empty
    ///   page
    /// - When:
    ///    - `list` is called
    /// - Then:
    ///    - the request goes to the bucket's regional host, not to the accelerate endpoint
    ///
    func testListDoesNotUseTransferAcceleration() async throws {
        let engine = CapturingHTTPClient(respond: listResponse("<IsTruncated>false</IsTruncated>"))
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(engine: engine)
        )

        _ = try await client.list(path: .fromString("photos/"))

        XCTAssertEqual(engine.requests.compactMap(\.destination.url?.host), ["my-app-bucket.s3.us-east-1.amazonaws.com"])
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `list`, on a client whose credentials provider and identity
    ///   ID provider count their calls
    /// - When:
    ///    - it lists a string path, and then an identity path
    /// - Then:
    ///    - both throw `CancellationError`, no request is sent, and neither provider is called
    ///
    func testACancelledTaskSendsNothing() async throws {
        let identityCalls = Counter()
        let credentials = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: listResponse("<IsTruncated>false</IsTruncated>"))
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(engine: engine),
            credentialsProvider: credentials
        )
        let paths: [S3Path] = [.fromString("photos/"), .fromIdentityID { "private/\($0)/" }]
        for path in paths {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.list(path: path)
            }
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// A list already sent returns its page when the task is cancelled, since a success is never reported as cancelled.
    ///
    /// - Given: a client whose HTTP engine holds S3's answer, a page with one object, until the test lets it go
    /// - When:
    ///    - the task is cancelled while the request is in flight, and then the answer is let go
    /// - Then:
    ///    - `list` returns the page, after one request
    ///
    func testACancelMidRequestReturnsThePage() async throws {
        let gate = Gate()
        let respond = listResponse(
            "<IsTruncated>false</IsTruncated><Contents><Key>photos/a.jpg</Key><Size>3</Size></Contents>"
        )
        let engine = CapturingHTTPClient(respond: { request in
            await gate.wait()
            return try await respond(request)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let task = Task { try await client.list(path: .fromString("photos/")) }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let page = try await task.value

        XCTAssertEqual(page, S3ListResult(items: [S3Item(path: "photos/a.jpg", size: 3)], excludedSubpaths: [], nextToken: nil))
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// An answer whose page can't be read is a failure of the call, as `perform` treats any failure: it is logged, and
    /// after a cancel it is the cancel.
    ///
    /// - Given: S3 answering with a page that has an object without a key, one with a key that does not URL-decode,
    ///   and one marked as truncated without a token; and a sink recording every log line
    /// - When:
    ///    - `list` is called for each, and then again while the answer is held, cancelling the task before letting it
    ///      go
    /// - Then:
    ///    - the first call throws `.unknown`, and the cancelled one `CancellationError`
    ///    - they log one debug line each, saying the objects could not be listed, the second that the call was
    ///      cancelled after `.unknown`
    ///
    func testAPageThatCannotBeReadIsLoggedAndIsCancellationErrorAfterACancel() async throws {
        let sink = RecordingLogSink.shared
        let pages = [
            "<IsTruncated>false</IsTruncated><Contents><Size>3</Size></Contents>",
            "<EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>"
                + "<Contents><Key>photos/%FF</Key></Contents>",
            "<IsTruncated>true</IsTruncated><Contents><Key>photos/a.jpg</Key></Contents>"
        ]
        for page in pages {
            let respond = listResponse(page)
            let linesBefore = sink.recorded.count
            let client = try AmplifyS3Client.test(dependencies: .test(engine: CapturingHTTPClient(respond: respond)))
            let error = try await failure { try await client.list(path: .fromString("photos/")) }
            XCTAssertEqual((error as? S3Error)?.caseName, "unknown", page)

            let gate = Gate()
            let engine = CapturingHTTPClient(respond: { request in
                await gate.wait()
                return try await respond(request)
            })
            let heldClient = try AmplifyS3Client.test(dependencies: .test(engine: engine))
            let task = Task { try await heldClient.list(path: .fromString("photos/")) }
            let sent = await waitUntil { engine.requests.count == 1 }
            XCTAssertTrue(sent, page)
            task.cancel()
            await gate.open()
            do {
                let result = try await task.value
                XCTFail("Expected CancellationError, not \(result)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }

            let lines = sink.recorded.dropFirst(linesBefore).filter { $0.contains("Could not list the objects") }
            XCTAssertEqual(lines, [
                "debug AmplifyS3Client: Could not list the objects: unknown.",
                "debug AmplifyS3Client: Could not list the objects: cancelled, after unknown."
            ], page)
        }
    }

    // MARK: - Helpers

    /// The `.validation` for a page size outside 1 to 2,147,483,647, whose description reads `pageSize`.
    private func pageSizeOutOfRange(_ pageSize: String) -> ExpectedS3Error {
        ExpectedS3Error(
            caseName: "validation",
            description: "pageSize is \(pageSize); it must be from 1 to 2147483647.",
            suggestion: "Pass the most objects a page can hold, such as 1000, the most S3 returns on one page."
        )
    }

    /// The ListObjectsV2 input for "photos/" on the default bucket, with these fields.
    private func expectedInput(delimiter: String? = nil, maxKeys: Int = 1_000, token: String? = nil) -> ListObjectsV2Input {
        ListObjectsV2Input(
            bucket: "my-app-bucket",
            continuationToken: token,
            delimiter: delimiter,
            encodingType: .url,
            maxKeys: maxKeys,
            prefix: "photos/"
        )
    }

    /// Answers every request with 200 and a ListObjectsV2 body whose `ListBucketResult` holds `elements`.
    private func listResponse(_ elements: String) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        S3Responses.respond(status: 200, body: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\(elements)</ListBucketResult>
        """.utf8))
    }

    /// What `body` throws; fails the test if it returns.
    private func failure(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> S3ListResult
    ) async throws -> Error {
        do {
            let page = try await body()
            XCTFail("Expected an error, not \(page)", file: file, line: line)
        } catch {
            return error
        }
        throw FixtureError()
    }

    /// The URL's query items by name, decoded.
    private func queryItems(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    /// The percent-encoded value of the URL's query item `name`.
    private func percentEncodedQueryItem(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems?.first { $0.name == name }?.value
    }
}
