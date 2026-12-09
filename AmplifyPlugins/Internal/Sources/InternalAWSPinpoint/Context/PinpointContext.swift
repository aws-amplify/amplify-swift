//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSClientRuntime
import AWSPinpoint
import Foundation
@_spi(KeychainStore) import AWSPluginsCore
import SmithyIdentity

// MARK: - UserDefaultsBehaviour
protocol UserDefaultsBehaviour {
    func save(_ value: UserDefaultsBehaviourValue?, forKey key: String)
    func removeObject(forKey key: String)
    func string(forKey key: String) -> String?
}

protocol UserDefaultsBehaviourValue {}
extension String: UserDefaultsBehaviourValue {}

extension UserDefaults: UserDefaultsBehaviour {
    func save(_ value: UserDefaultsBehaviourValue?, forKey key: String) {
        set(value, forKey: key)
    }
}

// MARK: - FileManagerBehaviour
protocol FileManagerBehaviour {
    func removeItem(atPath path: String) throws
    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL]
    func fileExists(atPath path: String) -> Bool
    /// Removes a directory only if it's empty
    func removeEmptyDirectory(atPath path: String) throws
}

extension FileManager: FileManagerBehaviour, DefaultLogger {
    public static var log: Logger {
        Amplify.Logging.logger(forCategory: CategoryType.analytics.displayName, forNamespace: String(describing: self))
    }
    public var log: Logger {
        Self.log
    }

    func removeEmptyDirectory(atPath path: String) throws {
        guard rmdir(path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

// MARK: - PinpointContext
/// The configuration object containing the necessary and optional configurations required to use AWSPinpoint
struct PinpointContextConfiguration {
    /// The Pinpoint Application ID
    let appId: String
    /// The Pinpoint region
    let region: String
    /// Used to retrieve the proper AWSCredentials when creating the PinpointCLient
    let credentialIdentityResolver: any AWSCredentialIdentityResolver

    init(
        appId: String,
        region: String,
        credentialIdentityResolver: some AWSCredentialIdentityResolver
    ) {
        self.appId = appId
        self.region = region
        self.credentialIdentityResolver = credentialIdentityResolver
    }
}

/// An internal helper struct used to group all the storage dependencies that can be provided.
private struct PinpointContextStorage {
    let userDefaults: UserDefaultsBehaviour
    let keychainStore: KeychainStoreBehavior
    let fileManager: FileManagerBehaviour
    let temporaryDirectory: URL
}

/// Holds the escape hatch's Pinpoint client, keeps the device ID that the Auth plugin reads, and removes what the
/// endpoint, session and event clients left on the device before Amazon Pinpoint's end of support.
final class PinpointContext: AWSPinpointBehavior, Sendable {
    let pinpointClient: PinpointClientProtocol

    init(
        with configuration: PinpointContextConfiguration,
        userDefaults: UserDefaultsBehaviour = UserDefaults.standard,
        keychainStore: KeychainStoreBehavior = KeychainStore(service: PinpointContext.Constants.Keychain.service),
        fileManager: FileManagerBehaviour = FileManager.default,
        temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    ) throws {
        let storage = PinpointContextStorage(
            userDefaults: userDefaults,
            keychainStore: keychainStore,
            fileManager: fileManager,
            temporaryDirectory: temporaryDirectory
        )
        Self.retrieveUniqueId(applicationId: configuration.appId, storage: storage)
        Self.removeLegacyStores(applicationId: configuration.appId, storage: storage)

        self.pinpointClient = try PinpointClient(
            region: configuration.region,
            credentialIdentityResolver: configuration.credentialIdentityResolver
        )
    }

    private static func legacyPreferencesFilePath(
        applicationId: String,
        storage: PinpointContextStorage
    ) -> String? {
        let applicationSupportDirectoryUrls = storage.fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )
        let preferencesFileUrl = applicationSupportDirectoryUrls.first?
            .appendingPathComponent(Constants.Preferences.mobileAnalyticsRoot)
            .appendingPathComponent(applicationId)
            .appendingPathComponent(Constants.Preferences.fileName)

        return preferencesFileUrl?.path
    }

    private static func removeLegacyPreferencesFile(
        applicationId: String,
        storage: PinpointContextStorage
    ) {
        guard let preferencesPath = legacyPreferencesFilePath(
            applicationId: applicationId,
            storage: storage
        )
        else {
            return
        }

        do {
            try storage.fileManager.removeItem(atPath: preferencesPath)
        } catch {
            log.verbose("Cannot remove legacy preferences file")
        }
    }

    private static func legacyUniqueId(
        applicationId: String,
        storage: PinpointContextStorage
    ) -> String? {
        guard let preferencesPath = legacyPreferencesFilePath(
            applicationId: applicationId,
            storage: storage
        ),
              storage.fileManager.fileExists(atPath: preferencesPath),
              let preferencesJson = try? JSONSerialization.jsonObject(
                  with: Data(contentsOf: URL(fileURLWithPath: preferencesPath)),
                  options: .mutableContainers
              ) as? [String: String]
        else {
            return nil
        }

        return preferencesJson[Constants.Preferences.uniqueIdKey]
    }

    /**
     Attempts to retrieve a previously generated Device Unique ID.

     This value can be present in 3 places:
     1. In a preferences file stored in disk
     2. In UserDefauls
     3. In the Keychain

     1 and 2 are legacy storage options that are supportted for backwards compability, but once retrieved those values will be migrated to the Keychain.

     If no existing Device Unique ID is found, a new one will be generated and stored in the Keychain.

     The Auth plugin sends this ID as the analytics endpoint ID of its Cognito requests, so it is still kept.

     - Returns: A string representing the Device Unique ID
     */
    @discardableResult
    private static func retrieveUniqueId(
        applicationId: String,
        storage: PinpointContextStorage
    ) -> String {
        // 1. Look for the UniqueId in the Keychain
        if let deviceUniqueId = try? storage.keychainStore._getString(Constants.Keychain.uniqueIdKey) {
            return deviceUniqueId
        }

        // 2. Look for UniqueId in the legacy preferences file
        if let legacyUniqueId = legacyUniqueId(applicationId: applicationId, storage: storage) {
            do {
                // Attempt to migrate to Keychain
                try storage.keychainStore._set(legacyUniqueId, key: Constants.Keychain.uniqueIdKey)
                log.verbose("Migrated Legacy Pinpoint UniqueId to Keychain: \(legacyUniqueId)")

                // Delete the old file
                removeLegacyPreferencesFile(applicationId: applicationId, storage: storage)
            } catch {
                log.error("Failed to migrate UniqueId to Keychain from preferences file")
                log.verbose("Fallback: Migrate UniqueId to UserDefaults: \(legacyUniqueId)")

                // Attempt to migrate to UserDefaults
                storage.userDefaults.save(legacyUniqueId, forKey: Constants.Keychain.uniqueIdKey)

                // Delete the old file
                removeLegacyPreferencesFile(applicationId: applicationId, storage: storage)
            }

            return legacyUniqueId
        }

        // 3. Look for UniqueID in UserDefaults
        if let userDefaultsUniqueId = storage.userDefaults.string(forKey: Constants.Keychain.uniqueIdKey) {
            // Attempt to migrate to Keychain
            do {
                try storage.keychainStore._set(userDefaultsUniqueId, key: Constants.Keychain.uniqueIdKey)
                log.verbose("Migrated Pinpoint UniqueId from UserDefaults to Keychain: \(userDefaultsUniqueId)")

                // Delete the UserDefault entry
                storage.userDefaults.removeObject(forKey: Constants.Keychain.uniqueIdKey)
            } catch {
                log.error("Failed to migrate UniqueId from UserDefaults to Keychain")
            }

            return userDefaultsUniqueId
        }

        // 4. Create a new ID
        let newUniqueId = UUID().uuidString
        do {
            try storage.keychainStore._set(newUniqueId, key: Constants.Keychain.uniqueIdKey)
            log.verbose("Created new Pinpoint UniqueId and saved it to Keychain: \(newUniqueId)")
        } catch {
            log.error("Failed to save UniqueId in Keychain")
            log.verbose("Fallback: Created new Pinpoint UniqueId and saved it to UserDefaults: \(newUniqueId)")
            storage.userDefaults.save(newUniqueId, forKey: Constants.Keychain.uniqueIdKey)
        }

        return newUniqueId
    }

    /// Removes the endpoint data, the session and the queued events, which nothing reads anymore. Keeps the unique ID.
    private static func removeLegacyStores(
        applicationId: String,
        storage: PinpointContextStorage
    ) {
        // One account at a time: the same keychain service holds the unique ID
        for key in Constants.Keychain.legacyKeys {
            do {
                try storage.keychainStore._remove(key)
            } catch {
                log.verbose("Cannot remove \(key) from the keychain: \(error)")
            }
        }

        for key in Constants.Keychain.legacyKeys + [Constants.sessionKey] {
            storage.userDefaults.removeObject(forKey: key)
        }

        removeEventDatabase(applicationId: applicationId, storage: storage)
    }

    private static func removeEventDatabase(
        applicationId: String,
        storage: PinpointContextStorage
    ) {
        // The app ID names the database file, so anything but a plain file name would name another path
        guard !applicationId.isEmpty, !applicationId.contains("/"), applicationId != ".", applicationId != ".." else {
            return
        }

        let directory = storage.temporaryDirectory.appendingPathComponent(Constants.eventDatabaseDirectory)
        for suffix in Constants.eventDatabaseFileSuffixes {
            let path = directory.appendingPathComponent(applicationId + suffix).path
            guard storage.fileManager.fileExists(atPath: path) else {
                continue
            }

            do {
                try storage.fileManager.removeItem(atPath: path)
            } catch {
                log.verbose("Cannot remove the event database file \(path): \(error)")
            }
        }

        // Only once it's empty: other apps can share the temporary directory on macOS
        try? storage.fileManager.removeEmptyDirectory(atPath: directory.path)
    }
}

// MARK: - DefaultLogger
extension PinpointContext: DefaultLogger {
    static var log: Logger {
        Amplify.Logging.logger(forCategory: CategoryType.analytics.displayName, forNamespace: String(describing: self))
    }
    var log: Logger {
        Self.log
    }
}

extension PinpointContext {
    enum Constants {
        /// The UserDefaults key of the session
        static let sessionKey = "com.amazonaws.AWSPinpointSessionKey"
        /// Where the queued events were stored, under the temporary directory
        static let eventDatabaseDirectory = "com/amazonaws/AWSPinpointRecorder"
        /// The database and its rollback journal, the only files SQLite created for it
        static let eventDatabaseFileSuffixes = ["", "-journal"]

        enum Preferences {
            static let mobileAnalyticsRoot = "com.amazonaws.MobileAnalytics"
            static let fileName = "preferences"
            static let uniqueIdKey = "UniqueId"
        }

        enum Keychain {
            static let service = "com.amazonaws.AWSPinpointContext"
            static let uniqueIdKey = "com.amazonaws.AWSPinpointContextKeychainUniqueIdKey"
            /// The endpoint profile and APNs token, and the endpoint attributes and metrics that releases before 2.5.0
            /// kept. Older versions also kept copies in UserDefaults under the same keys.
            static let legacyKeys = [
                "AWSPinpointEndpointProfileKey",
                "com.amazonaws.AWSDeviceTokenKey",
                "AWSPinpointEndpointAttributesKey",
                "AWSPinpointEndpointMetricsKey"
            ]
        }
    }
}
