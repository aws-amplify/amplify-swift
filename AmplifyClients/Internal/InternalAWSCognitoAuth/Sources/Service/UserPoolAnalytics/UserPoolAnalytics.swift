//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSCognitoIdentityProvider
import Foundation

package struct UserPoolAnalytics: UserPoolAnalyticsBehavior {

    package static let AWSPinpointContextKeychainService = "com.amazonaws.AWSPinpointContext"
    package static let AWSPinpointContextKeychainUniqueIdKey = "com.amazonaws.AWSPinpointContextKeychainUniqueIdKey"
    package let pinpointEndpoint: String?

    /// - Parameter logger: the caller's, which the Pinpoint context's keychain store logs through.
    package init(
        _ configuration: UserPoolConfigurationData?,
        credentialStoreEnvironment: CredentialStoreEnvironment,
        logger: any EngineScopedLogger
    ) {

        if let pinpointId = configuration?.pinpointAppId, !pinpointId.isEmpty {
            self.pinpointEndpoint = UserPoolAnalytics.getInternalPinpointEndpoint(
                credentialStoreEnvironment,
                logger: logger
            )
        } else {
            self.pinpointEndpoint = nil
        }
    }

    /// The endpoint ID the Pinpoint plugins keep, or `nil` when there is none.
    ///
    /// Read only: those plugins migrate an older ID into this account only while it's empty, so an ID written
    /// here would replace the app's real one.
    package static func getInternalPinpointEndpoint(
        _ credentialStoreEnvironment: CredentialStoreEnvironment,
        logger: any EngineScopedLogger
    ) -> String? {
        let legacyKeychainStore = credentialStoreEnvironment.legacyKeychainStore(
            AWSPinpointContextKeychainService,
            logger: logger
        )

        guard let value = try? legacyKeychainStore._getString(AWSPinpointContextKeychainUniqueIdKey),
              !value.isEmpty
        else {
            return nil
        }
        return value
    }

    package func analyticsMetadata() -> CognitoIdentityProviderClientTypes.AnalyticsMetadataType? {
        if let pinpointEndpoint {
            return .init(analyticsEndpointId: pinpointEndpoint)
        }
        return nil
    }

}
