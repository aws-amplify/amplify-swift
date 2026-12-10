//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest
@testable import Amplify
@testable import AmplifyTestCommon
@testable import AWSPinpointAnalyticsPlugin
@_spi(InternalAWSPinpoint) @testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointAnalyticsPluginTestBase: XCTestCase, @unchecked Sendable {
    var analyticsPlugin: AWSPinpointAnalyticsPlugin!
    var mockPinpoint: MockAWSPinpoint!
    var loggingPlugin: MockLoggingCategoryPlugin!

    /// The messages logged at the error level
    let loggedErrors = AtomicValue<[String]>(initialValue: [])
    /// The messages logged at the warn level
    let loggedWarnings = AtomicValue<[String]>(initialValue: [])

    let testAppId = "56e6f06fd4f244c6b202bc1234567890"
    let testRegion = "us-east-1"
    let testAutoFlushInterval: TimeInterval = 30
    let testTrackAppSession = true
    let testAutoSessionTrackingInterval: TimeInterval = 10

    override func setUp() async throws {
        analyticsPlugin = AWSPinpointAnalyticsPlugin()
        mockPinpoint = MockAWSPinpoint()
        analyticsPlugin.configure(pinpoint: mockPinpoint)

        await Amplify.reset()
        loggingPlugin = MockLoggingCategoryPlugin()
        loggingPlugin.listeners.append { [loggedErrors, loggedWarnings] message in
            if message.hasPrefix("error(_:): ") {
                loggedErrors.append(String(message.dropFirst("error(_:): ".count)))
            } else if message.hasPrefix("warn(_:): ") {
                loggedWarnings.append(String(message.dropFirst("warn(_:): ".count)))
            }
        }
        do {
            try Amplify.add(plugin: loggingPlugin)
            let loggingConfig = LoggingCategoryConfiguration(plugins: [loggingPlugin.key: true])
            try Amplify.configure(AmplifyConfiguration(logging: loggingConfig))
        } catch {
            XCTFail("Error setting up Amplify: \(error)")
        }
    }

    override func tearDown() async throws {
        await Amplify.reset()
        let resettable = analyticsPlugin as Resettable
        await resettable.reset()
    }

    func endOfSupportError(_ operation: String) -> String {
        "\(PinpointEndOfSupport.unsupportedMessage(operation)) \(PinpointEndOfSupport.analyticsRecoverySuggestion)"
    }
}
