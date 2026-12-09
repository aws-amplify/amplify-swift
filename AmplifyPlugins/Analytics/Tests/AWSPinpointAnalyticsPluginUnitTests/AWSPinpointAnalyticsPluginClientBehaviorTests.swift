//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPinpoint
import XCTest
@testable import Amplify
@testable import AWSPinpointAnalyticsPlugin
@_spi(InternalAWSPinpoint) @testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointAnalyticsPluginClientBehaviorTests: AWSPinpointAnalyticsPluginTestBase, @unchecked Sendable {
    // MARK: - End of support errors

    /// Test that identifyUser logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - identifyUser is called
    /// - Then:
    ///    - It logs the end-of-support error for identifying users
    ///
    func testIdentifyUser_shouldLogEndOfSupport() {
        let profile = AnalyticsUserProfile(name: "name", email: "email", plan: "plan")

        analyticsPlugin.identifyUser(userId: "userId", userProfile: profile)

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Identifying users")])
    }

    /// Test that recording an event logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - record(event:) is called
    /// - Then:
    ///    - It logs the end-of-support error for recording events
    ///
    func testRecordEvent_shouldLogEndOfSupport() {
        analyticsPlugin.record(event: BasicAnalyticsEvent(name: "eventName", properties: ["key": "value"]))

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Recording analytics events")])
    }

    /// Test that recording an event by name logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - record(eventWithName:) is called
    /// - Then:
    ///    - It logs the end-of-support error for recording events
    ///
    func testRecordEventWithName_shouldLogEndOfSupport() {
        analyticsPlugin.record(eventWithName: "eventName")

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Recording analytics events")])
    }

    /// Test that registering global properties logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - registerGlobalProperties is called, with a key longer than the 50 characters Pinpoint allowed
    /// - Then:
    ///    - It logs the end-of-support error for registering global properties, and doesn't crash
    ///
    func testRegisterGlobalProperties_shouldLogEndOfSupport() {
        analyticsPlugin.registerGlobalProperties([String(repeating: "k", count: 51): "value"])

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Registering global analytics properties")])
    }

    /// Test that unregistering global properties logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - unregisterGlobalProperties is called
    /// - Then:
    ///    - It logs the end-of-support error for unregistering global properties
    ///
    func testUnregisterGlobalProperties_shouldLogEndOfSupport() {
        analyticsPlugin.unregisterGlobalProperties(["key"])

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Unregistering global analytics properties")])
    }

    /// Test that flushing events logs the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - flushEvents is called
    /// - Then:
    ///    - It logs the end-of-support error for flushing events
    ///
    func testFlushEvents_shouldLogEndOfSupport() {
        analyticsPlugin.flushEvents()

        XCTAssertEqual(loggedErrors.get(), [endOfSupportError("Flushing analytics events")])
    }

    /// Test that each operation is reported once
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - Both record methods are called several times, and flushEvents twice
    /// - Then:
    ///    - One error is logged for recording events and one for flushing them
    ///
    func testEachOperation_shouldLogOnlyOnce() {
        for _ in 0 ..< 3 {
            analyticsPlugin.record(eventWithName: "eventName")
            analyticsPlugin.record(event: BasicAnalyticsEvent(name: "eventName"))
        }
        analyticsPlugin.flushEvents()
        analyticsPlugin.flushEvents()

        XCTAssertEqual(
            loggedErrors.get(),
            [endOfSupportError("Recording analytics events"), endOfSupportError("Flushing analytics events")]
        )
    }

    /// Test that enable and disable do nothing
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - disable and enable are called
    /// - Then:
    ///    - No error or warning is logged
    ///
    func testEnableAndDisable_shouldNotLog() {
        analyticsPlugin.disable()
        analyticsPlugin.enable()

        XCTAssertTrue(loggedErrors.get().isEmpty)
        XCTAssertTrue(loggedWarnings.get().isEmpty)
    }

    /// Test that the APIs don't report through the Hub
    ///
    /// - Given: A configured plugin and a listener for the events the plugin used to send on the Analytics Hub channel
    /// - When:
    ///    - Every API is called
    /// - Then:
    ///    - The listener receives nothing
    ///
    func testAPIs_shouldNotDispatchHubEvents() async {
        let hubEventReceived = expectation(description: "Hub event received")
        hubEventReceived.isInverted = true
        // Only the plugin's events: Amplify.configure also sends one on this channel
        let pluginEvents = [
            HubPayload.EventName.Analytics.identifyUser,
            HubPayload.EventName.Analytics.record,
            HubPayload.EventName.Analytics.flushEvents
        ]
        let token = Amplify.Hub.listen(to: .analytics, isIncluded: { pluginEvents.contains($0.eventName) }) { _ in
            hubEventReceived.fulfill()
        }

        analyticsPlugin.identifyUser(userId: "userId", userProfile: nil)
        analyticsPlugin.record(eventWithName: "eventName")
        analyticsPlugin.registerGlobalProperties(["key": "value"])
        analyticsPlugin.unregisterGlobalProperties(nil)
        analyticsPlugin.flushEvents()

        await fulfillment(of: [hubEventReceived], timeout: 0.5)
        Amplify.Hub.removeListener(token)
    }

    // MARK: - Escape hatch

    /// Test that the escape hatch returns the Pinpoint client
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - getEscapeHatch is called
    /// - Then:
    ///    - It returns the Pinpoint client
    ///
    func testGetEscapeHatch_shouldReturnPinpointClient() {
        let escapeHatch = analyticsPlugin.getEscapeHatch()

        XCTAssertTrue(escapeHatch is PinpointClient)
        XCTAssertEqual(mockPinpoint.escapeHatchCalled, 1)
    }
}
