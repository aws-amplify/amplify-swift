//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPinpoint
import Foundation
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint

class MockAWSPinpoint: AWSPinpointBehavior {
    let client: PinpointClientProtocol = try! PinpointClient(region: "us-east-1")
    var escapeHatchCalled = 0

    var pinpointClient: PinpointClientProtocol {
        escapeHatchCalled += 1
        return client
    }
}
