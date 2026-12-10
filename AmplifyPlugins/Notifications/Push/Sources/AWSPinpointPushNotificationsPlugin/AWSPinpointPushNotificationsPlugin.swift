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

/// The AWSPinpointPushNotificationsPlugin implements the Push Notifications support for Pinpoint
///
/// Since Amazon Pinpoint's end of support on October 30, 2026, its APIs throw `PushNotificationsError.service`.
/// Configuring still registers with APNs and requests authorization, and `recordNotificationOpened` still opens the
/// notification's deep link before it throws.
/// - Note: `@unchecked Sendable` to satisfy the `Sendable` requirement on `Plugin`. The Pinpoint
///   client and configuration are populated during `configure(using:)` before any client call can
///   reach them.
public final class AWSPinpointPushNotificationsPlugin: PushNotificationsCategoryPlugin, @unchecked Sendable {
    /// Holds the Pinpoint client returned by `getEscapeHatch()`
    var pinpoint: AWSPinpointBehavior!

    /// The `UNAuthorizationOptions` permissions  that are going to be requested.
    var options: UNAuthorizationOptions

    /// Opens a notification's deep link. Replaced in tests.
    var openDeeplink: @MainActor (URL) -> Void = { url in
        AWSPinpointPushNotificationsPlugin.open(url)
    }

    /// The unique key of the plugin within the Push Notifications category
    public var key: PluginKey {
        "awsPinpointPushNotificationsPlugin"
    }

    /// Creates an instance of the AWSPinpointPushNotificationsPlugin and optionally requests Push Notifications authorization from the user.
    ///
    /// - Parameter options: The `UNAuthorizationOptions` permissions to request. Does not request permissions by default.
    public init(options: UNAuthorizationOptions = []) {
        self.options = options
    }
}

extension AWSPinpointPushNotificationsPlugin: AmplifyVersionable { }
