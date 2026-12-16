//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The object a download's response headers describe.
final class DownloadedObjectTests: XCTestCase {

    /// The object's size comes from `Content-Range`'s complete length, else from a whole response's `Content-Length`.
    ///
    /// - Given: responses with a complete length in `Content-Range`, an unknown one, a malformed one, a 200 with
    ///   `Content-Length`, a 206 with only `Content-Length`, and a 200 with neither
    /// - When:
    ///    - each one's object size is read
    /// - Then:
    ///    - it is the complete length, none, none, the `Content-Length`, none and none
    ///
    func testTheObjectsSizeComesFromContentRangeElseContentLength() {
        let cases: [(Int, [String: String], Int64?)] = [
            (206, ["Content-Range": "bytes 100-199/5000", "Content-Length": "100"], 5_000),
            (206, ["Content-Range": "bytes 100-199/*", "Content-Length": "100"], nil),
            (206, ["Content-Range": "bytes 100-199", "Content-Length": "100"], nil),
            (200, ["Content-Length": "1234"], 1_234),
            (206, ["Content-Length": "100"], nil),
            (200, [:], nil)
        ]
        for (status, headers, size) in cases {
            XCTAssertEqual(TaskResponse(statusCode: status, headers: headers).objectSize, size, "\(status) \(headers)")
        }
    }

    /// The metadata is the `x-amz-meta-` headers without that prefix, whatever case URLSession reports them in.
    ///
    /// - Given: a response with two metadata headers, one named in mixed case, a header that is only the prefix, and
    ///   other headers
    /// - When:
    ///    - its item is read
    /// - Then:
    ///    - the metadata holds the two entries, named in lowercase without the prefix, and nothing else
    ///
    func testTheMetadataIsTheMetaHeadersWithoutThePrefix() {
        let response = TaskResponse(statusCode: 200, headers: [
            "X-Amz-Meta-Camera-Model": "X100",
            "x-amz-meta-color": "blue",
            "x-amz-meta-": "empty",
            "x-amz-version-id": "version-1",
            "Content-Type": "image/jpeg"
        ])

        let item = S3Item(key: "public/photo.jpg", downloadResponse: response)

        XCTAssertEqual(item.metadata, ["camera-model": "X100", "color": "blue"])
        XCTAssertEqual(item.versionID, "version-1")
        XCTAssertEqual(item.contentType, "image/jpeg")
    }

    /// `Last-Modified` is read as an IMF-fixdate in GMT, and a date in another form is none.
    ///
    /// - Given: an IMF-fixdate, an ISO 8601 date and an empty string
    /// - When:
    ///    - each is read as an HTTP date
    /// - Then:
    ///    - the first is that instant, and the others are none
    ///
    func testLastModifiedIsAnHTTPDate() {
        XCTAssertEqual(HTTPDate.date(from: "Wed, 21 Oct 2026 07:28:00 GMT"), ISO8601DateFormatter().date(from: "2026-10-21T07:28:00Z"))
        XCTAssertNil(HTTPDate.date(from: "2026-10-21T07:28:00Z"))
        XCTAssertNil(HTTPDate.date(from: ""))
    }

    /// An item has only what its response sends.
    ///
    /// - Given: a 200 response with no headers
    /// - When:
    ///    - its item is read
    /// - Then:
    ///    - the item has the key, and no size, date, ETag, content type, metadata or version ID
    ///
    func testAnItemHasOnlyWhatItsResponseSends() {
        XCTAssertEqual(S3Item(key: "public/photo.jpg", downloadResponse: TaskResponse(statusCode: 200)), S3Item(path: "public/photo.jpg"))
    }
}
