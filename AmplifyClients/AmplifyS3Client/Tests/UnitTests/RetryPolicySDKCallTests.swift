//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import SmithySerialization
import XCTest

/// `RetryPolicy` for an SDK call's failure, as `ClientCore.perform` maps it: how it is classified, and the budget a
/// multipart upload's CompleteMultipartUpload has.
final class RetryPolicySDKCallTests: XCTestCase {
    private let action = "complete the multipart upload"

    /// An SDK call's error is classified by S3's answer if it has one, by the provider's error for a credentials
    /// failure, and otherwise by the errors under it.
    ///
    /// - Given: SDK call errors as the mapper gives them, credentials failures, and errors with others under them
    /// - When:
    ///    - each is classified as an SDK call's failure
    /// - Then:
    ///    - S3's 429 and `SlowDown` are throttled; its 5xx and other transient codes are transient, and so is an
    ///      expired token, since the next call signs again; 400 `InvalidPart`, 403 `AccessDenied` and 404
    ///      `NoSuchUpload` are permanent
    ///    - a missing or lost connection is a connectivity failure; a timeout, a failed host lookup, an unreadable
    ///      response and a reset connection are transient
    ///    - a credentials failure is transient for a `CredentialsError` whose disposition is `.retryWithBackoff`, and
    ///      keeps the class of a network failure the provider threw; one whose `CredentialsError` says otherwise is
    ///      permanent, whatever is under it, and so is one with another error, even with a timeout under that, or none
    ///    - a cancellation, the coordinator's refusal, a validation, a configuration and any other error are permanent
    ///    - an error under others is read four deep, but not five, and a `CredentialsError` under another error decides
    ///
    func testAnSDKCallsErrorIsClassifiedByS3sAnswerOrTheErrorUnderIt() {
        let transient = RetryPolicy.Classification.transient
        let throttled = RetryPolicy.Classification.throttled
        let connectivity = RetryPolicy.Classification.connectivity
        let permanent = RetryPolicy.Classification.permanent
        let rows: [(String, Error, RetryPolicy.Classification)] = [
            ("503 SlowDown", mapped(failure(503, "SlowDown")), throttled),
            ("429", mapped(failure(429)), throttled),
            ("500 InternalError", mapped(failure(500, "InternalError")), transient),
            ("503", mapped(failure(503)), transient),
            ("400 RequestTimeout", mapped(failure(400, "RequestTimeout")), transient),
            ("400 ExpiredToken", mapped(failure(400, "ExpiredToken", "The provided token has expired.")), transient),
            ("403 expired", mapped(failure(403, "AccessDenied", "Request has expired")), transient),
            ("400 InvalidPart", mapped(failure(400, "InvalidPart")), permanent),
            ("400 EntityTooSmall", mapped(failure(400, "EntityTooSmall")), permanent),
            ("403 AccessDenied", mapped(failure(403, "AccessDenied", "Access Denied")), permanent),
            ("404 NoSuchUpload", mapped(failure(404, "NoSuchUpload")), permanent),
            ("not connected", mapped(URLError(.notConnectedToInternet)), connectivity),
            ("connection lost", mapped(URLError(.networkConnectionLost)), connectivity),
            ("timed out", mapped(URLError(.timedOut)), transient),
            ("cannot find host", mapped(URLError(.cannotFindHost)), transient),
            ("bad server response", mapped(URLError(.badServerResponse)), transient),
            ("POSIX connection reset", mapped(POSIXError(.ECONNRESET)), transient),
            ("CFNetwork host lookup", mapped(NSError(domain: "kCFErrorDomainCFNetwork", code: 2)), transient),
            ("unreadable response", mapped(ResponseDecodingError(wrapped: FixtureError())), transient),
            ("credentials unknown", credentials(CredentialsError.unknown("The refresh failed.", "Retry.")), transient),
            ("credentials locked", credentials(CredentialsError.storageUnavailable(.locked, "Locked.", "Unlock.")), transient),
            ("credentials interrupted", credentials(CredentialsError.storageUnavailable(.interrupted, "Interrupted.", "Retry.")), transient),
            ("credentials denied", credentials(CredentialsError.storageUnavailable(.denied, "Denied.", "Check it.")), permanent),
            ("credentials not signed in", credentials(CredentialsError.notSignedIn("Not signed in.", "Sign in.")), permanent),
            ("credentials expired", credentials(CredentialsError.sessionExpired("Expired.", "Sign in again.")), permanent),
            ("credentials not configured over a network failure", credentials(CredentialsError.notConfigured(
                "No identity pool.",
                "Configure one.",
                URLError(.notConnectedToInternet)
            )), permanent),
            ("credentials over a provider's network failure", credentials(URLError(.notConnectedToInternet)), connectivity),
            ("credentials over a provider's timeout", credentials(URLError(.timedOut)), transient),
            ("credentials over another error", credentials(FixtureError()), permanent),
            ("credentials over an error with a timeout under it", credentials(NSError(
                domain: "Provider",
                code: 1,
                userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)]
            )), permanent),
            ("credentials over nothing", S3Error.credentials("No credentials.", "Sign in."), permanent),
            ("a CancellationError", CancellationError(), permanent),
            ("the coordinator's refusal", TransferCoordinator.stoppedTransfers, permanent),
            ("a validation", S3Error.validation("The path is empty.", "Pass the object's key."), permanent),
            ("a configuration", mapped(URLError(.backgroundSessionInUseByAnotherProcess)), permanent),
            ("another error", mapped(FixtureError()), permanent),
            ("four deep", unknown(over: nested(URLError(.timedOut), depth: 3)), transient),
            ("five deep", unknown(over: nested(URLError(.timedOut), depth: 4)), permanent),
            ("a CredentialsError under another error", unknown(over: CredentialsError.unknown("Failed.", "Retry.")), transient),
            ("a CredentialsError under another error says otherwise", unknown(over: CredentialsError.notConfigured(
                "No identity pool.",
                "Configure one.",
                URLError(.timedOut)
            )), permanent)
        ]
        for (name, error, expected) in rows {
            XCTAssertEqual(RetryPolicy.classify(sdkCallError: error), expected, name)
        }
    }

    /// A Complete has 1 + 9 attempts: each failure that may pass waits half to all of its bound, which doubles from
    /// 0.5 s up to 20 s, and the tenth fails with that attempt's error; it never presigns.
    ///
    /// - Given: RNGs that return 0, one half and nearly 1
    /// - When:
    ///    - ten Completes fail in turn, with 503 `SlowDown`, an expired token, a network failure and 500s
    /// - Then:
    ///    - with 0, the nine retries wait 0.25, 0.5, 1, 2, 4, 8, 10, 10 and 10 s, 45.75 s in all; with one half, 0.375,
    ///      0.75, 1.5, 3, 6, 12, 15, 15 and 15 s; with nearly 1, just under each bound, under 91.5 s in all; the tenth
    ///      fails with its own error, and the budget counts ten failures and no presign
    ///
    func testACompleteHasTenAttemptsThatWaitHalfToAllOfEachBound() throws {
        let bounds: [TimeInterval] = [0.5, 1, 2, 4, 8, 16, 20, 20, 20]
        let errors: [Error] = [
            mapped(failure(503, "SlowDown")),
            mapped(failure(400, "ExpiredToken")),
            mapped(URLError(.notConnectedToInternet))
        ] + (0 ..< 7).map { _ in mapped(failure(500, "InternalError")) }
        let nearlyOne = 1 - Double.ulpOfOne
        for random in [0, 0.5, nearlyOne] {
            let policy = RetryPolicy(random: { random })
            var budget = RetryBudget()
            let decisions = errors.map { policy.completeDecision(after: $0, budget: &budget) }

            let delays = try decisions.prefix(9).map { try XCTUnwrap($0.delay, "\(random): \($0)") }
            for (delay, bound) in zip(delays, bounds) {
                XCTAssertEqual(delay, bound / 2 + random * bound / 2, accuracy: 1e-9, "\(random)")
            }
            guard case .fail(let last) = decisions[9] else {
                return XCTFail("Expected the tenth failure to fail the Complete: \(decisions[9])")
            }
            XCTAssertEqual((last as? S3Error)?.s3ErrorCode, "InternalError", "\(random)")
            XCTAssertEqual(budget.failures, 10, "\(random)")
            XCTAssertFalse(budget.hasRepresigned, "\(random)")
        }
        XCTAssertEqual(bounds.map { $0 / 2 }.reduce(0, +), 45.75)
        XCTAssertEqual(bounds.reduce(0, +), 91.5)
    }

    /// A Complete that fails for good fails at once with its error, whatever is left of its budget, and counts nothing.
    ///
    /// - Given: a fresh budget
    /// - When:
    ///    - a Complete fails with 400 `InvalidPart`, 403 `AccessDenied`, a cancellation or a signed-out user
    /// - Then:
    ///    - each fails with its own error, and the budget is unchanged
    ///
    func testACompleteThatFailsForGoodFailsAtOnce() {
        let policy = RetryPolicy(random: { 0.5 })
        let errors: [Error] = [
            mapped(failure(400, "InvalidPart")),
            mapped(failure(403, "AccessDenied", "Access Denied")),
            CancellationError(),
            credentials(CredentialsError.notSignedIn("Not signed in.", "Sign in."))
        ]
        for error in errors {
            var budget = RetryBudget()
            guard case .fail(let failed) = policy.completeDecision(after: error, budget: &budget) else {
                return XCTFail("Expected \(error) to fail the Complete")
            }
            XCTAssertEqual(String(describing: failed), String(describing: error))
            XCTAssertEqual(budget, RetryBudget())
        }
    }

    /// A presign's failure counts in the request's budget as its class says, and a refused task as a transient failure:
    /// each failure that may pass is retried after the request's backoff, the fourth fails it, and neither presigns.
    ///
    /// - Given: a jitter of one half and fresh budgets
    /// - When:
    ///    - a presign fails with each kind of credentials failure, a network failure under `.credentials` and under
    ///      `.unknown`, S3's 503 `SlowDown`, an expired token and the coordinator's refusal; four presigns fail with a
    ///      refresh that failed, and four tasks are refused
    /// - Then:
    ///    - the refresh that failed, a locked or interrupted store and the expired token count as transient failures,
    ///      the network failures as connectivity ones and the 503 as throttling, and each is retried; a signed-out
    ///      user, an expired session, a denied store, a misconfigured provider and the coordinator's refusal fail at
    ///      once, counting nothing; the four presigns and the four refusals each wait 0.25, 0.5 and 1 s, then fail
    ///      with the last error; nothing asks to presign
    ///
    func testAPresignsFailureAndARefusedTaskCountInTheRequestsBudget() throws {
        let policy = RetryPolicy(random: { 0.5 })
        let counts: [KeyPath<RetryBudget, Int>] = [\.failures, \.throttles, \.connectivityFailures]
        let rows: [(String, Error, KeyPath<RetryBudget, Int>?)] = [
            ("refresh failed", credentials(CredentialsError.unknown("The refresh failed.", "Retry.")), \.failures),
            ("store locked", credentials(CredentialsError.storageUnavailable(.locked, "Locked.", "Unlock.")), \.failures),
            ("store interrupted", credentials(CredentialsError.storageUnavailable(.interrupted, "Interrupted.", "Retry.")), \.failures),
            ("store denied", credentials(CredentialsError.storageUnavailable(.denied, "Denied.", "Check it.")), nil),
            ("not signed in", credentials(CredentialsError.notSignedIn("Not signed in.", "Sign in.")), nil),
            ("session expired", credentials(CredentialsError.sessionExpired("Expired.", "Sign in again.")), nil),
            ("not configured", credentials(CredentialsError.notConfigured("No identity pool.", "Configure one.")), nil),
            ("a provider's network failure", credentials(URLError(.notConnectedToInternet)), \.connectivityFailures),
            ("a network failure", mapped(URLError(.notConnectedToInternet)), \.connectivityFailures),
            ("503 SlowDown", mapped(failure(503, "SlowDown")), \.throttles),
            ("an expired token", mapped(failure(400, "ExpiredToken")), \.failures),
            ("the coordinator's refusal", TransferCoordinator.stoppedTransfers, nil)
        ]
        for (name, error, counted) in rows {
            var budget = RetryBudget()
            let decision = policy.decision(afterSDKCallError: error, budget: &budget)
            XCTAssertEqual(decision.delay != nil, counted != nil, "\(name): \(decision)")
            XCTAssertEqual(counts.map { budget[keyPath: $0] }, counts.map { $0 == counted ? 1 : 0 }, name)
            XCTAssertFalse(budget.hasRepresigned, name)
        }

        let refresh = credentials(CredentialsError.unknown("The refresh failed.", "Retry."))
        for (name, decide) in [
            ("presign", { (budget: inout RetryBudget) in policy.decision(afterSDKCallError: refresh, budget: &budget) }),
            ("refusal", { (budget: inout RetryBudget) in policy.decision(afterRefusal: LiveSession.closing, budget: &budget) })
        ] {
            var budget = RetryBudget()
            let decisions = (1 ... 4).map { _ in decide(&budget) }
            XCTAssertEqual(decisions.prefix(3).map(\.delay), [0.25, 0.5, 1], name)
            guard case .fail = decisions[3] else {
                return XCTFail("Expected the fourth \(name) to fail: \(decisions[3])")
            }
            XCTAssertEqual(budget.failures, 4, name)
            XCTAssertFalse(budget.hasRepresigned, name)
        }
    }

    /// The ListParts that checks a multipart upload found in the store counts its failures as a presign's: a timeout
    /// against the transient budget, a 503 `SlowDown` against the throttling one and a missing connection against the
    /// connectivity one. Once a budget is spent, a failure that may pass is sent again after 10 to 20 s, as often as
    /// it comes; a refusal fails at once.
    ///
    /// - Given: policies whose jitter is 0, and 0.999
    /// - When:
    ///    - ListParts times out 10 times, gets a 503 `SlowDown` 8 times, finds no network connection 11 times, and gets
    ///      a 403 `AccessDenied`, a 404 `NoSuchUpload` or a credentials failure of an expired session
    /// - Then:
    ///    - the 4th and 10th timeout, the 8th `SlowDown` and the 10th and 11th missing connections are sent again after
    ///      10 to 20 s, the earlier ones after their own backoffs; each counts in its own budget; the refusals fail at
    ///      once, counting nothing; nothing asks to presign
    ///
    func testAListPartsThatMayPassIsSentAgainEveryTenToTwentySecondsOnceItsBudgetIsSpent() {
        let timeout = mapped(URLError(.timedOut))
        let slowDown = mapped(failure(503, "SlowDown"))
        let offline = mapped(URLError(.notConnectedToInternet))
        for random in [0, 0.999] {
            let policy = RetryPolicy(random: { random })
            for (name, error, count, last, counted) in [
                ("timeout", timeout, 10, RetryPolicy.maximumAttempts, \RetryBudget.failures),
                ("SlowDown", slowDown, 8, RetryPolicy.maximumThrottledAttempts, \RetryBudget.throttles),
                ("offline", offline, 11, RetryPolicy.maximumConnectivityAttempts, \RetryBudget.connectivityFailures)
            ] {
                var budget = RetryBudget()
                var presignBudget = RetryBudget()
                for attempt in 1 ... count {
                    let checked = policy.checkDecision(afterSDKCallError: error, budget: &budget)
                    let presigned = policy.decision(afterSDKCallError: error, budget: &presignBudget)
                    guard let delay = checked.delay else {
                        return XCTFail("\(name) \(attempt) at \(random): \(checked)")
                    }
                    if attempt < last {
                        XCTAssertEqual(delay, presigned.delay, "\(name) \(attempt) at \(random)")
                    } else {
                        XCTAssertNil(presigned.delay, "\(name) \(attempt) at \(random)")
                        XCTAssertTrue((10 ... 20).contains(delay), "\(name) \(attempt) at \(random): \(delay)")
                    }
                }
                XCTAssertEqual(budget[keyPath: counted], count, name)
                XCTAssertFalse(budget.hasRepresigned, name)
            }
            let refusals: [(String, Error)] = [
                ("403", mapped(failure(403, "AccessDenied"))),
                ("NoSuchUpload", mapped(failure(404, "NoSuchUpload"))),
                ("session expired", credentials(CredentialsError.sessionExpired("Expired.", "Sign in again.")))
            ]
            for (name, error) in refusals {
                var budget = RetryBudget()
                guard case .fail = policy.checkDecision(afterSDKCallError: error, budget: &budget) else {
                    return XCTFail("Expected \(name) to fail at once")
                }
                XCTAssertEqual(budget, RetryBudget(), name)
            }
        }
    }

    // MARK: - Helpers

    private func failure(_ status: Int, _ code: String? = nil, _ message: String? = nil) -> TransferResponseFailure {
        TransferResponseFailure(statusCode: status, s3ErrorCode: code, message: message)
    }

    /// `error` as `ClientCore.perform` maps an SDK call's failure.
    private func mapped(_ error: Error) -> Error {
        S3ErrorMapper.map(error, action: action)
    }

    /// The credentials provider's failure `error`, as `ClientCore.perform` maps it.
    private func credentials(_ error: Error) -> Error {
        S3ErrorMapper.credentials(error)
    }

    /// An `.unknown` failure with `error` under it.
    private func unknown(over error: Error) -> Error {
        S3Error.unknown("The client could not complete the multipart upload.", "Retry the operation.", error)
    }

    /// `error` under `depth` errors of another domain, each the one under the next.
    private func nested(_ error: Error, depth: Int) -> Error {
        (0 ..< depth).reduce(error) { under, level in
            NSError(domain: "Wrapper", code: level, userInfo: [NSUnderlyingErrorKey: under])
        }
    }
}

private extension RetryDecision {
    /// The delay of a retry; `nil` for any other decision.
    var delay: TimeInterval? {
        guard case .retry(let delay) = self else {
            return nil
        }
        return delay
    }
}
