//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Implemented by `PinpointContext`. This protocol allows a way to create a Mock and ensure plugin implementation is testable.
@_spi(InternalAWSPinpoint)
public protocol AWSPinpointBehavior {
    /// The low-level `PinpointClientProtocol` client returned by the plugins' escape hatch.
    /// APIs outside the Pinpoint engagement features, such as `SendMessages`, still work.
    var pinpointClient: PinpointClientProtocol { get }
}
