//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPinpoint
import XCTest
@testable import AmplifyTestCommon
@_spi(InternalAWSPinpoint) @testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointFactoryTests: XCTestCase, @unchecked Sendable {
    private let region = "us-east-1"

    override func setUp() {
        AWSPinpointFactory.credentialIdentityResolver = MockCredentialsProvider()
    }

    /// Test that the factory reuses the context of an app id and region
    ///
    /// - Given: A context created for an app id and region
    /// - When:
    ///    - Another one is requested for the same app id and region
    /// - Then:
    ///    - The same context is returned, holding a `PinpointClient`
    ///
    func testSharedPinpoint_withSameAppIdAndRegion_shouldReturnSameContext() throws {
        let appId = UUID().uuidString

        let first = try AWSPinpointFactory.sharedPinpoint(appId: appId, region: region)
        let second = try AWSPinpointFactory.sharedPinpoint(appId: appId, region: region)

        XCTAssertTrue((first as AnyObject) === (second as AnyObject))
        XCTAssertTrue(first.pinpointClient is PinpointClient)
    }

    /// Test that the factory creates a context per app id
    ///
    /// - Given: A context created for an app id
    /// - When:
    ///    - One is requested for another app id
    /// - Then:
    ///    - A different context is returned
    ///
    func testSharedPinpoint_withAnotherAppId_shouldReturnAnotherContext() throws {
        let first = try AWSPinpointFactory.sharedPinpoint(appId: UUID().uuidString, region: region)
        let second = try AWSPinpointFactory.sharedPinpoint(appId: UUID().uuidString, region: region)

        XCTAssertFalse((first as AnyObject) === (second as AnyObject))
    }
}
