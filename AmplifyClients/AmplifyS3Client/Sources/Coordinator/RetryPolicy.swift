//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
import Foundation
import SmithySerialization

/// How a presigned transfer request whose attempt failed is retried. A request is one part of a multipart upload, or a
/// whole single-part upload or download, and each has its own `RetryBudget`.
///
/// - A transient failure is retried after a full-jitter backoff: a random time below `0.5 s × 2^(n - 1)` after its nth
///   counted failure. A request has 1 + 3 attempts, and the fourth such failure fails it with that attempt's error.
/// - Throttling, a 429 or S3's `SlowDown` or `Throttling`, is counted apart, with 1 + 7 attempts. Its full-jitter
///   bounds double up to `maximumDelay`: 0.5, 1, 2, 4, 8, 16 and 20 s, at most 51.5 s of backoff in all.
/// - A missing or lost network connection, -1009 or -1005, is counted apart too, with 1 + 9 attempts. The macOS and
///   visionOS session doesn't wait for connectivity, so while the device is offline every attempt fails at once; these
///   backoffs are equal jitter, half to all of each bound, so the nine retries wait 45.75 to 91.5 s in all. A timeout
///   stays transient, since each one has already waited out the session's request timeout, and so does a failed host
///   lookup, so a wrong region still fails fast.
/// - An expired presigned URL, S3's 403 `AccessDenied` "Request has expired", or a session token signed into it that S3
///   refuses with its 400 `ExpiredToken` or `TokenRefreshRequired`, is presigned again at once. An attempt whose task
///   ended after its URL had expired, by the wall clock, waited longer than the URL lives, in URLSession's queue or
///   while the app was suspended, so its expiry never counts. Of the other expiries the first is free, and a later one
///   counts as a transient failure, whose retry presigns again too, so a device clock far behind S3's still fails the
///   request.
/// - A task the system cancelled is transient; the coordinator's own cancellations never reach the policy. So is a task
///   the session refused as it closed, which while transfers run means the system invalidated it: the next attempt
///   gets a new session.
/// - A presign whose credentials provider failed, `S3Error.credentials`, is as the provider's error says: transient
///   when it is a `CredentialsError` with disposition `.retryWithBackoff`, and nothing under it is read; another error,
///   such as a lost network connection a custom provider threw, keeps its class when a retry may help; any other, or
///   none, is permanent.
/// - Any other failure fails the request at once with its error.
/// - A presign that fails for a reason that may pass, as `classify(sdkCallError:)` has it, and a task the session
///   refuses count in the request's budget too, and its next attempt starts over: `decision(afterSDKCallError:budget:)`
///   and `decision(afterRefusal:budget:)`.
/// - A multipart upload's CompleteMultipartUpload, an SDK call, has a budget of its own: `completeDecision`.
/// - The ListParts that checks a multipart upload found in the store counts as a presign's failure does, but once its
///   budget is spent a failure that may pass is sent again every 10 to 20 s, until S3 answers or refuses it:
///   `checkDecision(afterSDKCallError:budget:)`.
struct RetryPolicy: Sendable {
    /// What a failed attempt's error says about the next one.
    enum Classification: Sendable, Equatable {
        /// The presigned URL, or the session token signed into it, expired, or the token must be refreshed.
        case expiredURL
        /// S3 asked for fewer requests: a 429, or the code `SlowDown` or `Throttling`.
        case throttled
        /// The device had no network connection, or lost the request's: `NSURLErrorNotConnectedToInternet` or
        /// `NSURLErrorNetworkConnectionLost`, in the URL or CFNetwork domain.
        case connectivity
        /// The next attempt may succeed.
        case transient
        /// The next attempt would fail the same way.
        case permanent
    }

    /// Attempts per request, the first included.
    static let maximumAttempts = 4
    /// Attempts per request while S3 throttles it: 1 + 7, enough doublings from `baseDelay` to reach `maximumDelay`.
    static let maximumThrottledAttempts = 8
    /// Attempts per request while the device has no network connection: 1 + 9, at least 45 s of backoff in all.
    static let maximumConnectivityAttempts = 10
    /// The bound of the first backoff, in seconds; each later bound doubles it.
    static let baseDelay: TimeInterval = 0.5
    /// The largest bound, in seconds.
    static let maximumDelay: TimeInterval = 20

    /// A random value in `0 ..< 1`, for the jitter.
    let random: @Sendable () -> Double

    /// What to do after an attempt failed with `error`, counting it in `budget`. `attemptOutlivedItsURL` is whether the
    /// attempt's task ended after the URL presigned for it had expired.
    func decision(after error: Error, budget: inout RetryBudget, attemptOutlivedItsURL: Bool) -> RetryDecision {
        let classification = Self.classify(error)
        if classification == .expiredURL, attemptOutlivedItsURL {
            return .represign
        }
        if classification == .expiredURL, !budget.hasRepresigned {
            budget.hasRepresigned = true
            return .represign
        }
        return backoff(after: error, as: classification, budget: &budget)
    }

    /// Counts a failure of `classification` in `budget`, a counted expiry as a transient one, and backs off unless the
    /// attempts it may have are spent.
    private func backoff(after error: Error, as classification: Classification, budget: inout RetryBudget) -> RetryDecision {
        switch classification {
        case .permanent:
            return .fail(error)
        case .throttled:
            budget.throttles += 1
            guard budget.throttles < Self.maximumThrottledAttempts else {
                return .fail(error)
            }
            return .retry(after: random() * Self.backoffBound(afterFailures: budget.throttles))
        case .connectivity:
            budget.connectivityFailures += 1
            guard budget.connectivityFailures < Self.maximumConnectivityAttempts else {
                return .fail(error)
            }
            let bound = Self.backoffBound(afterFailures: budget.connectivityFailures)
            return .retry(after: bound / 2 + random() * bound / 2)
        case .transient, .expiredURL:
            budget.failures += 1
            guard budget.failures < Self.maximumAttempts else {
                return .fail(error)
            }
            return .retry(after: random() * Self.backoffBound(afterFailures: budget.failures))
        }
    }

    /// The bound a backoff is drawn below after `failures` counted failures.
    static func backoffBound(afterFailures failures: Int) -> TimeInterval {
        min(maximumDelay, baseDelay * pow(2, Double(max(failures - 1, 0))))
    }

    static func classify(_ error: Error) -> Classification {
        if case .credentials(_, _, let underlying)? = error as? S3Error {
            return classify(credentialsFailure: underlying)
        }
        if isClosingRefusal(error) {
            return .transient
        }
        if let failure = error as? TransferResponseFailure {
            return classify(failure)
        }
        let nsError = error as NSError
        switch nsError.domain {
        case NSURLErrorDomain where connectivityURLErrorCodes.contains(nsError.code),
             "kCFErrorDomainCFNetwork" where connectivityURLErrorCodes.contains(nsError.code):
            return .connectivity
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

    /// The statuses S3, or a proxy before it, answers with when it may take the request later, as the SDK's retry
    /// strategy and the error mapper have them; a 429 is throttling.
    static let transientStatuses: Set<Int> = [408, 500, 502, 503, 504]

    /// The codes S3 throttles with. A 503 with another code or none is transient, as the SDK's retry strategy has it.
    static let throttlingCodes: Set<String> = ["SlowDown", "Throttling"]

    /// The URL loading failures that mean the device had no network connection, or lost the request's.
    static let connectivityURLErrorCodes: Set<Int> = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost]

    /// URL loading failures a later attempt may not hit: network and host lookup failures, unreadable responses, a
    /// background session that disconnected, and a task the system cancelled. Connectivity failures are checked first.
    static let transientURLErrorCodes: Set<Int> = S3ErrorMapper.networkURLErrorCodes
        .union(S3ErrorMapper.hostLookupURLErrorCodes)
        .union([
            NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse, NSURLErrorCannotDecodeRawData,
            NSURLErrorCannotDecodeContentData, NSURLErrorBackgroundSessionWasDisconnected, NSURLErrorCancelled
        ])

    /// Whether S3 refused a presigned request because its URL expired, or the session token signed into it expired or
    /// must be refreshed, which a presign with the provider's next credentials may cure.
    static func isExpiredURL(_ failure: TransferResponseFailure) -> Bool {
        switch (failure.statusCode, failure.s3ErrorCode) {
        case (403, "AccessDenied"?):
            failure.message?.hasPrefix("Request has expired") == true
        case (400, "ExpiredToken"?), (400, "TokenRefreshRequired"?):
            true
        default:
            false
        }
    }

    /// Whether `error` is the session's refusal of a task as it closed, `LiveSession.closing`.
    static func isClosingRefusal(_ error: Error) -> Bool {
        guard let error = error as? S3Error, case .unknown = error else {
            return false
        }
        return error.errorDescription == LiveSession.closing.errorDescription
    }

    /// A credentials provider's failure, `underlying` the error it threw: its disposition decides for a
    /// `CredentialsError`; another keeps its class when a retry may help.
    private static func classify(credentialsFailure underlying: Error?) -> Classification {
        if let credentials = underlying as? CredentialsError {
            return credentials.disposition == .retryWithBackoff ? .transient : .permanent
        }
        guard let underlying else {
            return .permanent
        }
        let classification = classify(underlying)
        return [.transient, .throttled, .connectivity].contains(classification) ? classification : .permanent
    }

    private static func classify(_ failure: TransferResponseFailure) -> Classification {
        if isExpiredURL(failure) {
            return .expiredURL
        }
        if failure.statusCode == 429 || failure.s3ErrorCode.map(throttlingCodes.contains) == true {
            return .throttled
        }
        if let code = failure.s3ErrorCode, S3ErrorMapper.transientCodes.contains(code) {
            return .transient
        }
        return transientStatuses.contains(failure.statusCode) ? .transient : .permanent
    }
}

/// One request's attempts so far, each kind against its own maximum.
struct RetryBudget: Sendable, Equatable {
    /// The failed attempts that count against `RetryPolicy.maximumAttempts`.
    fileprivate(set) var failures = 0
    /// The throttled attempts, against `RetryPolicy.maximumThrottledAttempts`.
    fileprivate(set) var throttles = 0
    /// The attempts that found no network connection, against `RetryPolicy.maximumConnectivityAttempts`.
    fileprivate(set) var connectivityFailures = 0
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

// MARK: - SDK calls

extension RetryPolicy {
    /// Attempts of a multipart upload's CompleteMultipartUpload, the first included: 1 + 9, whose backoffs wait 45.75
    /// to 91.5 s in all.
    static let maximumCompleteAttempts = 10

    /// What to do after a multipart upload's CompleteMultipartUpload failed with `error`, as `ClientCore.perform` maps
    /// it, counting it in `budget`. A failure that may pass, as `classify(sdkCallError:)` has it, throttling and a
    /// lost connection included, counts toward the one maximum and is sent again after an equal-jitter backoff, half
    /// to all of each bound, so a short loss of the network doesn't spend every attempt; the tenth fails, and so does
    /// any other failure, at once. It never presigns.
    func completeDecision(after error: Error, budget: inout RetryBudget) -> RetryDecision {
        switch Self.classify(sdkCallError: error) {
        case .transient, .throttled, .connectivity:
            budget.failures += 1
            guard budget.failures < Self.maximumCompleteAttempts else {
                return .fail(error)
            }
            let bound = Self.backoffBound(afterFailures: budget.failures)
            return .retry(after: bound / 2 + random() * bound / 2)
        case .expiredURL, .permanent:
            return .fail(error)
        }
    }

    /// What to do after an SDK call that a request's attempt needs, such as its presign, failed with `error`, as
    /// `ClientCore.perform` maps it, counting it in `budget` as `classify(sdkCallError:)` classes it; never
    /// `.represign`.
    func decision(afterSDKCallError error: Error, budget: inout RetryBudget) -> RetryDecision {
        backoff(after: error, as: Self.classify(sdkCallError: error), budget: &budget)
    }

    /// What to do after the ListParts that checks a multipart upload found in the store failed with `error`, as
    /// `decision(afterSDKCallError:budget:)` says, but for a failure that may pass once `budget` is spent: it is sent
    /// again after half to all of `maximumDelay`, 10 to 20 s, for as long as it lasts, so the check ends only with S3's
    /// answer or a refusal; never `.represign`.
    func checkDecision(afterSDKCallError error: Error, budget: inout RetryBudget) -> RetryDecision {
        let decision = decision(afterSDKCallError: error, budget: &budget)
        guard case .fail = decision, Self.classify(sdkCallError: error) != .permanent else {
            return decision
        }
        return .retry(after: Self.maximumDelay / 2 + random() * Self.maximumDelay / 2)
    }

    /// What to do after the session refused to make a request's task with `error`, counting the refusal in `budget` as
    /// a transient failure: the request's next attempt starts over, with a new task.
    func decision(afterRefusal error: Error, budget: inout RetryBudget) -> RetryDecision {
        backoff(after: error, as: .transient, budget: &budget)
    }

    /// How an SDK call's failure, as `ClientCore.perform` maps it, bears on calling again; never `.expiredURL`.
    ///
    /// - With S3's answer, as a transfer's attempt with that answer is classified, but an expired token is transient,
    ///   since the next call signs again.
    /// - A credentials failure as `classify(_:)` has it, by the error its provider threw, as for a transfer's presign.
    /// - Otherwise by the error and those under it, through `underlyingError` and `NSUnderlyingErrorKey`, at most four
    ///   deep. A `CredentialsError` ends the walk, and its disposition decides; a response that couldn't be read is
    ///   transient, and an error a transfer's attempt would retry keeps its class, such as a lost connection's. Nothing
    ///   else is retried, so a cancellation, a refusal of the client's own and any other S3 answer are permanent.
    static func classify(sdkCallError error: Error) -> Classification {
        if let details = (error as? S3Error)?.responseDetails {
            let answer = TransferResponseFailure(statusCode: details.statusCode, s3ErrorCode: details.errorCode, message: details.message)
            let classification = classify(answer)
            return classification == .expiredURL ? .transient : classification
        }
        if case .credentials? = error as? S3Error {
            return classify(error)
        }
        var next: Error? = error
        for _ in 0 ... maximumUnderlyingDepth {
            guard let current = next else {
                break
            }
            if let credentialsError = current as? CredentialsError {
                return credentialsError.disposition == .retryWithBackoff ? .transient : .permanent
            }
            if current is ResponseDecodingError {
                return .transient
            }
            switch classify(current) {
            case .permanent:
                next = (current as? AmplifyError)?.underlyingError
                    ?? (current as NSError).userInfo[NSUnderlyingErrorKey] as? Error
            case .expiredURL:
                return .transient
            case let classification:
                return classification
            }
        }
        return .permanent
    }

    /// How many errors under an SDK call's failure `classify(sdkCallError:)` reads.
    private static let maximumUnderlyingDepth = 4
}
