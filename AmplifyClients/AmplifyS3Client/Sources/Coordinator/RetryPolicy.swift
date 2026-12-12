//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// How a presigned transfer request whose attempt failed is retried. A request is one part of a multipart upload, or a
/// whole single-part upload or download, and each has its own `RetryBudget`.
///
/// - A transient failure is retried after a full-jitter backoff: a random time below
///   `min(20 s, 0.5 s × 2^(failures - 1))`. A request has 1 + 3 attempts, and the fourth failure fails it with that
///   attempt's error.
/// - An expired presigned URL, S3's 403 `AccessDenied` "Request has expired" or its 400 `ExpiredToken`, is presigned
///   again once, at once, and that attempt doesn't count. A later expiry counts as a transient failure, and its retry
///   presigns again too.
/// - A task the system cancelled is transient; the coordinator's own cancellations never reach the policy.
/// - Any other failure fails the request at once with its error.
struct RetryPolicy: Sendable {
    /// What a failed attempt's error says about the next one.
    enum Classification: Sendable, Equatable {
        /// The presigned URL, or the session token signed into it, expired.
        case expiredURL
        /// The next attempt may succeed.
        case transient
        /// The next attempt would fail the same way.
        case permanent
    }

    /// Attempts per request, the first included.
    static let maximumAttempts = 4
    /// The bound of the first backoff, in seconds; each later bound doubles it.
    static let baseDelay: TimeInterval = 0.5
    /// The largest bound, in seconds.
    static let maximumDelay: TimeInterval = 20

    /// A random value in `0 ..< 1`, for the jitter.
    let random: @Sendable () -> Double

    /// What to do after an attempt failed with `error`, counting it in `budget`.
    func decision(after error: Error, budget: inout RetryBudget) -> RetryDecision {
        let classification = Self.classify(error)
        if classification == .expiredURL, !budget.hasRepresigned {
            budget.hasRepresigned = true
            return .represign
        }
        guard classification != .permanent else {
            return .fail(error)
        }
        budget.failures += 1
        guard budget.failures < Self.maximumAttempts else {
            return .fail(error)
        }
        return .retry(after: random() * Self.backoffBound(afterFailures: budget.failures))
    }

    /// The bound a backoff is drawn below after `failures` counted failures.
    static func backoffBound(afterFailures failures: Int) -> TimeInterval {
        min(maximumDelay, baseDelay * pow(2, Double(max(failures - 1, 0))))
    }

    static func classify(_ error: Error) -> Classification {
        if let failure = error as? TransferResponseFailure {
            return classify(failure)
        }
        let nsError = error as NSError
        switch nsError.domain {
        case NSURLErrorDomain:
            return transientURLErrorCodes.contains(nsError.code) ? .transient : .permanent
        case "kCFErrorDomainCFNetwork":
            let codes = S3ErrorMapper.networkURLErrorCodes.union(S3ErrorMapper.hostLookupURLErrorCodes)
                .union(S3ErrorMapper.cfNetworkHostLookupCodes)
            return codes.contains(nsError.code) ? .transient : .permanent
        case NSPOSIXErrorDomain:
            return S3ErrorMapper.networkPOSIXCodes.contains(Int32(truncatingIfNeeded: nsError.code)) ? .transient : .permanent
        default:
            return .permanent
        }
    }

    /// The statuses S3 answers with when it may take the request later.
    static let transientStatuses: Set<Int> = [429, 500, 502, 503, 504]

    /// URL loading failures a later attempt may not hit: network and host lookup failures, unreadable responses, a
    /// background session that disconnected, and a task the system cancelled.
    static let transientURLErrorCodes: Set<Int> = S3ErrorMapper.networkURLErrorCodes
        .union(S3ErrorMapper.hostLookupURLErrorCodes)
        .union([
            NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse, NSURLErrorCannotDecodeRawData,
            NSURLErrorCannotDecodeContentData, NSURLErrorBackgroundSessionWasDisconnected, NSURLErrorCancelled
        ])

    /// Whether S3 refused a presigned request because its URL expired, or the session token signed into it did.
    static func isExpiredURL(_ failure: TransferResponseFailure) -> Bool {
        switch (failure.statusCode, failure.s3ErrorCode) {
        case (403, "AccessDenied"?):
            failure.message?.hasPrefix("Request has expired") == true
        case (400, "ExpiredToken"?):
            true
        default:
            false
        }
    }

    private static func classify(_ failure: TransferResponseFailure) -> Classification {
        if isExpiredURL(failure) {
            return .expiredURL
        }
        if let code = failure.s3ErrorCode, S3ErrorMapper.transientCodes.contains(code) {
            return .transient
        }
        return transientStatuses.contains(failure.statusCode) ? .transient : .permanent
    }
}

/// One request's attempts so far, against `RetryPolicy.maximumAttempts`.
struct RetryBudget: Sendable, Equatable {
    /// The failed attempts that count.
    fileprivate(set) var failures = 0
    /// Whether the one free presign after an expired URL is spent.
    fileprivate(set) var hasRepresigned = false
}

/// What to do after a request's attempt failed.
enum RetryDecision: Sendable {
    /// Presign the request again and send it at once; the failed attempt doesn't count.
    case represign
    /// Presign the request again and send it after `delay` seconds.
    case retry(after: TimeInterval)
    /// Fail the request with `error`, the last attempt's.
    case fail(any Error)
}
