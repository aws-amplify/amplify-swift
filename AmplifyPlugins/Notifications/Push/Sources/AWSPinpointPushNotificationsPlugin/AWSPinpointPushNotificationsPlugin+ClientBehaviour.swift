//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import Foundation
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint
import UserNotifications
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public extension AWSPinpointPushNotificationsPlugin {
    func identifyUser(userId: String, userProfile: UserProfile?) async throws {
        throw unsupported("Identifying users")
    }

    func registerDevice(apnsToken: Data) async throws {
        throw unsupported("Registering devices with Amazon Pinpoint")
    }

    func recordNotificationReceived(_ userInfo: Notifications.Push.UserInfo) async throws {
        throw unsupported("Recording notification events")
    }

#if !os(tvOS)
    func recordNotificationOpened(_ response: UNNotificationResponse) async throws {
        // Pushes sent with SendMessages through AWS End User Messaging still carry deep links
        let userInfo = response.notification.request.content.userInfo
        if userInfo.hasPinpointPayload, let deeplinkUrl = userInfo.deeplinkUrl {
            log.verbose("Received deeplink: \(deeplinkUrl)")
            await openDeeplink(deeplinkUrl)
        }

        throw unsupported("Recording notification events")
    }
#endif

    /// Retrieves the escape hatch to perform actions directly on PinpointClient.
    ///
    /// - Returns: PinpointClientProtocol instance
    func getEscapeHatch() -> PinpointClientProtocol {
        pinpoint.pinpointClient
    }

    private func unsupported(_ operation: String) -> PushNotificationsError {
        .service(
            PinpointEndOfSupport.unsupportedMessage(operation),
            PinpointEndOfSupport.pushNotificationsRecoverySuggestion,
            nil
        )
    }
}

extension AWSPinpointPushNotificationsPlugin {
    @MainActor
    static func open(_ url: URL) {
    #if canImport(UIKit) && !os(watchOS)
        if UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        }
    #elseif canImport(AppKit)
        NSWorkspace.shared.open(url)
    #endif
    }
}
