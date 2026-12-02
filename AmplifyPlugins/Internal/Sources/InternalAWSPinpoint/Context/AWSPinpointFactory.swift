//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSPluginsCore
import Foundation

@_spi(InternalAWSPinpoint)
public class AWSPinpointFactory {
    private struct PinpointContextKey: Hashable {
        let appId: String
        let region: String
    }

    private static let instances: AtomicDictionary<PinpointContextKey, PinpointContext> = [:]

    private init() {}

    // `nonisolated(unsafe)`: overridden by tests before use and otherwise read-only.
    nonisolated(unsafe) static var credentialIdentityResolver = AWSAuthService().getCredentialIdentityResolver()

    public static func sharedPinpoint(
        appId: String,
        region: String
    ) throws -> AWSPinpointBehavior {
        let key = PinpointContextKey(appId: appId, region: region)
        if let existingContext = instances[key] {
            return existingContext
        }

        let configuration = PinpointContextConfiguration(
            appId: appId,
            region: region,
            credentialIdentityResolver: credentialIdentityResolver
        )

        let pinpointContext = try PinpointContext(with: configuration)
        instances[key] = pinpointContext
        return pinpointContext
    }
}
