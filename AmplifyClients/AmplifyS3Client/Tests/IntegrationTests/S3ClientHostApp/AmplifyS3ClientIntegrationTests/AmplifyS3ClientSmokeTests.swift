//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import XCTest

final class AmplifyS3ClientSmokeTests: XCTestCase {

    /// `s3Client` reaches the test bucket with guest credentials, carrying Amplify's user agent.
    ///
    /// - Given: a client for the test bucket whose SDK engine records each request's User-Agent
    /// - When:
    ///    - `s3Client` lists the objects under a new, empty prefix
    /// - Then:
    ///    - the list succeeds with no keys, and echoes the prefix
    ///    - at least one request was sent, and every User-Agent has the SDK's `aws-sdk-swift/`, `api/s3`, `os/` and
    ///      `lang/swift` tokens, then ends with `lib/amplify-swift#<version> md/amplify-s3#<version>`, each Amplify
    ///      token once
    ///
    func testS3ClientListsWithTheAmplifyUserAgent() async throws {
        let environment = try S3IntegrationEnvironment.shared()
        let recorder = UserAgentRecorder()
        let client = try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration,
            options: AmplifyS3ClientOptions(configureClient: recorder.configureClient)
        )
        let prefix = S3IntegrationEnvironment.makePrefix()

        let output = try await client.s3Client.listObjectsV2(input: ListObjectsV2Input(
            bucket: environment.clientConfiguration.bucket,
            prefix: prefix
        ))

        XCTAssertEqual(output.keyCount, 0)
        XCTAssertEqual(output.contents?.count ?? 0, 0)
        XCTAssertEqual(output.prefix, prefix)
        let userAgents = await recorder.userAgents
        XCTAssertFalse(userAgents.isEmpty)
        for userAgent in userAgents {
            assertSDKTokens(userAgent)
            assertAmplifyTokensOnce(userAgent)
        }
    }
}

/// Fails unless `userAgent` ends with Amplify's library and client tokens, each present exactly once.
/// Copied from `Tests/UnitTests/Support/ClientTestSupport.swift`, which this target can't import; change both together.
func assertAmplifyTokensOnce(_ userAgent: String?, file: StaticString = #filePath, line: UInt = #line) {
    guard let userAgent else {
        return XCTFail("The request has no User-Agent", file: file, line: line)
    }
    let library = "lib/\(AmplifyMetadata.platformName)#\(AmplifyMetadata.version)"
    let client = "md/amplify-s3#\(AmplifyMetadata.version)"
    let tokens = userAgent.split(separator: " ").map(String.init)
    XCTAssertEqual(Array(tokens.suffix(2)), [library, client], userAgent, file: file, line: line)
    XCTAssertEqual(tokens.count(where: { $0 == library }), 1, userAgent, file: file, line: line)
    XCTAssertEqual(tokens.count(where: { $0 == client }), 1, userAgent, file: file, line: line)
}

/// Fails unless the tokens before Amplify's two include the SDK's: its version, S3's API, the OS and Swift.
/// A request without a User-Agent fails in `assertAmplifyTokensOnce`.
private func assertSDKTokens(_ userAgent: String?, file: StaticString = #filePath, line: UInt = #line) {
    guard let userAgent else {
        return
    }
    let tokens = userAgent.split(separator: " ").dropLast(2)
    for prefix in ["aws-sdk-swift/", "api/s3", "os/", "lang/swift"] {
        XCTAssertTrue(
            tokens.contains { $0.hasPrefix(prefix) },
            "\(userAgent) has no \(prefix) token before Amplify's",
            file: file,
            line: line
        )
    }
}
