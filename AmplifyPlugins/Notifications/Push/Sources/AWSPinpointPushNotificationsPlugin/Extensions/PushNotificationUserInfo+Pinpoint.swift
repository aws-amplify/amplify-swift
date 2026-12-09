//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import Foundation

extension PushNotification.UserInfo {
    private var root: [String: Any]? {
        guard let data = self[Constants.Keys.data] as? [String: Any],
              let root = data[Constants.Keys.pinpoint] as? [String: Any]
        else {
            return nil
        }

        return root
    }

    /// Whether the notification has Pinpoint campaign or journey attributes
    var hasPinpointPayload: Bool {
        root?[Constants.Keys.campaign] is [String: String] || root?[Constants.Keys.journey] is [String: String]
    }

    var deeplinkUrl: URL? {
        if let urlString = root?[Constants.Keys.deeplink] as? String,
           let deeplinkUrl = URL(string: urlString) {
            return deeplinkUrl
        }
        return nil
    }
}

extension PushNotification.UserInfo {
    private enum Constants {
        enum Keys {
            static let data = "data"
            static let pinpoint = "pinpoint"
            static let campaign = "campaign"
            static let journey = "journey"
            static let deeplink = "deeplink"
        }
    }
}
