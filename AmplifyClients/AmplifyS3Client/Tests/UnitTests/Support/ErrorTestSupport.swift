//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import SmithyHTTPAPI
import SmithyRetries
import SmithyRetriesAPI
import XCTest

/// S3 error responses for a `CapturingHTTPClient` to answer with.
enum S3Responses {
    /// S3's `<Error>` body; `region` is the `Region` S3 sends with a wrong-region signature error.
    static func errorXML(code: String, message: String, requestId: String = "REQUEST1", region: String? = nil) -> Data {
        let regionElement = region.map { "<Region>\($0)</Region>" } ?? ""
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <Error><Code>\(code)</Code><Message>\(message)</Message>\(regionElement)<RequestId>\(requestId)</RequestId><HostId>HOST</HostId></Error>
        """.utf8)
    }

    /// Answers every request with `status`, `headers` and `body`. `HTTPStatusCode` is not `Sendable`, so it is built
    /// inside the closure.
    static func respond(
        status: Int,
        headers: [String: String] = [:],
        body: Data? = nil
    ) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { _ in
            HTTPResponse(
                headers: Headers(headers),
                body: body.map { .data($0) } ?? .noStream,
                statusCode: HTTPStatusCode(rawValue: status) ?? .internalServerError
            )
        }
    }

    /// Answers every request by throwing `error`.
    static func fail(with error: Error) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { _ in throw error }
    }
}

extension AmplifyS3ClientOptions {
    /// Options whose SDK clients never retry, so an error response comes back after one request.
    static var noRetries: AmplifyS3ClientOptions {
        AmplifyS3ClientOptions(configureClient: { configuration in
            configuration.retryStrategyOptions = RetryStrategyOptions(
                backoffStrategy: ExponentialBackoffStrategy(),
                maxRetriesBase: 0
            )
        })
    }
}

/// A credentials provider that throws `error`.
struct FailingCredentialsProvider: AWSCredentialsProvider {
    let error: Error

    func resolve() async throws -> AWSCredentials {
        throw error
    }
}

/// What a test expects an `S3Error` to be.
struct ExpectedS3Error {
    let caseName: String
    let description: String
    let suggestion: String
    var statusCode: Int?
    var s3ErrorCode: String?
}

/// Fails unless `error` is the expected `S3Error`, with `statusCode` and `s3ErrorCode` as expected.
func assertS3Error(_ error: Error, _ expected: ExpectedS3Error, file: StaticString = #filePath, line: UInt = #line) {
    guard let s3Error = error as? S3Error else {
        return XCTFail("Not an S3Error: \(error)", file: file, line: line)
    }
    XCTAssertEqual(s3Error.caseName, expected.caseName, file: file, line: line)
    XCTAssertEqual(s3Error.errorDescription, expected.description, file: file, line: line)
    XCTAssertEqual(s3Error.recoverySuggestion, expected.suggestion, file: file, line: line)
    XCTAssertEqual(s3Error.statusCode, expected.statusCode, "statusCode", file: file, line: line)
    XCTAssertEqual(s3Error.s3ErrorCode, expected.s3ErrorCode, "s3ErrorCode", file: file, line: line)
}

/// Opens once, letting every waiter through.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Checks `condition` every millisecond until it holds, for at most `timeout` seconds. `Task.sleep` suspends without
/// holding a thread, so this also works under the test plan's strict cooperative pool.
func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return condition()
}

/// A credentials provider that answers from a script, one outcome per call, then succeeds; it counts its calls.
///
/// - Note: `@unchecked Sendable`: `script` and `count` are only touched while holding `lock`.
final class ScriptedCredentialsProvider: AWSCredentialsProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Error?]
    private var count = 0
    private let gate: Gate?

    /// - Parameters:
    ///   - script: What each call throws, in order; `nil` returns credentials.
    ///   - gate: Held open before each call returns.
    init(_ script: [Error?] = [], gate: Gate? = nil) {
        self.script = script
        self.gate = gate
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func resolve() async throws -> AWSCredentials {
        let outcome = next()
        await gate?.wait()
        if let outcome {
            throw outcome
        }
        return TestCredentials(accessKeyId: "AKIDEXAMPLE")
    }

    private func next() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return script.isEmpty ? nil : script.removeFirst()
    }
}

/// Records every log line, from any test; register it once with `AmplifyLogging.addSink`.
///
/// - Note: `@unchecked Sendable`: `lines` is only touched while holding `lock`.
final class RecordingLogSink: LogSinkBehavior, @unchecked Sendable {
    static let shared: RecordingLogSink = {
        let sink = RecordingLogSink()
        AmplifyLogging.addSink(sink)
        return sink
    }()

    let id = UUID().uuidString
    private let lock = NSLock()
    private var lines: [String] = []

    /// Each line as "<level> <name>: <content>".
    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func isEnabled(for logLevel: LogLevel) -> Bool {
        true
    }

    func emit(message: LogMessage) {
        lock.lock()
        lines.append("\(message.level) \(message.name): \(message.content)")
        lock.unlock()
    }
}
