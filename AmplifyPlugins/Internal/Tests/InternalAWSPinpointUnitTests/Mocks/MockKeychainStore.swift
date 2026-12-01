//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPluginsCore
import Foundation

// `@unchecked Sendable`: the protocol it conforms to now requires `Sendable`. Test double driven
// by a single test at a time.
class MockKeychainStore: KeychainStoreBehavior, @unchecked Sendable {
    var stringValues: [String: String] = [:]
    var dataValues: [String: Data] = [:]

    /// Thrown by every `_set` call when set
    var setError: Error?
    /// Thrown by every `_remove` call when set
    var removeError: Error?

    var saveStringCount = 0
    var removedKeys: [String] = []

    func _getString(_ key: String) throws -> String {
        guard let value = stringValues[key] else {
            throw KeychainStoreError.itemNotFound
        }
        return value
    }

    func _getData(_ key: String) throws -> Data {
        guard let data = dataValues[key] else {
            throw KeychainStoreError.itemNotFound
        }
        return data
    }

    func _set(_ value: String, key: String) throws {
        if let setError {
            throw setError
        }
        saveStringCount += 1
        stringValues[key] = value
    }

    func _set(_ value: Data, key: String) throws {
        if let setError {
            throw setError
        }
        dataValues[key] = value
    }

    func _remove(_ key: String) throws {
        removedKeys.append(key)
        if let removeError {
            throw removeError
        }
        stringValues.removeValue(forKey: key)
        dataValues.removeValue(forKey: key)
    }

    func _removeAll() throws {
        stringValues.removeAll()
        dataValues.removeAll()
    }

    func _hasItems() throws -> Bool {
        return !stringValues.isEmpty || !dataValues.isEmpty
    }
}
