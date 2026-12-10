//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
@testable import InternalAWSPinpoint

class MockUserDefaults: UserDefaultsBehaviour {
    var data: [String: Any] = [:]

    func save(_ value: UserDefaultsBehaviourValue?, forKey key: String) {
        data[key] = value
    }

    func removeObject(forKey key: String) {
        data[key] = nil
    }

    func string(forKey key: String) -> String? {
        data[key] as? String
    }
}
