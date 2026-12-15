//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import SmithyRetriesAPI
import XCTest

final class ClientCorePerformTests: XCTestCase {

    /// A cancelled task does no work.
    ///
    /// - Given: a task that is cancelled before it calls `perform`
    /// - When:
    ///    - `perform` runs a HeadObject
    /// - Then:
    ///    - it throws `CancellationError` without asking the credentials provider, and no request is sent
    ///
    func testACancelledTaskSendsNothing() async throws {
        let provider = ScriptedCredentialsProvider()
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine), credentialsProvider: provider)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.core.perform("get the object's properties") {
                try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(provider.calls, 0)
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// A request already sent returns its real result when the task is cancelled.
    ///
    /// - Given: an engine that holds the HeadObject response until the test lets it go
    /// - When:
    ///    - the task is cancelled while the request is in flight, and then S3 answers
    /// - Then:
    ///    - `perform` returns S3's answer, after one request
    ///
    func testACancelMidRequestReturnsTheRealResult() async throws {
        let gate = Gate()
        let engine = CapturingHTTPClient(respond: { request in
            await gate.wait()
            return try await CapturingHTTPClient.ok()(request)
        })
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let task = Task {
            try await client.core.perform("get the object's properties") {
                try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            }
        }
        let sent = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(sent)
        task.cancel()
        await gate.open()

        let output = try await task.value
        XCTAssertEqual(output.contentLength, 0)
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// A cancel during the SDK's retry backoff stops the retries, and the failure it hides is logged as any other is:
    /// with its case and S3's details, without S3's message.
    ///
    /// - Given: S3 answering 500 to every request, with a distinctive message, a 30-second backoff between attempts, and
    ///   a sink recording every log line
    /// - When:
    ///    - the task is cancelled after the first answer
    /// - Then:
    ///    - `perform` throws `CancellationError` without a second attempt, and logs one debug line saying the call was
    ///      cancelled, which names the case, the status, the code and the request ID, but not S3's message
    ///
    func testACancelDuringTheBackoffStopsTheRetries() async throws {
        let sink = RecordingLogSink.shared
        let action = "check the cancelled log for \(UUID().uuidString)"
        let marker = "marker-\(UUID().uuidString)"
        let engine = CapturingHTTPClient(respond: S3Responses.respond(
            status: 500,
            body: S3Responses.errorXML(code: "InternalError", message: "We encountered an internal error. \(marker)")
        ))
        let options = AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.retryStrategyOptions = RetryStrategyOptions(backoffStrategy: FixedBackoff(), maxRetriesBase: 2)
        })
        let client = try AmplifyS3Client.test(options: options, dependencies: .test(engine: engine))
        let task = Task {
            try await client.core.perform(action) {
                try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            }
        }
        let answered = await waitUntil { engine.requests.count == 1 }
        XCTAssertTrue(answered)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(engine.requests.count, 1)
        let lines = sink.recorded.filter { $0.contains(action) }
        XCTAssertEqual(lines, [
            "debug AmplifyS3Client: Could not \(action): cancelled, after service, HTTP 500 InternalError, request REQUEST1."
        ])
        XCTAssertFalse(sink.recorded.contains { $0.contains(marker) })
    }

    /// A provider that throws `CancellationError` while the caller is not cancelled is a provider failure.
    ///
    /// - Given: a credentials provider that throws `CancellationError`, and a task that is not cancelled
    /// - When:
    ///    - `perform` runs a HeadObject
    /// - Then:
    ///    - it throws `.credentials` with the `CancellationError` underneath, and no request is sent
    ///
    func testAProviderCancellationIsAProviderFailure() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            dependencies: .test(engine: engine),
            credentialsProvider: FailingCredentialsProvider(error: CancellationError())
        )
        do {
            _ = try await client.core.perform("get the object's properties") {
                try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "credentials", "\(error)")
            XCTAssertTrue((error as? S3Error)?.underlyingError is CancellationError)
        }
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// A cancel that lands while the credentials provider resolves stops the call before a request is sent, whether the
    /// provider then succeeds or fails.
    ///
    /// - Given: credentials providers that hold their answer until the test lets it go, one that then succeeds and one
    ///   that then fails
    /// - When:
    ///    - the task is cancelled while the provider resolves, and then the provider answers
    /// - Then:
    ///    - `perform` throws `CancellationError` for both, not `.credentials` for the failure, and no request is sent
    ///
    func testACancelWhileTheProviderResolvesSendsNothing() async throws {
        let scripts: [[Error?]] = [[], [FixtureError()]]
        for script in scripts {
            let gate = Gate()
            let provider = ScriptedCredentialsProvider(script, gate: gate)
            let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
            let client = try AmplifyS3Client.test(dependencies: .test(engine: engine), credentialsProvider: provider)
            let task = Task {
                try await client.core.perform("get the object's properties") {
                    try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
                }
            }
            let resolving = await waitUntil { provider.calls == 1 }
            XCTAssertTrue(resolving)
            task.cancel()
            await gate.open()

            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertTrue(engine.requests.isEmpty)
        }
    }

    /// A cancel that lands while a credentials resolver set in `configureClient` resolves stops the call before a
    /// request is sent, as it does for the client's own provider.
    ///
    /// - Given: resolvers set in `configureClient` that hold their answer until the test lets it go, one that then
    ///   succeeds and one that then fails
    /// - When:
    ///    - the task is cancelled while the resolver resolves, and then the resolver answers
    /// - Then:
    ///    - `perform` throws `CancellationError` for both, and no request is sent
    ///
    func testACancelWhileAConfigureClientResolverResolvesSendsNothing() async throws {
        let scripts: [[Error?]] = [[], [FixtureError()]]
        for script in scripts {
            let gate = Gate()
            let provider = ScriptedCredentialsProvider(script, gate: gate)
            let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
            let options = AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.awsCredentialIdentityResolver = FoundationToSDKCredentialsAdapter(provider: provider)
            })
            let client = try AmplifyS3Client.test(options: options, dependencies: .test(engine: engine))
            let task = Task {
                try await client.core.perform("get the object's properties") {
                    try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
                }
            }
            let resolving = await waitUntil { provider.calls == 1 }
            XCTAssertTrue(resolving)
            task.cancel()
            await gate.open()

            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertTrue(engine.requests.isEmpty)
        }
    }

    /// Only `perform` stops a cancelled task: `s3Client` called directly still sends its request.
    ///
    /// - Given: a task that is cancelled before it calls `s3Client`, and a credentials provider that succeeds
    /// - When:
    ///    - it sends a HeadObject through `s3Client` directly
    /// - Then:
    ///    - one request is sent, and S3's answer comes back
    ///
    func testACancelledTaskStillSendsThroughTheEscapeHatch() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        }
        let output = try await task.value
        XCTAssertEqual(output.contentLength, 0)
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// A failure is logged at debug with its case and S3's details, but not S3's message, which can hold the key and
    /// the identity ID.
    ///
    /// - Given: S3 answering a GetObject with 403 `AccessDenied`, whose message names the object's key and an identity
    ///   ID, and a sink recording every log line
    /// - When:
    ///    - `perform` fails
    /// - Then:
    ///    - the one debug line for the action has the case, the status, the code and the request ID, and no line holds
    ///      the key or the identity ID
    ///
    func testAFailureIsLoggedWithoutTheKey() async throws {
        let sink = RecordingLogSink.shared
        let action = "check the log for \(UUID().uuidString)"
        let identityId = "us-east-1:\(UUID().uuidString)"
        let name = "secret-\(UUID().uuidString).txt"
        let key = "private/\(identityId)/\(name)"
        let requestId = "REQ-\(UUID().uuidString)"
        let message = "User: arn:aws:sts::123456789012:assumed-role/x/CognitoIdentityCredentials is not authorized to "
            + "perform: s3:GetObject on resource: arn:aws:s3:::my-app-bucket/\(key)"
        let client = try AmplifyS3Client.test(
            options: .noRetries,
            dependencies: .test(engine: CapturingHTTPClient(respond: S3Responses.respond(
                status: 403,
                body: S3Responses.errorXML(code: "AccessDenied", message: message, requestId: requestId)
            )))
        )
        _ = try? await client.core.perform(action) {
            try await client.s3Client.getObject(input: GetObjectInput(bucket: "my-app-bucket", key: key))
        }
        let lines = sink.recorded.filter { $0.contains(action) }
        XCTAssertEqual(lines, ["debug AmplifyS3Client: Could not \(action): accessDenied, HTTP 403 AccessDenied, request \(requestId)."])
        XCTAssertFalse(sink.recorded.contains { $0.contains(name) || $0.contains(identityId) })
    }
}

/// Waits 30 seconds before every retry.
private struct FixedBackoff: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval {
        30
    }
}
