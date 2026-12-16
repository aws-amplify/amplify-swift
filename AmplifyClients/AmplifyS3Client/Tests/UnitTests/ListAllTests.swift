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

final class ListAllTests: XCTestCase {

    /// The default bucket in us-east-1, with a `buckets` entry in eu-west-1.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")]
    )

    /// A continuation token with the "+", "/" and "=" of base64.
    private let token = "1ueGcxLPRx1Tr+XYExHnhbYLgveDs2J/wm36Hy4vbOwM="

    /// The pages are read in turn, each with the token of the page before it, and their objects come back together, in
    /// the order of the pages.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with three pages: two objects and the token "token-2",
    ///   one object and the token "token-3", and one object with no token
    /// - When:
    ///    - `listAll` is called for "photos/" with the default options
    /// - Then:
    ///    - three ListObjectsV2 are sent, for the default bucket and the prefix, with the URL encoding type, no
    ///      delimiter and no `maxKeys`: the first with no continuation token, the second with "token-2" and the third
    ///      with "token-3"
    ///    - the result has the four objects in the order of the pages, and no excluded subpaths
    ///
    func testListAllReadsEveryPageWithThePreviousToken() async throws {
        let scripted = scriptedClient(answering: [
            page(["photos/a.jpg", "photos/b.jpg"], next: "token-2"),
            page(["photos/c.jpg"], next: "token-3"),
            page(["photos/d.jpg"])
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let result = try await client.listAll(path: .fromString("photos/"))

        let inputs = scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self)
        XCTAssertEqual(
            inputs.map { String(reflecting: $0) },
            [nil, "token-2", "token-3"].map { String(reflecting: expectedInput(token: $0)) }
        )
        XCTAssertEqual(result, S3ListAllResult(
            items: ["photos/a.jpg", "photos/b.jpg", "photos/c.jpg", "photos/d.jpg"].map { S3Item(path: $0) },
            excludedSubpaths: []
        ))
        scripted.assertConsumed()
    }

    /// With `.exclude`, every page sends the delimiter, and the result has every page's objects and excluded subpaths,
    /// each in the order of the pages, neither sorted nor deduplicated.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with three pages out of key order, as a directory bucket
    ///   may send them: an object, a common prefix and a token; two common prefixes, one of them the first page's, no
    ///   object and a token; and an object, a common prefix without a prefix and no token
    /// - When:
    ///    - `listAll` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - each of the three requests sends "/" as the delimiter
    ///    - the result has the two objects and the three prefixes in the order of the pages, the repeated prefix twice;
    ///      the common prefix without a prefix is skipped, as in `list`
    ///
    func testExcludedSubpathsAreAggregatedAcrossPages() async throws {
        let scripted = scriptedClient(answering: [
            page(["photos/z.jpg"], prefixes: ["photos/2017/"], next: "token-2"),
            page([], prefixes: ["photos/2015/", "photos/2017/"], next: "token-3"),
            ListObjectsV2Output(commonPrefixes: [S3ClientTypes.CommonPrefix()], contents: [S3ClientTypes.Object(key: "photos/a.jpg")])
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let result = try await client.listAll(path: .fromString("photos/"), options: S3ListAllOptions(subpathStrategy: .exclude))

        let inputs = scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self)
        XCTAssertEqual(inputs.map(\.delimiter), ["/", "/", "/"])
        XCTAssertEqual(inputs.map(\.continuationToken), [nil, "token-2", "token-3"])
        XCTAssertEqual(result, S3ListAllResult(
            items: [S3Item(path: "photos/z.jpg"), S3Item(path: "photos/a.jpg")],
            excludedSubpaths: ["photos/2017/", "photos/2015/", "photos/2017/"]
        ))
        scripted.assertConsumed()
    }

    /// A page without a next token that S3 doesn't mark as truncated is the last, whether `IsTruncated` is false or
    /// missing.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with one page that has an object, a common prefix and no
    ///   next token, with `IsTruncated` false, and then with it missing
    /// - When:
    ///    - `listAll` is called for "photos/" with `.exclude`, once for each
    /// - Then:
    ///    - each sends one ListObjectsV2, with the delimiter and no continuation token
    ///    - each result is that page's object and prefix
    ///
    func testAPageWithoutATokenIsTheLast() async throws {
        for isTruncated in [false, nil] as [Bool?] {
            let scripted = scriptedClient(answering: [ListObjectsV2Output(
                commonPrefixes: [S3ClientTypes.CommonPrefix(prefix: "photos/2015/")],
                contents: [S3ClientTypes.Object(key: "photos/a.jpg")],
                isTruncated: isTruncated
            )])
            let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

            let result = try await client.listAll(path: .fromString("photos/"), options: S3ListAllOptions(subpathStrategy: .exclude))

            let label = "IsTruncated \(isTruncated.map(String.init) ?? "missing")"
            XCTAssertEqual(
                scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map { String(reflecting: $0) },
                [String(reflecting: expectedInput(delimiter: "/"))],
                label
            )
            XCTAssertEqual(
                result,
                S3ListAllResult(items: [S3Item(path: "photos/a.jpg")], excludedSubpaths: ["photos/2015/"]),
                label
            )
            scripted.assertConsumed()
        }
    }

    /// A later page that S3 marks as truncated but sends without a token is `.unknown`, and nothing is returned:
    /// ending there would pass the pages read so far off as the whole listing.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with a page that has an object and the token "token-2",
    ///   and then with a page that has an object, a common prefix, `IsTruncated` set and no next token
    /// - When:
    ///    - `listAll` is called for "photos/" with `.exclude`
    /// - Then:
    ///    - it throws `.unknown` saying S3 marked a page as truncated but sent no continuation token, suggesting a
    ///      retry, with no status, no S3 error code and nothing underneath
    ///    - two requests are sent, the second with "token-2"
    ///
    func testATruncatedPageWithoutATokenIsUnknown() async throws {
        let scripted = scriptedClient(answering: [
            page(["photos/a.jpg"], next: "token-2"),
            ListObjectsV2Output(
                commonPrefixes: [S3ClientTypes.CommonPrefix(prefix: "photos/2015/")],
                contents: [S3ClientTypes.Object(key: "photos/b.jpg")],
                isTruncated: true
            )
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let error = try await failure {
            try await client.listAll(path: .fromString("photos/"), options: S3ListAllOptions(subpathStrategy: .exclude))
        }

        assertS3Error(error, ExpectedS3Error(
            caseName: "unknown",
            description: "S3 marked a page as truncated but sent no continuation token.",
            suggestion: "Retry the operation."
        ))
        XCTAssertNil((error as? S3Error)?.underlyingError)
        XCTAssertEqual(scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.continuationToken), [nil, "token-2"])
        scripted.assertConsumed()
    }

    /// A page that S3 marks as truncated with an empty token is `.unknown` too: the empty token counts as none, so it
    /// is checked as a missing one is.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with a page that is marked as truncated,
    ///   has an object and has an empty `NextContinuationToken`, written as `<NextContinuationToken/>` and as an
    ///   element with no content
    /// - When:
    ///    - `listAll` is called once for each
    /// - Then:
    ///    - each throws `.unknown` saying S3 marked a page as truncated but sent no continuation token, suggesting a
    ///      retry, with nothing underneath, after one request
    ///
    func testATruncatedPageWithAnEmptyTokenIsUnknown() async throws {
        for element in ["<NextContinuationToken/>", "<NextContinuationToken></NextContinuationToken>"] {
            let engine = CapturingHTTPClient(respond: listResponse(
                "<IsTruncated>true</IsTruncated>\(element)<Contents><Key>photos/a.jpg</Key></Contents>"
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let error = try await failure { try await client.listAll(path: .fromString("photos/")) }

            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "S3 marked a page as truncated but sent no continuation token.",
                suggestion: "Retry the operation."
            ))
            XCTAssertNil((error as? S3Error)?.underlyingError, element)
            XCTAssertEqual(engine.requests.count, 1, element)
        }
    }

    /// An empty next token is no token, as Smithy's paginated trait says, so its page is the last: following it would
    /// send a `continuation-token` with no value.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with a page that has an object and an
    ///   empty `NextContinuationToken`, written as `<NextContinuationToken/>` and as an element with no content
    /// - When:
    ///    - `listAll` is called once for each
    /// - Then:
    ///    - each sends one request and returns that page's object
    ///
    func testAnEmptyTokenEndsTheListing() async throws {
        for element in ["<NextContinuationToken/>", "<NextContinuationToken></NextContinuationToken>"] {
            let engine = CapturingHTTPClient(respond: listResponse(
                "<IsTruncated>false</IsTruncated>\(element)<Contents><Key>photos/a.jpg</Key></Contents>"
            ))
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

            let result = try await client.listAll(path: .fromString("photos/"))

            XCTAssertEqual(engine.requests.count, 1, element)
            XCTAssertEqual(result, S3ListAllResult(items: [S3Item(path: "photos/a.jpg")], excludedSubpaths: []), element)
        }
    }

    /// The pages reach S3 as ListObjectsV2 queries that ask for URL-encoded keys, without `max-keys`, so each holds up
    /// to S3's default of 1,000 entries, and each page after the first sends the previous page's token, encoded by the
    /// SDK.
    ///
    /// - Given: a client whose HTTP engine records requests, and answers, URL-encoded as it says with `EncodingType`,
    ///   the first with a page that has an object, a common prefix and a token that holds "+", "/" and "=", and the
    ///   second with a page that has an object and no token
    /// - When:
    ///    - `listAll` is called for "photos/a b/" with `.exclude`
    /// - Then:
    ///    - both are GETs of "/" on the default bucket's regional host
    ///    - the first query is `list-type` 2, the prefix, the delimiter "/" and `encoding-type` url, with no `max-keys`
    ///      and no token; the second also has the token as `continuation-token`, percent-encoded, so its "+" is not
    ///      read as a space
    ///    - the result has both objects and the common prefix, decoded, with the space their "+" stands for
    ///
    func testThePagesAreListObjectsV2QueriesWithoutMaxKeys() async throws {
        let engine = CapturingHTTPClient(respond: listResponses(
            """
            <EncodingType>url</EncodingType><IsTruncated>true</IsTruncated>
            <NextContinuationToken>\(token)</NextContinuationToken>
            <Contents><Key>photos/a+b/1.jpg</Key></Contents><CommonPrefixes><Prefix>photos/a+b/2024/</Prefix></CommonPrefixes>
            """,
            then: "<EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>"
                + "<Contents><Key>photos/a+b/2.jpg</Key></Contents>"
        ))
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))

        let result = try await client.listAll(path: .fromString("photos/a b/"), options: S3ListAllOptions(subpathStrategy: .exclude))

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.method), [.get, .get])
        let urls = requests.compactMap(\.destination.url)
        guard urls.count == 2 else {
            return XCTFail("Expected two requests with URLs, not \(urls)")
        }
        XCTAssertEqual(urls.map(\.host), ["my-app-bucket.s3.us-east-1.amazonaws.com", "my-app-bucket.s3.us-east-1.amazonaws.com"])
        XCTAssertEqual(urls.map(\.path), ["/", "/"])
        XCTAssertEqual(
            queryItems(of: urls[0]),
            ["list-type": "2", "prefix": "photos/a b/", "delimiter": "/", "encoding-type": "url"]
        )
        XCTAssertEqual(queryItems(of: urls[1]), [
            "list-type": "2", "prefix": "photos/a b/", "delimiter": "/", "encoding-type": "url",
            "continuation-token": token
        ])
        XCTAssertEqual(
            percentEncodedQueryItem("continuation-token", of: urls[1]),
            "1ueGcxLPRx1Tr%2BXYExHnhbYLgveDs2J%2Fwm36Hy4vbOwM%3D"
        )
        XCTAssertEqual(result, S3ListAllResult(
            items: [S3Item(path: "photos/a b/1.jpg"), S3Item(path: "photos/a b/2.jpg")],
            excludedSubpaths: ["photos/a b/2024/"]
        ))
    }

    /// Every page goes to the bucket the option names, through the SDK client for its region, and never to the
    /// accelerate endpoint.
    ///
    /// - Given: a client with `useAccelerateEndpoint` on and a `buckets` entry "archive" in eu-west-1, whose HTTP engine
    ///   records requests and answers with a page that has a token, and then with a last page
    /// - When:
    ///    - `listAll` is called with `.fromOutputs(name: "archive")`
    /// - Then:
    ///    - both requests go to the archive bucket's regional host in eu-west-1, each signed for eu-west-1
    ///
    func testEveryPageUsesTheBucketOptionAndItsRegion() async throws {
        let engine = CapturingHTTPClient(respond: listResponses(
            "<IsTruncated>true</IsTruncated><NextContinuationToken>token-2</NextContinuationToken>",
            then: "<IsTruncated>false</IsTruncated>"
        ))
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true),
            dependencies: .test(engine: engine)
        )

        _ = try await client.listAll(path: .fromString("photos/"), options: S3ListAllOptions(bucket: .fromOutputs(name: "archive")))

        let requests = engine.requests
        XCTAssertEqual(requests.compactMap(\.destination.url?.host), [
            "my-archive.s3.eu-west-1.amazonaws.com", "my-archive.s3.eu-west-1.amazonaws.com"
        ])
        for request in requests {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/eu-west-1/s3/aws4_request"), authorization)
        }
    }

    /// A failure on a later page is thrown, and nothing is returned for the pages before it; neither the error's texts
    /// nor the log hold the path, though S3's message does.
    ///
    /// - Given: S3 answering the first request with a page that has an object and a token, and the second with 503
    ///   `SlowDown`, with a distinctive request ID and a message that holds the path, on a client whose SDK clients
    ///   never retry, and a sink recording every log line
    /// - When:
    ///    - `listAll` is called for a distinctive path
    /// - Then:
    ///    - it throws `.service` saying S3 could not complete the request, suggesting a later retry, with status 503 and
    ///      the code `SlowDown`, after two requests
    ///    - one debug line says the objects could not be listed, with the case, status, code and request ID, and
    ///      neither the description, the suggestion nor any log line holds the path
    ///
    func testAFailureOnALaterPageIsThrown() async throws {
        let sink = RecordingLogSink.shared
        let requestId = "REQ-\(UUID().uuidString)"
        let prefix = "private/secret-\(UUID().uuidString)/"
        let first = listResponse(
            "<IsTruncated>true</IsTruncated><NextContinuationToken>token-2</NextContinuationToken>"
                + "<Contents><Key>\(prefix)a.jpg</Key></Contents>"
        )
        let slowDown = S3Responses.respond(status: 503, body: S3Responses.errorXML(
            code: "SlowDown",
            message: "Please reduce your request rate for \(prefix)",
            requestId: requestId
        ))
        let calls = Counter()
        let engine = CapturingHTTPClient(respond: { request in
            try await (calls.increment() == 0 ? first : slowDown)(request)
        })
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))

        let error = try await failure { try await client.listAll(path: .fromString(prefix)) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "service",
            description: "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
            suggestion: "This is usually temporary. Retry the operation later.",
            statusCode: 503,
            s3ErrorCode: "SlowDown"
        ))
        XCTAssertEqual(engine.requests.count, 2)
        XCTAssertEqual(sink.recorded.filter { $0.contains(requestId) }, [
            "debug AmplifyS3Client: Could not list the objects: service, HTTP 503 SlowDown, request \(requestId)."
        ])
        let s3Error = try XCTUnwrap(error as? S3Error)
        XCTAssertFalse(s3Error.errorDescription.contains(prefix))
        XCTAssertFalse(s3Error.recoverySuggestion.contains(prefix))
        XCTAssertFalse(sink.recorded.contains { $0.contains(prefix) })
    }

    /// A page that sends back the continuation token its request sent would be read forever, so it is `.unknown`.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with a page whose next token is "token-2", and then, to
    ///   the request that sends "token-2", with a page that has another object and "token-2" again
    /// - When:
    ///    - `listAll` is called
    /// - Then:
    ///    - it throws `.unknown` saying S3 returned a continuation token it had already sent, suggesting a retry, with
    ///      no status, no S3 error code and nothing underneath
    ///    - two requests are sent, the second with "token-2"
    ///
    func testARepeatedTokenIsUnknown() async throws {
        let scripted = scriptedClient(answering: [
            page(["photos/a.jpg"], next: "token-2"),
            page(["photos/b.jpg"], next: "token-2")
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let error = try await failure { try await client.listAll(path: .fromString("photos/")) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "unknown",
            description: "S3 returned a continuation token it had already sent.",
            suggestion: "Retry the operation."
        ))
        XCTAssertNil((error as? S3Error)?.underlyingError)
        XCTAssertEqual(scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.continuationToken), [nil, "token-2"])
        scripted.assertConsumed()
    }

    /// A token that an earlier page sent, not only the one the request sent, would repeat pages forever, so a cycle of
    /// tokens is `.unknown` too.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with three pages, each with an object, whose next tokens
    ///   are "token-2", "token-3" and then "token-2" again
    /// - When:
    ///    - `listAll` is called
    /// - Then:
    ///    - it throws `.unknown` saying S3 returned a continuation token it had already sent, suggesting a retry, with
    ///      no status, no S3 error code and nothing underneath
    ///    - three requests are sent, with no token, "token-2" and "token-3", and no fourth
    ///
    func testATokenCycleIsUnknown() async throws {
        let scripted = scriptedClient(answering: [
            page(["photos/a.jpg"], next: "token-2"),
            page(["photos/b.jpg"], next: "token-3"),
            page(["photos/c.jpg"], next: "token-2")
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let error = try await failure { try await client.listAll(path: .fromString("photos/")) }

        assertS3Error(error, ExpectedS3Error(
            caseName: "unknown",
            description: "S3 returned a continuation token it had already sent.",
            suggestion: "Retry the operation."
        ))
        XCTAssertNil((error as? S3Error)?.underlyingError)
        XCTAssertEqual(
            scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.continuationToken),
            [nil, "token-2", "token-3"]
        )
        scripted.assertConsumed()
    }

    /// Tokens are compared byte for byte, as they are sent: two that are canonically equivalent but spelled with
    /// different scalars are different tokens, as they are to an endpoint, so the listing goes on.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with three pages, each with an object: the first with the
    ///   next token "x/cafe\u{301}", an "e" and a combining acute accent, the second with "x/caf\u{E9}", a precomposed
    ///   "\u{E9}", and the last with no token
    /// - When:
    ///    - `listAll` is called
    /// - Then:
    ///    - three requests are sent, the second and the third with those tokens byte for byte
    ///    - the result has the three objects
    ///
    func testTokensAreComparedByteForByte() async throws {
        let decomposed = "x/cafe\u{301}"
        let precomposed = "x/caf\u{E9}"
        let scripted = scriptedClient(answering: [
            page(["photos/a.jpg"], next: decomposed),
            page(["photos/b.jpg"], next: precomposed),
            page(["photos/c.jpg"])
        ])
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))

        let result = try await client.listAll(path: .fromString("photos/"))

        let tokens = scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map { $0.continuationToken.map { Array($0.utf8) } }
        XCTAssertEqual(tokens, [nil, Array(decomposed.utf8), Array(precomposed.utf8)])
        XCTAssertEqual(result.items.map(\.path), ["photos/a.jpg", "photos/b.jpg", "photos/c.jpg"])
        scripted.assertConsumed()
    }

    /// Invalid options, paths and buckets fail before anything is sent, checked in this order: the delimiter, the
    /// bucket, the path.
    ///
    /// - Given: a client whose credentials provider and identity ID provider count their calls, and whose HTTP engine
    ///   records requests
    /// - When:
    ///    - `listAll` is called with an empty `.exclude` delimiter, an empty path, a path that starts with "/", a path of
    ///      1,025 bytes, and a `fromOutputs` name that `buckets` does not have; then for an identity path with both an
    ///      empty delimiter and that name, and with the name alone; and for an empty path with that name
    /// - Then:
    ///    - each throws `.validation` with the texts of its first failing check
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
        let cases: [(S3Path, S3ListAllOptions, ExpectedS3Error)] = [
            (photos, S3ListAllOptions(subpathStrategy: .exclude(delimitedBy: "")), emptyDelimiter),
            (.fromString(""), S3ListAllOptions(), ExpectedS3Error(
                caseName: "validation",
                description: "The path is empty.",
                suggestion: "Pass a key prefix, such as \"public/\"."
            )),
            (.fromString("/photos/"), S3ListAllOptions(), ExpectedS3Error(
                caseName: "validation",
                description: "The path starts with \"/\".",
                suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of "
                    + "the key, remove it: \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )),
            (.fromString(String(repeating: "a", count: 1_024) + "/"), S3ListAllOptions(), ExpectedS3Error(
                caseName: "validation",
                description: "The path is 1025 bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                suggestion: "Use a shorter path."
            )),
            (photos, S3ListAllOptions(bucket: unknownName), unknownBucket),
            (identityPath, S3ListAllOptions(subpathStrategy: .exclude(delimitedBy: ""), bucket: unknownName), emptyDelimiter),
            (identityPath, S3ListAllOptions(bucket: unknownName), unknownBucket),
            (.fromString(""), S3ListAllOptions(bucket: unknownName), unknownBucket)
        ]
        for (path, options, expected) in cases {
            let error = try await failure { try await client.listAll(path: path, options: options) }

            assertS3Error(error, expected)
        }
        XCTAssertTrue(engine.requests.isEmpty)
        XCTAssertEqual(credentials.calls, 0)
        XCTAssertEqual(identityCalls.value, 0)
    }

    /// An identity path is resolved once for the whole listing: every page has the identity ID in its prefix, and the
    /// provider and the path's resolver are each called once.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with three pages linked by tokens, and whose identity ID
    ///   provider answers "us-east-1:identity-1" and counts its calls
    /// - When:
    ///    - `listAll` is called for `fromIdentityID { "private/\($0)/" }`, with a resolver that counts its calls
    /// - Then:
    ///    - the three requests have the prefix with the identity ID, and the provider and the resolver were each called
    ///      once
    ///
    func testAnIdentityPathIsResolvedOnceForEveryPage() async throws {
        let identityCalls = Counter()
        let resolverCalls = Counter()
        let scripted = scriptedClient(answering: [
            page(["private/us-east-1:identity-1/a.jpg"], next: "token-2"),
            page(["private/us-east-1:identity-1/b.jpg"], next: "token-3"),
            page(["private/us-east-1:identity-1/c.jpg"])
        ])
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(identityIDProvider: {
                identityCalls.increment()
                return "us-east-1:identity-1"
            }),
            dependencies: .test(serviceClientOverride: { _ in scripted })
        )

        let result = try await client.listAll(path: .fromIdentityID {
            resolverCalls.increment()
            return "private/\($0)/"
        })

        let prefix = "private/us-east-1:identity-1/"
        XCTAssertEqual(scripted.inputs("ListObjectsV2", as: ListObjectsV2Input.self).map(\.prefix), [prefix, prefix, prefix])
        XCTAssertEqual(identityCalls.value, 1)
        XCTAssertEqual(resolverCalls.value, 1)
        XCTAssertEqual(result.items.map(\.path), ["a.jpg", "b.jpg", "c.jpg"].map { prefix + $0 })
        scripted.assertConsumed()
    }

    /// A cancelled task sends nothing.
    ///
    /// - Given: a task that is cancelled before it calls `listAll`, on a client whose credentials provider and identity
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
                return try await client.listAll(path: path)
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

    /// A cancel while a page is in flight lets that page finish, and stops the listing before the next one.
    ///
    /// - Given: a client whose S3 calls are scripted to hold the first page, which has an object and a token, until the
    ///   test lets it go
    /// - When:
    ///    - the task is cancelled while the first page is in flight, and then the page is let go
    /// - Then:
    ///    - `listAll` throws `CancellationError`, after the one request
    ///
    func testACancelDuringAPageSendsNoNextPage() async throws {
        let gate = Gate()
        let first = page(["photos/a.jpg"], next: "token-2")
        let scripted = ScriptedS3ServiceClient()
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            await gate.wait()
            return first
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let task = Task { try await client.listAll(path: .fromString("photos/")) }
        let sent = await waitUntil { scripted.operations.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        do {
            let result = try await task.value
            XCTFail("Expected CancellationError, not \(result)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(scripted.operations, ["ListObjectsV2"])
        scripted.assertConsumed()
    }

    /// A cancel while a page is in flight is the cancel, even when that page then sends a token S3 already sent: as in
    /// `perform`, a failure after a cancel is reported as the cancel.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with a page that has an object and the token "token-2",
    ///   and then to hold a page that has an object and "token-2" again until the test lets it go
    /// - When:
    ///    - the task is cancelled while the second page is in flight, and then the page is let go
    /// - Then:
    ///    - `listAll` throws `CancellationError`, not `.unknown`, after the two requests
    ///
    func testACancelBeforeARepeatedTokenIsCancellationError() async throws {
        let gate = Gate()
        let repeated = page(["photos/b.jpg"], next: "token-2")
        let scripted = scriptedClient(answering: [page(["photos/a.jpg"], next: "token-2")])
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            await gate.wait()
            return repeated
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let task = Task { try await client.listAll(path: .fromString("photos/")) }
        let sent = await waitUntil { scripted.operations.count == 2 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        do {
            let result = try await task.value
            XCTFail("Expected CancellationError, not \(result)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(scripted.operations, ["ListObjectsV2", "ListObjectsV2"])
        scripted.assertConsumed()
    }

    /// A cancel while the last page is in flight returns the listing, since a success is never reported as cancelled.
    ///
    /// - Given: a client whose S3 calls are scripted to answer with a page that has an object and a token, and then to
    ///   hold the last page, which has an object and no token, until the test lets it go
    /// - When:
    ///    - the task is cancelled while the last page is in flight, and then the page is let go
    /// - Then:
    ///    - `listAll` returns both objects, after two requests
    ///
    func testACancelDuringTheLastPageReturnsTheListing() async throws {
        let gate = Gate()
        let last = page(["photos/b.jpg"])
        let scripted = scriptedClient(answering: [page(["photos/a.jpg"], next: "token-2")])
        scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in
            await gate.wait()
            return last
        }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let task = Task { try await client.listAll(path: .fromString("photos/")) }
        let sent = await waitUntil { scripted.operations.count == 2 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let result = try await task.value

        XCTAssertEqual(result, S3ListAllResult(items: [S3Item(path: "photos/a.jpg"), S3Item(path: "photos/b.jpg")], excludedSubpaths: []))
        XCTAssertEqual(scripted.operations, ["ListObjectsV2", "ListObjectsV2"])
        scripted.assertConsumed()
    }

    // MARK: - Helpers

    /// The ListObjectsV2 input for "photos/" on the default bucket, with the URL encoding type and no `maxKeys`, and
    /// these fields.
    private func expectedInput(token: String? = nil, delimiter: String? = nil) -> ListObjectsV2Input {
        ListObjectsV2Input(
            bucket: "my-app-bucket",
            continuationToken: token,
            delimiter: delimiter,
            encodingType: .url,
            prefix: "photos/"
        )
    }

    /// A page with an object for each key, a common prefix for each prefix, and `next` as its next token.
    private func page(_ keys: [String], prefixes: [String] = [], next: String? = nil) -> ListObjectsV2Output {
        ListObjectsV2Output(
            commonPrefixes: prefixes.map { S3ClientTypes.CommonPrefix(prefix: $0) },
            contents: keys.map { S3ClientTypes.Object(key: $0) },
            isTruncated: next != nil,
            nextContinuationToken: next
        )
    }

    /// A scripted S3 client that answers the next ListObjectsV2 calls with `pages`, in order.
    private func scriptedClient(answering pages: [ListObjectsV2Output]) -> ScriptedS3ServiceClient {
        let scripted = ScriptedS3ServiceClient()
        for page in pages {
            scripted.once("ListObjectsV2") { (_: ListObjectsV2Input) in page }
        }
        return scripted
    }

    /// Answers the first request with a ListObjectsV2 body that holds `first`, and every later one with one that holds
    /// `last`.
    private func listResponses(_ first: String, then last: String) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        let first = listResponse(first)
        let last = listResponse(last)
        let calls = Counter()
        return { request in
            try await (calls.increment() == 0 ? first : last)(request)
        }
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
        _ body: () async throws -> S3ListAllResult
    ) async throws -> Error {
        do {
            let result = try await body()
            XCTFail("Expected an error, not \(result)", file: file, line: line)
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
