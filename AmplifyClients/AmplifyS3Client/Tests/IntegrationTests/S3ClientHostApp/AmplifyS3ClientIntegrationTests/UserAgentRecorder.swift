//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import SmithyHTTPAPI

/// Records each request's `User-Agent`, and nothing else, then sends the request on.
actor UserAgentRecorder {
    private var recorded: [String?] = []

    /// In the order sent; `nil` for a request without one.
    var userAgents: [String?] {
        recorded
    }

    /// Wraps the SDK's engine; Amplify's user-agent engine then wraps this one, so it sees the final header.
    nonisolated var configureClient: AmplifyS3ClientSDKConfigurationProvider {
        { configuration in
            configuration.httpClientEngine = Engine(target: configuration.httpClientEngine, recorder: self)
        }
    }

    private func record(_ userAgent: String?) {
        recorded.append(userAgent)
    }

    private struct Engine: HTTPClient {
        let target: any HTTPClient
        let recorder: UserAgentRecorder

        func send(request: HTTPRequest) async throws -> HTTPResponse {
            await recorder.record(request.headers.value(for: "User-Agent"))
            return try await target.send(request: request)
        }
    }
}
