//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class RetryPolicyTests: XCTestCase {

    private let policy = RetryPolicy(random: { 0.5 })

    /// Every row of the classification table.
    ///
    /// - Given: S3 responses to a presigned request, URL loading, POSIX and CFNetwork failures, and other errors
    /// - When:
    ///    - each is classified
    /// - Then:
    ///    - S3's 403 `AccessDenied` "Request has expired…" and its 400 `ExpiredToken` and `TokenRefreshRequired` are an
    ///      expired URL, and nothing else is: not another 403 message, code or status, nor a message that has the
    ///      phrase later on
    ///    - a 429, and the codes `SlowDown` and `Throttling`, are throttling
    ///    - a missing or lost network connection, in the URL or CFNetwork domain, is a connectivity failure
    ///    - 408, 500, 502, 503, 504, the other transient codes, the other network failures and host lookup failures in
    ///      any domain, unreadable responses, a disconnected background session, a task the system cancelled and a
    ///      task the closing session refused are transient
    ///    - everything else is permanent: other statuses and codes, -995, -996, file and URL errors, a client error and
    ///      a cancelled caller
    ///
    func testTheClassificationTable() {
        let expired = RetryPolicy.Classification.expiredURL
        let throttled = RetryPolicy.Classification.throttled
        let connectivity = RetryPolicy.Classification.connectivity
        let transient = RetryPolicy.Classification.transient
        let permanent = RetryPolicy.Classification.permanent
        let rows: [(String, Error, RetryPolicy.Classification)] = [
            ("403 expired", failure(403, "AccessDenied", "Request has expired"), expired),
            ("403 expired, with more text", failure(403, "AccessDenied", "Request has expired since 12:00"), expired),
            ("400 ExpiredToken", failure(400, "ExpiredToken", "The provided token has expired."), expired),
            ("400 ExpiredToken, no message", failure(400, "ExpiredToken"), expired),
            ("400 TokenRefreshRequired", failure(400, "TokenRefreshRequired", "The provided token must be refreshed."), expired),
            ("403 TokenRefreshRequired", failure(403, "TokenRefreshRequired"), permanent),
            ("403 AccessDenied", failure(403, "AccessDenied", "Access Denied"), permanent),
            ("403 AccessDenied, no message", failure(403, "AccessDenied"), permanent),
            ("403 with no body", failure(403), permanent),
            ("403 ExpiredToken", failure(403, "ExpiredToken", "The provided token has expired."), permanent),
            ("400 AccessDenied expired", failure(400, "AccessDenied", "Request has expired"), permanent),
            ("403 SignatureDoesNotMatch expired", failure(403, "SignatureDoesNotMatch", "Request has expired"), permanent),
            ("403 expired, lowercase", failure(403, "AccessDenied", "request has expired"), permanent),
            ("403 expiry mid-message", failure(403, "AccessDenied", "Presigned Request has expired"), permanent),
            ("429", failure(429), throttled),
            ("408", failure(408), transient),
            ("500", failure(500), transient),
            ("502", failure(502), transient),
            ("503", failure(503), transient),
            ("504", failure(504), transient),
            ("503 SlowDown", failure(503, "SlowDown"), throttled),
            ("400 RequestTimeout", failure(400, "RequestTimeout"), transient),
            ("500 InternalError", failure(500, "InternalError"), transient),
            ("503 ServiceUnavailable", failure(503, "ServiceUnavailable"), transient),
            ("400 Throttling", failure(400, "Throttling"), throttled),
            ("409 OperationAborted", failure(409, "OperationAborted"), transient),
            ("301 PermanentRedirect", failure(301, "PermanentRedirect"), permanent),
            ("400 InvalidArgument", failure(400, "InvalidArgument"), permanent),
            ("400 with no body", failure(400), permanent),
            ("401", failure(401), permanent),
            ("404 NoSuchKey", failure(404, "NoSuchKey"), permanent),
            ("412 PreconditionFailed", failure(412, "PreconditionFailed"), permanent),
            ("501 NotImplemented", failure(501, "NotImplemented"), permanent),
            ("timed out", URLError(.timedOut), transient),
            ("cannot connect", URLError(.cannotConnectToHost), transient),
            ("connection lost", URLError(.networkConnectionLost), connectivity),
            ("not connected", URLError(.notConnectedToInternet), connectivity),
            ("roaming off", URLError(.internationalRoamingOff), transient),
            ("call active", URLError(.callIsActive), transient),
            ("data not allowed", URLError(.dataNotAllowed), transient),
            ("secure connection failed", URLError(.secureConnectionFailed), transient),
            ("cannot find host", URLError(.cannotFindHost), transient),
            ("DNS lookup failed", URLError(.dnsLookupFailed), transient),
            ("bad server response", URLError(.badServerResponse), transient),
            ("cannot parse response", URLError(.cannotParseResponse), transient),
            ("cannot decode raw data", URLError(.cannotDecodeRawData), transient),
            ("cannot decode content", URLError(.cannotDecodeContentData), transient),
            ("background session disconnected", URLError(.backgroundSessionWasDisconnected), transient),
            ("cancelled by the system", URLError(.cancelled), transient),
            ("needs a shared container", URLError(.backgroundSessionRequiresSharedContainer), permanent),
            ("session in another process", URLError(.backgroundSessionInUseByAnotherProcess), permanent),
            ("file does not exist", URLError(.fileDoesNotExist), permanent),
            ("file is a directory", URLError(.fileIsDirectory), permanent),
            ("no permission to read", URLError(.noPermissionsToReadFile), permanent),
            ("bad URL", URLError(.badURL), permanent),
            ("unsupported URL", URLError(.unsupportedURL), permanent),
            ("authentication required", URLError(.userAuthenticationRequired), permanent),
            ("POSIX connection reset", POSIXError(.ECONNRESET), transient),
            ("POSIX host unreachable", POSIXError(.EHOSTUNREACH), transient),
            ("POSIX broken pipe", POSIXError(.EPIPE), transient),
            ("POSIX protocol error", POSIXError(.EPROTO), transient),
            ("POSIX access", POSIXError(.EACCES), permanent),
            ("CFNetwork host not found", NSError(domain: "kCFErrorDomainCFNetwork", code: 1), transient),
            ("CFNetwork host lookup", NSError(domain: "kCFErrorDomainCFNetwork", code: 2), transient),
            ("CFNetwork timed out", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorTimedOut), transient),
            ("CFNetwork connection lost", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorNetworkConnectionLost), connectivity),
            ("CFNetwork not connected", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorNotConnectedToInternet), connectivity),
            ("CFNetwork cannot find host", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorCannotFindHost), transient),
            ("CFNetwork DNS lookup", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorDNSLookupFailed), transient),
            ("CFNetwork other", NSError(domain: "kCFErrorDomainCFNetwork", code: 310), permanent),
            ("an S3Error", S3Error.credentials("The provider failed.", "Fix it."), permanent),
            ("a task the closing session refused", LiveSession.closing, transient),
            ("a draining coordinator's refusal", TransferCoordinator.stoppedTransfers, permanent),
            ("a CancellationError", CancellationError(), permanent),
            ("another error", FixtureError(), permanent)
        ]
        for (name, error, expected) in rows {
            XCTAssertEqual(RetryPolicy.classify(error), expected, name)
        }
    }

    /// A credentials provider's failure is as its error says: transient for a `CredentialsError` whose disposition is
    /// `.retryWithBackoff`, whatever is under it; another error a custom provider threw keeps its class when a retry
    /// may help; any other, or none, is permanent.
    ///
    /// - Given: `S3Error.credentials` over `CredentialsError`s of each disposition, over network failures a custom
    ///   provider threw, over another error, and over nothing
    /// - When:
    ///    - each is classified
    /// - Then:
    ///    - `.unknown`, `.storageUnavailable(.locked)` and `(.interrupted)` are transient; an offline device is a
    ///      connectivity failure, and a timeout transient; `.sessionExpired`, `.notSignedIn`, `.notConfigured`,
    ///      `.notConfigured` over an offline device, `.storageUnavailable(.denied)`, another error and none are
    ///      permanent
    ///
    func testACredentialsFailureIsTransientOnlyWhenItsProviderSaysSo() {
        let rows: [(String, Error?, RetryPolicy.Classification)] = [
            ("unknown", CredentialsError.unknown("The refresh failed.", "Retry later."), .transient),
            ("locked", CredentialsError.storageUnavailable(.locked, "The keychain is locked.", "Unlock the device."), .transient),
            ("interrupted", CredentialsError.storageUnavailable(.interrupted, "The keychain failed.", "Retry later."), .transient),
            ("custom provider offline", URLError(.notConnectedToInternet), .connectivity),
            ("custom provider timed out", URLError(.timedOut), .transient),
            ("session expired", CredentialsError.sessionExpired("The session expired.", "Sign in again."), .permanent),
            ("not signed in", CredentialsError.notSignedIn("No one is signed in.", "Sign in."), .permanent),
            ("not configured", CredentialsError.notConfigured("No identity pool.", "Configure one."), .permanent),
            (
                "not configured over an offline device",
                CredentialsError.notConfigured("No identity pool.", "Configure one.", URLError(.notConnectedToInternet)),
                .permanent
            ),
            ("denied", CredentialsError.storageUnavailable(.denied, "The keychain is denied.", "Check the entitlement."), .permanent),
            ("another error", FixtureError(), .permanent),
            ("nothing", nil, .permanent)
        ]
        for (name, underlying, expected) in rows {
            let error = S3Error.credentials("The credentials provider failed.", "Check it.", underlying)
            XCTAssertEqual(RetryPolicy.classify(error), expected, name)
        }
    }

    /// A request has 1 + 3 attempts, and the fourth failure fails it with that attempt's error.
    ///
    /// - Given: a jitter of one half
    /// - When:
    ///    - four attempts fail, with a timeout, a 503, a 502 and a 500
    /// - Then:
    ///    - the first three are retried after 0.25 s, 0.5 s and 1 s, and the fourth fails with the 500
    ///
    func testARequestHasFourAttemptsAndFailsWithTheLastError() throws {
        var budget = RetryBudget()
        let errors: [Error] = [URLError(.timedOut), failure(503), failure(502), failure(500)]
        let decisions = errors.map { policy.decide($0, &budget) }

        XCTAssertEqual(decisions.prefix(3).map(\.delay), [0.25, 0.5, 1])
        guard case .fail(let last) = decisions[3] else {
            return XCTFail("Expected the fourth failure to fail the request: \(decisions[3])")
        }
        XCTAssertEqual(last as? TransferResponseFailure, failure(500))
        XCTAssertEqual(budget.failures, 4)
    }

    /// Throttling has 1 + 7 attempts, whose backoff bounds double until they reach the 20 s cap.
    ///
    /// - Given: a jitter of one half and a fresh budget
    /// - When:
    ///    - eight attempts in a row fail with S3's 503 `SlowDown`
    /// - Then:
    ///    - the first seven are retried after 0.25, 0.5, 1, 2, 4, 8 and 10 s, and the eighth fails the request with its
    ///      error; all eight are counted as throttling, none as another failure
    ///
    func testThrottlingHasEightAttemptsAndBacksOffToTheCap() {
        var budget = RetryBudget()
        let decisions = (0 ..< 8).map { _ in policy.decide(failure(503, "SlowDown"), &budget) }

        XCTAssertEqual(decisions.prefix(7).map(\.delay), [0.25, 0.5, 1, 2, 4, 8, 10])
        guard case .fail(let last) = decisions[7] else {
            return XCTFail("Expected the eighth throttle to fail the request: \(decisions[7])")
        }
        XCTAssertEqual(last as? TransferResponseFailure, failure(503, "SlowDown"))
        XCTAssertEqual(budget.throttles, 8)
        XCTAssertEqual(budget.failures, 0)
    }

    /// Throttling and other transient failures each count against their own attempts, and back off on their own count.
    ///
    /// - Given: a jitter of one half and a fresh budget
    /// - When:
    ///    - three timeouts and seven throttles fail attempts, interleaved, and then a fourth timeout does
    /// - Then:
    ///    - the ten are all retried, the timeouts after 0.25, 0.5 and 1 s and the throttles after 0.25 s up to 10 s,
    ///      and the fourth timeout fails the request
    ///
    func testThrottlingAndOtherFailuresCountApart() {
        var budget = RetryBudget()
        let timedOut = URLError(.timedOut)
        let slowDown = failure(503, "SlowDown")
        let errors: [Error] = [
            timedOut, slowDown, failure(429), timedOut, slowDown, failure(400, "Throttling"), timedOut, slowDown,
            failure(429), slowDown
        ]
        let delays = errors.map { policy.decide($0, &budget).delay }

        XCTAssertEqual(delays, [0.25, 0.25, 0.5, 0.5, 1, 2, 1, 4, 8, 10])
        XCTAssertEqual(budget.failures, 3)
        XCTAssertEqual(budget.throttles, 7)
        guard case .fail(let last) = policy.decide(timedOut, &budget) else {
            return XCTFail("Expected the fourth timeout to fail the request")
        }
        XCTAssertEqual((last as? URLError)?.code, .timedOut)
    }

    /// A missing network connection has 1 + 9 attempts, each backoff half to all of its bound, so the retries wait at
    /// least 45 s in all, whatever the draw.
    ///
    /// - Given: fresh budgets, and RNGs that return 0 and 0.999
    /// - When:
    ///    - ten attempts in a row fail with `NSURLErrorNotConnectedToInternet`, against each budget
    /// - Then:
    ///    - with 0 the first nine wait 0.25, 0.5, 1, 2, 4, 8, 10, 10 and 10 s, 45.75 s in all; with 0.999 each waits
    ///      just under 0.5, 1, 2, 4, 8, 16, 20, 20 and 20 s
    ///    - the tenth fails the request with its error, and all ten count as connectivity failures, none as another
    ///
    func testAConnectivityFailureHasTenAttemptsThatWaitHalfToAllOfEachBound() {
        let offline = URLError(.notConnectedToInternet)
        var budget = RetryBudget()
        let least = (0 ..< 10).map { _ in RetryPolicy(random: { 0 }).decide(offline, &budget) }
        XCTAssertEqual(least.prefix(9).map(\.delay), [0.25, 0.5, 1, 2, 4, 8, 10, 10, 10])
        XCTAssertEqual(least.prefix(9).compactMap(\.delay).reduce(0, +), 45.75)
        guard case .fail(let last) = least[9] else {
            return XCTFail("Expected the tenth failure to fail the request: \(least[9])")
        }
        XCTAssertEqual((last as? URLError)?.code, .notConnectedToInternet)
        XCTAssertEqual(budget.connectivityFailures, 10)
        XCTAssertEqual(budget.failures, 0)

        budget = RetryBudget()
        let most = (0 ..< 9).compactMap { _ in RetryPolicy(random: { 0.999 }).decide(offline, &budget).delay }
        XCTAssertEqual(most.count, 9)
        for (delay, bound) in zip(most, [0.5, 1, 2, 4, 8, 16, 20, 20, 20]) {
            XCTAssertEqual(delay, bound * 0.9995, accuracy: 1e-9)
            XCTAssertLessThan(delay, bound)
        }
    }

    /// Connectivity failures and other transient failures each count against their own attempts.
    ///
    /// - Given: a jitter of one half and a fresh budget
    /// - When:
    ///    - three 500s and nine lost or missing connections fail attempts, interleaved, and then a fourth 500 does
    /// - Then:
    ///    - the twelve are all retried, and the fourth 500 fails the request
    ///
    func testConnectivityAndOtherFailuresCountApart() {
        var budget = RetryBudget()
        let dropped: [Error] = [URLError(.networkConnectionLost), URLError(.notConnectedToInternet), URLError(.notConnectedToInternet)]
        let errors: [Error] = (0 ..< 3).flatMap { _ in [failure(500)] + dropped }
        let decisions = errors.map { policy.decide($0, &budget) }

        XCTAssertTrue(decisions.allSatisfy { $0.delay != nil }, "\(decisions)")
        XCTAssertEqual(budget.failures, 3)
        XCTAssertEqual(budget.connectivityFailures, 9)
        guard case .fail(let last) = policy.decide(failure(500), &budget) else {
            return XCTFail("Expected the fourth 500 to fail the request")
        }
        XCTAssertEqual(last as? TransferResponseFailure, failure(500))
    }

    /// An expired URL is presigned again once without counting; a later expiry counts like a transient failure. Every
    /// attempt here ended within its URL's lifetime.
    ///
    /// - Given: a fresh budget
    /// - When:
    ///    - an attempt fails with S3's 403 "Request has expired", then three with 503, then one with the 400
    ///      `ExpiredToken`
    /// - Then:
    ///    - the first is presigned again at once and not counted, the 503s are retried, and the expiry after them is
    ///      the fourth counted failure, which fails the request with it
    ///
    func testAnExpiredURLIsPresignedAgainOnceWithoutCounting() {
        var budget = RetryBudget()
        let first = policy.decide(failure(403, "AccessDenied", "Request has expired"), &budget)
        guard case .represign = first else {
            return XCTFail("Expected a presign: \(first)")
        }
        XCTAssertEqual(budget.failures, 0)
        XCTAssertTrue(budget.hasRepresigned)

        let retries = (0 ..< 3).map { _ in policy.decide(failure(503), &budget) }
        XCTAssertEqual(retries.map(\.delay), [0.25, 0.5, 1])
        let expiredAgain = failure(400, "ExpiredToken", "The provided token has expired.")
        guard case .fail(let last) = policy.decide(expiredAgain, &budget) else {
            return XCTFail("Expected the request to fail")
        }
        XCTAssertEqual(last as? TransferResponseFailure, expiredAgain)
    }

    /// A second expiry before the budget runs out is retried after a backoff, like a transient failure.
    ///
    /// - Given: a budget whose free presign is spent
    /// - When:
    ///    - another attempt fails with S3's 400 `ExpiredToken`
    /// - Then:
    ///    - it is retried after the first backoff and counted
    ///
    func testALaterExpiryCountsAsATransientFailure() {
        var budget = RetryBudget()
        _ = policy.decide(failure(400, "ExpiredToken"), &budget)
        let decision = policy.decide(failure(400, "ExpiredToken"), &budget)
        XCTAssertEqual(decision.delay, 0.25)
        XCTAssertEqual(budget.failures, 1)
    }

    /// An expiry whose attempt ended after its URL's lifetime is presigned again at once and never counts, however
    /// often it comes; one within the lifetime still counts.
    ///
    /// - Given: a budget whose free presign is spent and which has three counted failures
    /// - When:
    ///    - ten attempts in a row outlive their URLs and fail with S3's 403 "Request has expired" or its 400
    ///      `ExpiredToken`
    ///    - then an attempt within its URL's lifetime fails with the 400 `ExpiredToken`
    /// - Then:
    ///    - each of the ten is presigned again at once, and the budget doesn't change
    ///    - the last is the fourth counted failure, and fails the request with its error
    ///
    func testAnExpiryAfterItsURLsLifetimeNeverCounts() {
        var budget = RetryBudget()
        _ = policy.decide(failure(400, "ExpiredToken"), &budget)
        for _ in 0 ..< 3 {
            _ = policy.decide(failure(503), &budget)
        }
        let spent = budget
        XCTAssertEqual(spent.failures, 3)
        XCTAssertTrue(spent.hasRepresigned)

        for index in 0 ..< 10 {
            let expired = index.isMultiple(of: 2)
                ? failure(403, "AccessDenied", "Request has expired")
                : failure(400, "ExpiredToken", "The provided token has expired.")
            let decision = policy.decision(after: expired, budget: &budget, attemptOutlivedItsURL: true)
            guard case .represign = decision else {
                return XCTFail("Expected outlived expiry \(index + 1) to be presigned again: \(decision)")
            }
            XCTAssertEqual(budget, spent, "after outlived expiry \(index + 1)")
        }
        let inLifetime = failure(400, "ExpiredToken", "The provided token has expired.")
        guard case .fail(let last) = policy.decide(inLifetime, &budget) else {
            return XCTFail("Expected the expiry within its URL's lifetime to fail the request")
        }
        XCTAssertEqual(last as? TransferResponseFailure, inLifetime)
        XCTAssertEqual(budget.failures, 4)
    }

    /// An expiry whose attempt outlived its URL doesn't spend the free presign.
    ///
    /// - Given: a fresh budget
    /// - When:
    ///    - an attempt that outlived its URL fails with S3's 403 "Request has expired", and then one within its URL's
    ///      lifetime fails with the 400 `ExpiredToken`
    /// - Then:
    ///    - both are presigned again at once; only the second spends the free presign, and nothing is counted
    ///
    func testAnExpiryAfterItsURLsLifetimeLeavesTheFreePresign() {
        var budget = RetryBudget()
        let outlived = policy.decision(
            after: failure(403, "AccessDenied", "Request has expired"),
            budget: &budget,
            attemptOutlivedItsURL: true
        )
        guard case .represign = outlived else {
            return XCTFail("Expected a presign: \(outlived)")
        }
        XCTAssertEqual(budget, RetryBudget())

        guard case .represign = policy.decide(failure(400, "ExpiredToken"), &budget) else {
            return XCTFail("Expected the free presign")
        }
        XCTAssertTrue(budget.hasRepresigned)
        XCTAssertEqual(budget.failures, 0)
    }

    /// A permanent failure fails the request at once with its error, whatever is left of the budget.
    ///
    /// - Given: a fresh budget
    /// - When:
    ///    - an attempt fails with 403 `AccessDenied`, or with a missing file
    /// - Then:
    ///    - each fails the request with its own error, and counts nothing
    ///
    func testAPermanentFailureFailsAtOnce() {
        for error in [failure(403, "AccessDenied", "Access Denied"), URLError(.fileDoesNotExist)] as [Error] {
            var budget = RetryBudget()
            guard case .fail(let failed) = policy.decide(error, &budget) else {
                return XCTFail("Expected \(error) to fail the request")
            }
            XCTAssertEqual(String(describing: failed), String(describing: error))
            XCTAssertEqual(budget, RetryBudget())
        }
    }

    /// A task the system cancelled is retried.
    ///
    /// - Given: a fresh budget
    /// - When:
    ///    - an attempt fails with `NSURLErrorCancelled`, which reaches the policy only for a task the coordinator didn't
    ///      cancel
    /// - Then:
    ///    - it is retried after the first backoff
    ///
    func testATaskTheSystemCancelledIsRetried() {
        var budget = RetryBudget()
        XCTAssertEqual(policy.decide(URLError(.cancelled), &budget).delay, 0.25)
    }

    /// Backoffs are full jitter: drawn from the RNG between 0 and a bound that doubles from 0.5 s up to 20 s.
    ///
    /// - Given: a seeded RNG
    /// - When:
    ///    - 1,000 requests each fail three times, and are throttled seven times
    /// - Then:
    ///    - each delay is at least 0 and below its bound, 0.5 s, 1 s and 2 s for the failures, and up to 20 s for the
    ///      throttles, the seventh's; the delays spread over their range; and the bound reaches 20 s and stays there
    ///
    func testBackoffsAreFullJitterBelowADoublingBound() {
        let random = SeededRandom(seed: 0x5eed)
        let seeded = RetryPolicy(random: { random.next() })
        var delays: [[TimeInterval]] = [[], [], []]
        var throttleDelays: [[TimeInterval]] = Array(repeating: [], count: 7)
        for _ in 0 ..< 1_000 {
            var budget = RetryBudget()
            for failure in 0 ..< 3 {
                delays[failure].append(seeded.decide(URLError(.timedOut), &budget).delay ?? -1)
            }
            for throttle in 0 ..< 7 {
                throttleDelays[throttle].append(seeded.decide(failure(503, "SlowDown"), &budget).delay ?? -1)
            }
        }
        for (index, bound) in [0.5, 1, 2].enumerated() {
            XCTAssertTrue(delays[index].allSatisfy { $0 >= 0 && $0 < bound }, "after \(index + 1) failures")
            XCTAssertLessThan(delays[index].min() ?? bound, bound * 0.05)
            XCTAssertGreaterThan(delays[index].max() ?? 0, bound * 0.95)
        }
        for (index, bound) in [0.5, 1, 2, 4, 8, 16, 20].enumerated() {
            XCTAssertTrue(throttleDelays[index].allSatisfy { $0 >= 0 && $0 < bound }, "after \(index + 1) throttles")
            XCTAssertLessThan(throttleDelays[index].min() ?? bound, bound * 0.05)
            XCTAssertGreaterThan(throttleDelays[index].max() ?? 0, bound * 0.95)
        }
        let bounds = (1 ... 8).map(RetryPolicy.backoffBound(afterFailures:))
        XCTAssertEqual(bounds, [0.5, 1, 2, 4, 8, 16, 20, 20])
    }

    /// The delay is the RNG's value times the bound.
    ///
    /// - Given: RNGs that return 0 and nearly 1
    /// - When:
    ///    - a first attempt fails
    /// - Then:
    ///    - the delays are 0 and just under 0.5 s
    ///
    func testTheDelayIsTheRandomValueTimesTheBound() {
        var budget = RetryBudget()
        XCTAssertEqual(RetryPolicy(random: { 0 }).decide(failure(500), &budget).delay, 0)
        budget = RetryBudget()
        let nearlyOne = 1 - Double.ulpOfOne
        let delay = RetryPolicy(random: { nearlyOne }).decide(failure(500), &budget).delay
        XCTAssertEqual(delay ?? 0, 0.5 * nearlyOne, accuracy: 1e-12)
        XCTAssertLessThan(delay ?? 1, 0.5)
    }

    private func failure(_ status: Int, _ code: String? = nil, _ message: String? = nil) -> TransferResponseFailure {
        TransferResponseFailure(statusCode: status, s3ErrorCode: code, message: message)
    }
}

private extension RetryPolicy {
    /// The decision for an attempt whose task ended within its URL's lifetime, as every test's but the outlived ones.
    func decide(_ error: Error, _ budget: inout RetryBudget) -> RetryDecision {
        decision(after: error, budget: &budget, attemptOutlivedItsURL: false)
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

/// A seeded SplitMix64 generator of values in `0 ..< 1`, so jitter draws repeat from run to run.
///
/// - Note: `@unchecked Sendable`: `state` is only touched while holding `lock`.
final class SeededRandom: @unchecked Sendable {
    private let lock = NSLock()
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    func next() -> Double {
        lock.lock()
        defer { lock.unlock() }
        state &+= 0x9e3779b97f4a7c15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xbf58476d1ce4e5b9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94d049bb133111eb
        mixed ^= mixed >> 31
        return Double(mixed >> 11) / Double(UInt64(1) << 53)
    }
}
