//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Text for the plugin APIs that Amazon Pinpoint's end of support on October 30, 2026 stopped.
@_spi(InternalAWSPinpoint)
public enum PinpointEndOfSupport {
    public static let migrationGuideURL = "https://docs.aws.amazon.com/pinpoint/latest/userguide/migrate.html"

    /// Logged when a Pinpoint plugin is configured.
    public static let configurationWarning = """
    AWS ended support for the Amazon Pinpoint engagement features, including endpoints and analytics, on \
    October 30, 2026. Recording events, identifying users and registering devices with Amazon Pinpoint now fail. \
    Use Amazon Kinesis for event collection, Amazon Connect Customer Profiles for user profiles, and AWS End User \
    Messaging to send push notifications. See \(migrationGuideURL)
    """

    public static let analyticsRecoverySuggestion = """
    Send events to Amazon Kinesis with AmplifyKinesisClient, adding sessions and global attributes with \
    AmplifyEventEnrichmentClient, and store user profiles in Amazon Connect Customer Profiles with \
    AmplifyConnectClient. See \(migrationGuideURL)
    """

    public static let pushNotificationsRecoverySuggestion = """
    Send push notifications to the device's APNs token from your backend with the SendMessages API of AWS End User \
    Messaging, and store user profiles and device tokens in Amazon Connect Customer Profiles with \
    AmplifyConnectClient. See \(migrationGuideURL)
    """

    /// The message for an API that can no longer reach Amazon Pinpoint.
    /// - Parameter operation: What the API did, phrased as a noun, such as "Recording analytics events"
    public static func unsupportedMessage(_ operation: String) -> String {
        "\(operation) is no longer supported. AWS ended support for the Amazon Pinpoint engagement features, " +
            "including endpoints and analytics, on October 30, 2026."
    }
}
