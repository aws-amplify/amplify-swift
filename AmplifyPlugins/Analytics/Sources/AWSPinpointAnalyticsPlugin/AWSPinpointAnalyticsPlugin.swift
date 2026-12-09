//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSPluginsCore
import Foundation
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint

/// The AWSPinpointAnalyticsPlugin implements the Analytics APIs for Pinpoint
///
/// Since Amazon Pinpoint's end of support on October 30, 2026, its APIs only log an error, once per operation,
/// and `enable` and `disable` do nothing.
/// - Note: `@unchecked Sendable` to satisfy the `Sendable` requirement on `Plugin`. The Pinpoint
///   client and configuration are populated during `configure(using:)` before any client call can
///   reach them.
public final class AWSPinpointAnalyticsPlugin: AnalyticsCategoryPlugin, @unchecked Sendable {
    /// Holds the Pinpoint client returned by `getEscapeHatch()`
    var pinpoint: AWSPinpointBehavior!

    /// Optional passed in `options`, overrides JSON configuration if exists.
    var options: Options?

    /// The operations whose end-of-support error was logged, so repeated calls don't fill the log
    let reportedOperations = AtomicValue<Set<String>>(initialValue: [])

    /// The unique key of the plugin within the analytics category
    public var key: PluginKey {
        "awsPinpointAnalyticsPlugin"
    }

    /// Instantiates an instance of the AWSPinpointAnalyticsPlugin
    public init(options: Options? = nil) {
        self.options = options
    }
}

extension AWSPinpointAnalyticsPlugin: AmplifyVersionable { }
