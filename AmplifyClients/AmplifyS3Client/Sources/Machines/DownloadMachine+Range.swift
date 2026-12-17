//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The range

extension DownloadMachine {
    /// The most bytes a task made from resume data may report for the range: a closed range's size, or for one from an
    /// offset the total its earlier response gave, if any; more means S3 sent the whole object. `nil` without a range.
    var resumedRangeLimit: Int64? {
        guard let range else {
            return nil
        }
        if case .from = range {
            return total
        }
        return range.size
    }
}

extension S3ByteRange {
    /// The first byte asked for.
    var lowerBound: Int64 {
        switch self {
        case .closed(let range): range.lowerBound
        case .from(let offset): offset
        }
    }

    /// The bytes a closed range holds, at most `Int64.max`; `nil` for a range from an offset, whose size only S3's
    /// response gives, and for one that starts below 0.
    var size: Int64? {
        guard case .closed(let range) = self, range.lowerBound >= 0 else {
            return nil
        }
        let (size, overflow) = (range.upperBound - range.lowerBound).addingReportingOverflow(1)
        return overflow ? .max : size
    }

    /// The `Range` header's value: `bytes=L-U`, or `bytes=N-`.
    var headerValue: String {
        switch self {
        case .closed(let range): "bytes=\(range.lowerBound)-\(range.upperBound)"
        case .from(let offset): "bytes=\(offset)-"
        }
    }
}
