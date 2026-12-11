//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import Foundation
import SmithyHTTPAPI

/// Records each request's `User-Agent`, and nothing else, then sends the request on.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
final class UserAgentRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String?] = []

    /// In the order sent; `nil` for a request without one.
    var userAgents: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Wraps the SDK's engine; Amplify's user-agent engine then wraps this one, so it sees the final header.
    var configureClient: AmplifyS3ClientSDKConfigurationProvider {
        { configuration in
            configuration.httpClientEngine = Engine(target: configuration.httpClientEngine, recorder: self)
        }
    }

    private func record(_ userAgent: String?) {
        lock.lock()
        recorded.append(userAgent)
        lock.unlock()
    }

    private struct Engine: HTTPClient {
        let target: any HTTPClient
        let recorder: UserAgentRecorder

        func send(request: HTTPRequest) async throws -> HTTPResponse {
            recorder.record(request.headers.value(for: "User-Agent"))
            return try await target.send(request: request)
        }
    }
}
