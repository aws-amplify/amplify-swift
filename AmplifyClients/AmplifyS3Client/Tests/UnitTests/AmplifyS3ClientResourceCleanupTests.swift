//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class AmplifyS3ClientResourceCleanupTests: XCTestCase {

    /// A client and everything it built are released with it.
    ///
    /// - Given: a client that has built a client for another region
    /// - When:
    ///    - its last reference goes
    /// - Then:
    ///    - the client, its context, `s3Client` and the other client are released, though the registry still holds an
    ///      entry for the context
    ///
    func testTheClientAndItsSDKClientsAreReleased() throws {
        let registry = CoordinatorRegistry()
        weak var weakClient: AmplifyS3Client?
        weak var weakContext: ServiceContext?
        weak var weakS3Client: S3Client?
        weak var weakCopy: S3Client?

        func scope() throws {
            let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))
            weakClient = client
            weakContext = client.core.context
            weakS3Client = client.s3Client
            weakCopy = client.core.context.clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: false))
                as? S3Client
            XCTAssertNotNil(weakCopy)
        }
        try scope()

        XCTAssertNil(weakClient)
        XCTAssertNil(weakContext)
        XCTAssertNil(weakS3Client)
        XCTAssertNil(weakCopy)
        XCTAssertEqual(registry.contextEntryCount, 1)
    }
}
