//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest
@_spi(InternalAWSPinpoint) @testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class PinpointEndOfSupportTests: XCTestCase, @unchecked Sendable {
    /// Test the message for an API that no longer works
    ///
    /// - Given: An operation name
    /// - When:
    ///    - Its message is built
    /// - Then:
    ///    - It starts with the operation and names the end-of-support date
    ///
    func testUnsupportedMessage_shouldNameOperationAndDate() {
        let message = PinpointEndOfSupport.unsupportedMessage("Recording analytics events")

        XCTAssertTrue(message.hasPrefix("Recording analytics events is no longer supported."))
        XCTAssertTrue(message.contains("October 30, 2026"))
    }

    /// Test that the guidance links the migration guide
    ///
    /// - Given: The configuration warning and both recovery suggestions
    /// - When:
    ///    - They are read
    /// - Then:
    ///    - Each ends with the migration guide URL
    ///
    func testGuidance_shouldEndWithMigrationGuide() {
        let texts = [
            PinpointEndOfSupport.configurationWarning,
            PinpointEndOfSupport.analyticsRecoverySuggestion,
            PinpointEndOfSupport.pushNotificationsRecoverySuggestion
        ]

        for text in texts {
            XCTAssertTrue(text.hasSuffix(PinpointEndOfSupport.migrationGuideURL), text)
        }
    }
}
