//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

import AWSCognitoAuthPlugin
@testable import Amplify
@testable import AWSPinpointAnalyticsPlugin

// swiftlint:disable:next type_name
// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointAnalyticsPluginIntergrationTests: XCTestCase, @unchecked Sendable {

    static let amplifyConfiguration = "testconfiguration/AWSPinpointAnalyticsPluginIntegrationTests-amplifyconfiguration"
    static let amplifyOutputs = "testconfiguration/AWSPinpointAnalyticsPluginIntegrationTests-amplify_outputs"
    static let analyticsPluginKey = "awsPinpointAnalyticsPlugin"

    var useGen2Configuration: Bool {
        ProcessInfo.processInfo.arguments.contains("GEN2")
    }

    override func setUp() {
        do {
            try Amplify.add(plugin: AWSCognitoAuthPlugin())
            try Amplify.add(plugin: AWSPinpointAnalyticsPlugin())

            if useGen2Configuration {
                let data = try TestConfigHelper.retrieve(forResource: Self.amplifyOutputs)
                try Amplify.configure(with: .data(data))
            } else {
                let config = try TestConfigHelper.retrieveAmplifyConfiguration(forResource: Self.amplifyConfiguration)
                try Amplify.configure(config)
            }
        } catch {
            XCTFail("Failed to initialize and configure Amplify \(error)")
        }
    }

    override func tearDown() async throws {
        await Amplify.reset()
    }

    /// Test that the Analytics calls send no Hub events now that Amazon Pinpoint's engagement features ended
    ///
    /// - Given: A configured Analytics plugin, and a listener for the events it used to send
    /// - When:
    ///    - identifyUser, registerGlobalProperties, record, unregisterGlobalProperties and flushEvents are called
    /// - Then:
    ///    - The listener receives nothing, since the plugin only logs an error
    ///
    func testAnalyticsCalls_shouldNotDispatchHubEvents() async {
        let hubEventReceived = expectation(description: "Analytics Hub event received")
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

        Amplify.Analytics.identifyUser(userId: "integTest\(UUID().uuidString)")
        Amplify.Analytics.registerGlobalProperties(["globalPropertyKey": "globalPropertyValue"])
        Amplify.Analytics.record(event: BasicAnalyticsEvent(name: "eventName", properties: ["key": "value"]))
        Amplify.Analytics.unregisterGlobalProperties()
        Amplify.Analytics.flushEvents()

        await fulfillment(of: [hubEventReceived], timeout: 2)
        Amplify.Hub.removeListener(token)
    }

    func testGetEscapeHatch() throws {
        let plugin = try Amplify.Analytics.getPlugin(
            for: AWSPinpointAnalyticsPluginIntergrationTests.analyticsPluginKey)
        guard let pinpointAnalyticsPlugin = plugin as? AWSPinpointAnalyticsPlugin else {
            XCTFail("Could not get plugin of type AWSPinpointAnalyticsPlugin")
            return
        }
        let awsPinpoint = pinpointAnalyticsPlugin.getEscapeHatch()
        XCTAssertNotNil(awsPinpoint)
    }
}
