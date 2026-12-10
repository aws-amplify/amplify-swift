//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class AmplifyS3ClientUserAgentTests: XCTestCase {

    /// `s3Client` requests carry Amplify's user-agent tokens, once each.
    ///
    /// - Given: a client whose HTTP engine records requests
    /// - When:
    ///    - `s3Client` sends a HeadObject
    /// - Then:
    ///    - the User-Agent ends with `lib/amplify-swift#<version>` and `md/amplify-s3#<version>`, each exactly once
    ///
    func testS3ClientRequestsCarryTheTokensOnce() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        _ = try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        XCTAssertEqual(engine.requests.count, 1)
        assertAmplifyTokensOnce(engine.userAgents.first ?? nil)
    }

    /// Clients for other regions and for acceleration carry the tokens once each too.
    ///
    /// - Given: a client whose HTTP engine records requests
    /// - When:
    ///    - its clients for another region and for acceleration each send a HeadObject
    /// - Then:
    ///    - each User-Agent ends with Amplify's two tokens, each exactly once, so copies are not wrapped again
    ///
    func testCopiedClientsCarryTheTokensOnce() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(dependencies: .test(engine: engine))
        let keys = [
            ServiceClientCache.Key(region: "eu-west-1", accelerate: false),
            ServiceClientCache.Key(region: "us-east-1", accelerate: true)
        ]
        for key in keys {
            let copy = try XCTUnwrap(client.core.context.clients.client(for: key) as? S3Client)
            _ = try await copy.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        }
        XCTAssertEqual(engine.requests.count, 2)
        for userAgent in engine.userAgents {
            assertAmplifyTokensOnce(userAgent)
        }
    }

    /// The client's token has no version of its own.
    ///
    /// - Given: the factory's user-agent metadata, which the transfer sessions will reuse
    /// - When:
    ///    - it is read
    /// - Then:
    ///    - it is `md/amplify-s3`, since `UserAgentClientEngine` appends the version
    ///
    func testTheClientTokenHasNoVersion() {
        XCTAssertEqual(S3ClientFactory.userAgentMetadata, "md/amplify-s3")
    }
}
