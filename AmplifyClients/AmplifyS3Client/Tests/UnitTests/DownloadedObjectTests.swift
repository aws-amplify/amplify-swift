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

    /// `Content-Range` reads as its first and last bytes and the complete length, which may be unknown; any other form
    /// doesn't read.
    ///
    /// - Given: the values "bytes 100-199/5000", "bytes 0-0/1", "bytes 100-199/*", "bytes */5000", "bytes 100-199",
    ///   "bytes 200-100/5000", "bytes 100-199/x", "items 100-199/5000" and none
    /// - When:
    ///    - each response's content range is read
    /// - Then:
    ///    - the first three read as 100, 199 and 5,000; 0, 0 and 1; and 100, 199 and no length; the others don't read
    ///
    func testContentRangeReadsItsBytesAndLength() {
        let cases: [(String?, String)] = [
            ("bytes 100-199/5000", "100 199 5000"),
            ("bytes 0-0/1", "0 0 1"),
            ("bytes 100-199/*", "100 199 *"),
            ("bytes */5000", "none"),
            ("bytes 100-199", "none"),
            ("bytes 200-100/5000", "none"),
            ("bytes 100-199/x", "none"),
            ("items 100-199/5000", "none"),
            (nil, "none")
        ]
        for (value, expected) in cases {
            let response = TaskResponse(statusCode: 206, headers: value.map { ["Content-Range": $0] } ?? [:])
            let read = response.contentRange.map { "\($0.first) \($0.last) \($0.complete.map(String.init) ?? "*")" } ?? "none"
            XCTAssertEqual(read, expected, "\(String(describing: value))")
        }
    }

    /// A response holds a range's bytes only if it ends at the range's last byte the object has and its file holds the
    /// bytes from the range's first to there; a 200, the whole object, holds only a range from byte 0 that reaches the
    /// object's end. A response that doesn't say enough holds whatever it has.
    ///
    /// - Given: 206 and 200 responses with and without `Content-Range` or `Content-Length`, staged files of several
    ///   sizes or none known, and closed ranges, ranges from an offset, and no range
    /// - When:
    ///    - each is asked whether it holds its range's bytes
    /// - Then:
    ///    - each answer is the table's
    ///
    func testAResponseHoldsTheBytesItsRangeAsksFor() {
        let cases: [(Int, String?, Int64?, S3ByteRange?, Bool)] = [
            // Inside the object: the range's 1,000 bytes, ending at its last.
            (206, "bytes 1400-1999/9000", 1_000, .closed(1_000 ... 1_999), true),
            (206, "bytes 1400-1999/9000", 1_001, .closed(1_000 ... 1_999), false),
            (206, "bytes 1400-1999/9000", 999, .closed(1_000 ... 1_999), false),
            (206, "bytes 1400-1998/9000", 999, .closed(1_000 ... 1_999), false),
            // Past the object's end: up to its last byte.
            (206, "bytes 4000-9999/10000", 9_000, .closed(1_000 ... .max), true),
            (206, "bytes 4000-9999/10000", 10_000, .closed(1_000 ... .max), false),
            // From an offset, and with no range: to the object's end.
            (206, "bytes 3000-9999/10000", 9_000, .from(1_000), true),
            (206, "bytes 3000-9999/10000", 9_500, .from(1_000), false),
            (206, "bytes 3000-9998/10000", 8_999, .from(1_000), false),
            (206, "bytes 500-999/1000", 1_000, nil, true),
            (206, "bytes 500-999/1000", 500, nil, false),
            // No file size: only the end is checked.
            (206, "bytes 1400-1999/9000", nil, .closed(1_000 ... 1_999), true),
            (206, "bytes 1400-1998/9000", nil, .closed(1_000 ... 1_999), false),
            // An unknown length, a Content-Range that doesn't read, or none: nothing to check.
            (206, "bytes 1400-1999/*", 1_100, .closed(1_000 ... 1_999), true),
            (206, "bytes 1400-1999", 1_100, .closed(1_000 ... 1_999), true),
            (206, nil, 1_100, .closed(1_000 ... 1_999), true)
        ]
        for (status, contentRange, fileSize, range, holds) in cases {
            let response = TaskResponse(statusCode: status, headers: contentRange.map { ["Content-Range": $0] } ?? [:], fileSize: fileSize)
            XCTAssertEqual(response.holdsBytes(of: range), holds, "\(status) \(String(describing: contentRange)) \(String(describing: fileSize)) \(String(describing: range))")
        }
        let wholes: [(String?, Int64?, S3ByteRange?, Bool)] = [
            // A 200 is the whole object: a range from byte 0 that reaches its end, or no range.
            ("9000", 9_000, .closed(1_000 ... 1_999), false),
            ("9000", 9_000, .from(1_000), false),
            ("9000", 9_000, .closed(0 ... 8_998), false),
            ("9000", 9_000, .closed(0 ... 8_999), true),
            ("9000", 9_000, .closed(0 ... .max), true),
            ("9000", 9_000, .from(0), true),
            ("9000", 9_000, nil, true),
            ("9000", 8_000, nil, false),
            ("9000", nil, nil, true),
            (nil, 8_000, nil, true)
        ]
        for (length, fileSize, range, holds) in wholes {
            let response = TaskResponse(statusCode: 200, headers: length.map { ["Content-Length": $0] } ?? [:], fileSize: fileSize)
            XCTAssertEqual(response.holdsBytes(of: range), holds, "200 \(String(describing: length)) \(String(describing: fileSize)) \(String(describing: range))")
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
