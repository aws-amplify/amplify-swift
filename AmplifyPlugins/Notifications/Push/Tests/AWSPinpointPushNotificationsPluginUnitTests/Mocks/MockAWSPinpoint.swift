//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPinpoint
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint

class MockAWSPinpoint: AWSPinpointBehavior {
    var pinpointClient: PinpointClientProtocol = try! PinpointClient(region: "us-east-1")
}
