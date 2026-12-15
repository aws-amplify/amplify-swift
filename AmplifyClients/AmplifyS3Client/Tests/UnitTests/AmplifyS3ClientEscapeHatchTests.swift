//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class AmplifyS3ClientEscapeHatchTests: XCTestCase {

    /// `s3Client` is the client the default region's requests go through.
    ///
    /// - Given: a client for `eu-west-1`
    /// - When:
    ///    - its SDK clients for that region, without and with acceleration, are looked up
    /// - Then:
    ///    - the first is `s3Client` itself, and the accelerated one is another client for the same region
    ///
    func testS3ClientIsTheDefaultRegionClient() throws {
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-west-1", bucket: "my-app-bucket")
        )
        let clients = client.core.context.clients

        XCTAssertEqual(client.s3Client.config.region, "eu-west-1")
        XCTAssertTrue(clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false)) === client.s3Client)
        let accelerated = try XCTUnwrap(
            clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: true)) as? S3Client
        )
        XCTAssertFalse(accelerated === client.s3Client)
        XCTAssertEqual(accelerated.config.region, "eu-west-1")
        XCTAssertEqual(accelerated.config.accelerate, true)
    }
}
