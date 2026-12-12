//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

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
    ///    - S3's 403 `AccessDenied` "Request has expired…" and its 400 `ExpiredToken` are an expired URL, and nothing
    ///      else is: not another 403 message, code or status, nor a message that has the phrase later on
    ///    - 429, 500, 502, 503, 504, the transient codes, network and host lookup failures in any domain, unreadable
    ///      responses, a disconnected background session and a task the system cancelled are transient
    ///    - everything else is permanent: other statuses and codes, -995, -996, file and URL errors, a client error and
    ///      a cancelled caller
    ///
    func testTheClassificationTable() {
        let expired = RetryPolicy.Classification.expiredURL
        let transient = RetryPolicy.Classification.transient
        let permanent = RetryPolicy.Classification.permanent
        let rows: [(String, Error, RetryPolicy.Classification)] = [
            ("403 expired", failure(403, "AccessDenied", "Request has expired"), expired),
            ("403 expired, with more text", failure(403, "AccessDenied", "Request has expired since 12:00"), expired),
            ("400 ExpiredToken", failure(400, "ExpiredToken", "The provided token has expired."), expired),
            ("400 ExpiredToken, no message", failure(400, "ExpiredToken"), expired),
            ("403 AccessDenied", failure(403, "AccessDenied", "Access Denied"), permanent),
            ("403 AccessDenied, no message", failure(403, "AccessDenied"), permanent),
            ("403 with no body", failure(403), permanent),
            ("403 ExpiredToken", failure(403, "ExpiredToken", "The provided token has expired."), permanent),
            ("400 AccessDenied expired", failure(400, "AccessDenied", "Request has expired"), permanent),
            ("403 SignatureDoesNotMatch expired", failure(403, "SignatureDoesNotMatch", "Request has expired"), permanent),
            ("403 expired, lowercase", failure(403, "AccessDenied", "request has expired"), permanent),
            ("403 expiry mid-message", failure(403, "AccessDenied", "Presigned Request has expired"), permanent),
            ("429", failure(429), transient),
            ("500", failure(500), transient),
            ("502", failure(502), transient),
            ("503", failure(503), transient),
            ("504", failure(504), transient),
            ("503 SlowDown", failure(503, "SlowDown"), transient),
            ("400 RequestTimeout", failure(400, "RequestTimeout"), transient),
            ("500 InternalError", failure(500, "InternalError"), transient),
            ("503 ServiceUnavailable", failure(503, "ServiceUnavailable"), transient),
            ("400 Throttling", failure(400, "Throttling"), transient),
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
            ("connection lost", URLError(.networkConnectionLost), transient),
            ("not connected", URLError(.notConnectedToInternet), transient),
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
            ("POSIX access", POSIXError(.EACCES), permanent),
            ("CFNetwork host not found", NSError(domain: "kCFErrorDomainCFNetwork", code: 1), transient),
            ("CFNetwork host lookup", NSError(domain: "kCFErrorDomainCFNetwork", code: 2), transient),
            ("CFNetwork timed out", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorTimedOut), transient),
            ("CFNetwork cannot find host", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorCannotFindHost), transient),
            ("CFNetwork DNS lookup", NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorDNSLookupFailed), transient),
            ("CFNetwork other", NSError(domain: "kCFErrorDomainCFNetwork", code: 310), permanent),
            ("an S3Error", S3Error.credentials("The provider failed.", "Fix it."), permanent),
            ("a CancellationError", CancellationError(), permanent),
            ("another error", FixtureError(), permanent)
        ]
        for (name, error, expected) in rows {
            XCTAssertEqual(RetryPolicy.classify(error), expected, name)
        }
    }

    /// A request has 1 + 3 attempts, and the fourth failure fails it with that attempt's error.
    ///
    /// - Given: a jitter of one half
    /// - When:
    ///    - four attempts fail, with a timeout, a 503, a lost connection and a 500
    /// - Then:
    ///    - the first three are retried after 0.25 s, 0.5 s and 1 s, and the fourth fails with the 500
    ///
    func testARequestHasFourAttemptsAndFailsWithTheLastError() throws {
        var budget = RetryBudget()
        let errors: [Error] = [URLError(.timedOut), failure(503), URLError(.networkConnectionLost), failure(500)]
        let decisions = errors.map { policy.decision(after: $0, budget: &budget) }

        XCTAssertEqual(decisions.prefix(3).map(\.delay), [0.25, 0.5, 1])
        guard case .fail(let last) = decisions[3] else {
            return XCTFail("Expected the fourth failure to fail the request: \(decisions[3])")
        }
        XCTAssertEqual(last as? TransferResponseFailure, failure(500))
        XCTAssertEqual(budget.failures, 4)
    }

    /// An expired URL is presigned again once without counting; a later expiry counts like a transient failure.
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
        let first = policy.decision(after: failure(403, "AccessDenied", "Request has expired"), budget: &budget)
        guard case .represign = first else {
            return XCTFail("Expected a presign: \(first)")
        }
        XCTAssertEqual(budget.failures, 0)
        XCTAssertTrue(budget.hasRepresigned)

        let retries = (0 ..< 3).map { _ in policy.decision(after: failure(503), budget: &budget) }
        XCTAssertEqual(retries.map(\.delay), [0.25, 0.5, 1])
        let expiredAgain = failure(400, "ExpiredToken", "The provided token has expired.")
        guard case .fail(let last) = policy.decision(after: expiredAgain, budget: &budget) else {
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
        _ = policy.decision(after: failure(400, "ExpiredToken"), budget: &budget)
        let decision = policy.decision(after: failure(400, "ExpiredToken"), budget: &budget)
        XCTAssertEqual(decision.delay, 0.25)
        XCTAssertEqual(budget.failures, 1)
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
            guard case .fail(let failed) = policy.decision(after: error, budget: &budget) else {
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
        XCTAssertEqual(policy.decision(after: URLError(.cancelled), budget: &budget).delay, 0.25)
    }

    /// Backoffs are full jitter: drawn from the RNG between 0 and a bound that doubles from 0.5 s up to 20 s.
    ///
    /// - Given: a seeded RNG
    /// - When:
    ///    - 1,000 requests each fail three times
    /// - Then:
    ///    - each delay is at least 0 and below its bound, 0.5 s, 1 s and 2 s; the delays spread over their range; and
    ///      the bound reaches 20 s and stays there
    ///
    func testBackoffsAreFullJitterBelowADoublingBound() {
        let random = SeededRandom(seed: 0x5eed)
        let seeded = RetryPolicy(random: { random.next() })
        var delays: [[TimeInterval]] = [[], [], []]
        for _ in 0 ..< 1_000 {
            var budget = RetryBudget()
            for failure in 0 ..< 3 {
                delays[failure].append(seeded.decision(after: URLError(.timedOut), budget: &budget).delay ?? -1)
            }
        }
        for (index, bound) in [0.5, 1, 2].enumerated() {
            XCTAssertTrue(delays[index].allSatisfy { $0 >= 0 && $0 < bound }, "after \(index + 1) failures")
            XCTAssertLessThan(delays[index].min() ?? bound, bound * 0.05)
            XCTAssertGreaterThan(delays[index].max() ?? 0, bound * 0.95)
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
        XCTAssertEqual(RetryPolicy(random: { 0 }).decision(after: failure(500), budget: &budget).delay, 0)
        budget = RetryBudget()
        let nearlyOne = 1 - Double.ulpOfOne
        let delay = RetryPolicy(random: { nearlyOne }).decision(after: failure(500), budget: &budget).delay
        XCTAssertEqual(delay ?? 0, 0.5 * nearlyOne, accuracy: 1e-12)
        XCTAssertLessThan(delay ?? 1, 0.5)
    }

    private func failure(_ status: Int, _ code: String? = nil, _ message: String? = nil) -> TransferResponseFailure {
        TransferResponseFailure(statusCode: status, s3ErrorCode: code, message: message)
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
