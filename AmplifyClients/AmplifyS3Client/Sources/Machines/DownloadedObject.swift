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
            versionId: response.header("x-amz-version-id")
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
