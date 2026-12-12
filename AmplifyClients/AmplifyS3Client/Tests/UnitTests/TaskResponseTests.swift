//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TaskResponseTests: XCTestCase {

    /// A task response's headers are looked up ignoring case, as URLSession reports names in a case of its own.
    ///
    /// - Given: the headers `HTTPURLResponse.allHeaderFields` gives for S3's response with an ETag, a version ID and a
    ///   request ID, and a response whose names differ only in case
    /// - When:
    ///    - they are looked up in S3's case, in lowercase and in uppercase, and a failure is read from a 301, as a
    ///      machine reads one
    /// - Then:
    ///    - every lookup finds its value and a missing header is `nil`; of names that differ only in case, the first
    ///      in sorted order keeps its value; the failure has the request ID and the bucket's region
    ///
    func testATaskResponsesHeadersAreLookedUpIgnoringCase() throws {
        let url = try XCTUnwrap(URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/public/a.txt"))
        let reported = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "ETag": "\"etag\"",
            "x-amz-version-id": "version-1",
            "x-amz-request-id": "request-1"
        ])
        let fields = try XCTUnwrap(reported?.allHeaderFields as? [String: String])
        let response = TaskResponse(statusCode: 200, headers: fields)

        XCTAssertEqual(response.header("ETag"), "\"etag\"")
        XCTAssertEqual(response.header("etag"), "\"etag\"")
        XCTAssertEqual(response.header("X-Amz-Version-Id"), "version-1")
        XCTAssertEqual(response.header("x-amz-request-id"), "request-1")
        XCTAssertNil(response.header("Content-Type"))
        XCTAssertEqual(TaskResponse(statusCode: 200, headers: ["etag": "b", "ETag": "a"]).header("ETag"), "a")

        let redirect = TaskResponse(statusCode: 301, headers: ["X-Amz-Request-Id": "request-2", "X-Amz-Bucket-Region": "eu-west-1"])
        let failure = TransferResponseFailure(statusCode: redirect.statusCode, header: redirect.header, body: redirect.body)
        XCTAssertEqual(failure.requestId, "request-2")
        XCTAssertEqual(failure.bucketRegion, "eu-west-1")
    }

    /// A download's response carries the file its body was staged in, and its error body; an upload's carries no file.
    ///
    /// - Given: a staged file, and S3's error XML
    /// - When:
    ///    - a download's 403 response is made with both, and an upload's 200 with neither
    /// - Then:
    ///    - the download's keeps the file, and a failure read from it has S3's code; the upload's has no file or body
    ///
    func testADownloadsResponseCarriesItsStagedFile() {
        let file = URL(fileURLWithPath: "/private/var/staged/download", isDirectory: false)
        let xml = Data("<Error><Code>AccessDenied</Code><Message>Request has expired</Message></Error>".utf8)
        let download = TaskResponse(statusCode: 403, body: xml, file: file)
        XCTAssertEqual(download.file, file)
        let failure = TransferResponseFailure(statusCode: download.statusCode, header: download.header, body: download.body)
        XCTAssertEqual(failure.s3ErrorCode, "AccessDenied")
        XCTAssertEqual(RetryPolicy.classify(failure), .expiredURL)

        let upload = TaskResponse(statusCode: 200)
        XCTAssertNil(upload.file)
        XCTAssertNil(upload.body)
    }
}
