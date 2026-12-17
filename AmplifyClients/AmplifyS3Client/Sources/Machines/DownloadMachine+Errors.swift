//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Errors

extension DownloadMachine {
    static let cancelled = S3Error.cancelled("The download was cancelled.", "Start the download again.")

    static func negativeRange(_ range: S3ByteRange) -> S3Error {
        .validation(
            "bytesRange starts at byte \(range.lowerBound); it must start at byte 0 or later.",
            "Pass offsets that count from 0, such as .closed(0...1_023) for the first KiB, or .from(1_024) for the rest of "
                + "the object after it."
        )
    }

    /// A new download's response that isn't the range asked for, as from an endpoint that ignores `Range` and sends the
    /// whole object with a 200.
    static func notTheRange(_ response: TaskResponse) -> S3Error {
        .service(
            "The response is not the byte range asked for. S3 returned HTTP \(response.statusCode).",
            "Check the endpoint and any HTTP interceptors set in configureClient: S3 answers a range with its bytes.",
            TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: nil)
        )
    }

    /// A staged download that couldn't be read, as when the object is too large for memory: starting again could fail
    /// the same way, so the suggestion names `downloadFile`.
    static func unreadable(_ error: Error) -> S3Error {
        .localFile(
            "The downloaded object could not be read into memory.",
            "Start the download again; for a large object, use downloadFile instead.",
            error
        )
    }
}
