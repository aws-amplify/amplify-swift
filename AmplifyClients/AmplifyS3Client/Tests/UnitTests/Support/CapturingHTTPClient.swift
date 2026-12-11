//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
import SmithyHTTPAPI

/// An HTTP engine that records every request the SDK sends and answers from a script.
///
/// - Note: `@unchecked Sendable`: `captured` is only touched while holding `lock`.
final class CapturingHTTPClient: HTTPClient, @unchecked Sendable {
    /// The default answer. The SDK does not retry it.
    struct Stop: Error {}

    private let lock = NSLock()
    private var captured: [HTTPRequest] = []
    private let respond: @Sendable (HTTPRequest) async throws -> HTTPResponse

    /// - Parameter respond: Answers each request; it can suspend, so a test can hold a request in flight.
    init(respond: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse = { _ in throw Stop() }) {
        self.respond = respond
    }

    /// Every request, in order.
    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    /// The `User-Agent` header of every request, in order.
    var userAgents: [String?] {
        requests.map { $0.headers.value(for: "User-Agent") }
    }

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        record(request)
        return try await respond(request)
    }

    private func record(_ request: HTTPRequest) {
        lock.lock()
        captured.append(request)
        lock.unlock()
    }

    /// Answers with an empty `200 OK`, which decodes as a HeadObject response.
    static func ok() -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { _ in HTTPResponse(headers: Headers(["Content-Length": "0"]), body: .noStream, statusCode: .ok) }
    }
}
