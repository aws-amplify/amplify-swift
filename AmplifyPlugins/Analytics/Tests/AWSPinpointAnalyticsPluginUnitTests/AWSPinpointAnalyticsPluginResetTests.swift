//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint
import XCTest
@testable import AWSPinpointAnalyticsPlugin

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointAnalyticsPluginResetTests: AWSPinpointAnalyticsPluginTestBase, @unchecked Sendable {
    /// Test that reset clears the plugin
    ///
    /// - Given: A configured plugin that has logged an end-of-support error
    /// - When:
    ///    - The plugin is reset and configured again
    /// - Then:
    ///    - Its Pinpoint context is cleared, and the error is logged again
    ///
    func testReset() async {
        analyticsPlugin.flushEvents()

        let resettable = analyticsPlugin as Resettable
        await resettable.reset()
        XCTAssertNil(analyticsPlugin.pinpoint)

        analyticsPlugin.configure(pinpoint: mockPinpoint)
        analyticsPlugin.flushEvents()
        XCTAssertEqual(loggedErrors.get().count, 2)
    }
}
