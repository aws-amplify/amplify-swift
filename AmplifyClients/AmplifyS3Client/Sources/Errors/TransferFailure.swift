//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The error under an `S3Error.transfer` that no S3 response explains: a stall, or startup cleanup's abort.
struct TransferFailure: Error, Sendable {
    enum Reason: Sendable, Equatable {
        /// The upload made no progress for its stall timeout.
        case stall
        /// The multipart upload is to be aborted: a multipart upload found in the transfer store fails with it if the
        /// client can't resume it, or if startup cleanup stopped it since it had not run for more than 7 days (§5.9).
        /// Its abort is left to startup cleanup, which the error doesn't wait for and which may fail. A failed part's
        /// error is the upload's, a cancel is `.cancelled`, and an upload S3 no longer has, its 404 `NoSuchUpload`, is
        /// `.notFound`, with the response underneath.
        case multipartAborted
    }

    let reason: Reason
    /// What caused it, if anything did.
    let cause: Error?

    init(reason: Reason, cause: Error? = nil) {
        self.reason = reason
        self.cause = cause
    }
}

extension S3Error {
    /// An upload its stall watchdog stopped after `timeout` seconds without progress while it was sending.
    static func stalled(after timeout: TimeInterval) -> S3Error {
        .transfer(
            "The upload made no progress for \(describe(seconds: timeout)), so it was stopped.",
            "Check the network connection, then upload again. progressStallTimeout sets how long an upload may go "
                + "without progress while it is sending.",
            TransferFailure(reason: .stall)
        )
    }

    /// "1 second", "0.25 seconds" or "90 seconds": rounded to the millisecond, never with an exponent. One that would
    /// round to 0 is given to the nanosecond, the least the watchdog waits, so a valid timeout never reads as 0.
    private static func describe(seconds: TimeInterval) -> String {
        var number = seconds < 0.0005 ? String(format: "%.9f", max(seconds, 1e-9)) : String(format: "%.3f", seconds)
        while number.hasSuffix("0") {
            number.removeLast()
        }
        if number.hasSuffix(".") {
            number.removeLast()
        }
        return number == "1" ? "1 second" : "\(number) seconds"
    }
}
