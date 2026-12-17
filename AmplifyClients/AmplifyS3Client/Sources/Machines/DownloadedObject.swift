//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension S3Item {
    /// The object a download's response describes, read as `getProperties` reads a HeadObject's: the ETag, version
    /// ID, content type and `x-amz-meta-` headers as S3 sends them, `Last-Modified` as a date, and the whole object's
    /// size, from `Content-Range` for a range, else from `Content-Length`.
    init(key: String, downloadResponse response: TaskResponse) {
        self.init(
            path: key,
            size: response.objectSize,
            lastModified: response.header("Last-Modified").flatMap(HTTPDate.date(from:)),
            eTag: response.header("ETag"),
            contentType: response.header("Content-Type"),
            metadata: response.userMetadata,
            versionID: response.header("x-amz-version-id")
        )
    }
}

extension TaskResponse {
    /// The whole object's size: the complete length in `Content-Range`, such as 5000 in "bytes 100-199/5000", or a
    /// whole response's `Content-Length`; `nil` when the response doesn't give it.
    var objectSize: Int64? {
        if let contentRange = header("Content-Range") {
            guard let slash = contentRange.lastIndex(of: "/") else {
                return nil
            }
            return Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
        }
        guard statusCode == 200 else {
            return nil
        }
        return header("Content-Length").flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The bytes a 206 holds, by its `Content-Range`, such as "bytes 100-199/5000".
    struct ContentRange: Equatable {
        let first: Int64
        let last: Int64
        /// The object's whole size; `nil` for "*".
        let complete: Int64?
    }

    /// `Content-Range`'s first and last bytes and the object's complete length, such as 100, 199 and 5000 in
    /// "bytes 100-199/5000", the length `nil` for "*"; `nil` without the header, or for one that doesn't read.
    var contentRange: ContentRange? {
        guard let value = header("Content-Range"), value.hasPrefix("bytes "),
              let slash = value.firstIndex(of: "/"), let dash = value[..<slash].firstIndex(of: "-"),
              let first = Int64(value[value.index(value.startIndex, offsetBy: 6) ..< dash].trimmingCharacters(in: .whitespaces)),
              let last = Int64(value[value.index(after: dash) ..< slash].trimmingCharacters(in: .whitespaces)),
              first >= 0, first <= last else {
            return nil
        }
        let length = value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard length == "*" || Int64(length) != nil else {
            return nil
        }
        return ContentRange(first: first, last: last, complete: Int64(length))
    }

    /// Whether the staged file holds exactly the bytes `range` asks for, from its first byte, F, to the last one the
    /// object has, E: a 206 must end at E, by its `Content-Range`, and a 200, the whole object, is the range only when
    /// F is 0 and E the object's last byte; the file must then hold E - F + 1 bytes. `true` when the response doesn't
    /// say enough to check.
    func holdsBytes(of range: S3ByteRange?) -> Bool {
        let size: Int64
        switch statusCode {
        case 206:
            guard let contentRange, let complete = contentRange.complete else {
                return true
            }
            size = complete
            guard contentRange.last == Self.lastByte(of: range, inObjectOf: size) else {
                return false
            }
        case 200:
            guard let length = header("Content-Length").flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }) else {
                return true
            }
            size = length
            guard (range?.lowerBound ?? 0) == 0, Self.lastByte(of: range, inObjectOf: size) == size - 1 else {
                return false
            }
        default:
            return true
        }
        let expected = Self.lastByte(of: range, inObjectOf: size) - (range?.lowerBound ?? 0) + 1
        return fileSize.map { $0 == expected } ?? true
    }

    /// The last byte of `range` an object of `size` bytes has: a closed range's upper bound, or the object's last byte
    /// when that comes first, as for a range from an offset or none.
    private static func lastByte(of range: S3ByteRange?, inObjectOf size: Int64) -> Int64 {
        guard case .closed(let closed)? = range else {
            return size - 1
        }
        return min(closed.upperBound, size - 1)
    }

    /// The `x-amz-meta-` headers without that prefix; their names are lowercase, as S3 stores them.
    var userMetadata: [String: String] {
        let prefix = "x-amz-meta-"
        var metadata: [String: String] = [:]
        for (name, value) in headers where name.hasPrefix(prefix) && name.count > prefix.count {
            metadata[String(name.dropFirst(prefix.count))] = value
        }
        return metadata
    }
}

/// HTTP's IMF-fixdate, such as "Wed, 21 Oct 2026 07:28:00 GMT", in the format the SDK reads `Last-Modified` with.
enum HTTPDate {
    static func date(from text: String) -> Date? {
        // A formatter per date: `DateFormatter` isn't `Sendable`, and a download reads one date.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }
}
