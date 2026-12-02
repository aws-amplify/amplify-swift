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
    /// Resets the state of the plugin
    func reset() async {
        if pinpoint != nil {
            pinpoint = nil
        }

        if options != nil {
            options = nil
        }

        reportedOperations.set([])
    }
}
