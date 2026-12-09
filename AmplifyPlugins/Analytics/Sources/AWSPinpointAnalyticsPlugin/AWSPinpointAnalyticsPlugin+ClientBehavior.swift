//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import Foundation
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint

public extension AWSPinpointAnalyticsPlugin {
    func identifyUser(userId: String, userProfile: AnalyticsUserProfile?) {
        reportUnsupported("Identifying users")
    }

    func record(event: AnalyticsEvent) {
        reportUnsupported("Recording analytics events")
    }

    func record(eventWithName eventName: String) {
        reportUnsupported("Recording analytics events")
    }

    func registerGlobalProperties(_ properties: [String: AnalyticsPropertyValue]) {
        reportUnsupported("Registering global analytics properties")
    }

    func unregisterGlobalProperties(_ keys: Set<String>?) {
        reportUnsupported("Unregistering global analytics properties")
    }

    func flushEvents() {
        reportUnsupported("Flushing analytics events")
    }

    func enable() {}

    func disable() {}

    /// Retrieve the escape hatch to perform actions directly on PinpointClient.
    ///
    /// - Returns: PinpointClientProtocol instance
    func getEscapeHatch() -> PinpointClientProtocol {
        pinpoint.pinpointClient
    }

    // Logs rather than throws: the category's APIs can't throw
    private func reportUnsupported(_ operation: String) {
        var isFirstReport = false
        reportedOperations.with { isFirstReport = $0.insert(operation).inserted }
        guard isFirstReport else {
            return
        }

        log.error(
            "\(PinpointEndOfSupport.unsupportedMessage(operation)) \(PinpointEndOfSupport.analyticsRecoverySuggestion)"
        )
    }
}
