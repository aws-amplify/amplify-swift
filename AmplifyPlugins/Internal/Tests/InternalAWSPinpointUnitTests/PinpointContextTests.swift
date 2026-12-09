//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSPinpoint
import AWSPluginsCore
import XCTest
@testable import AmplifyTestCommon
@testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class PinpointContextTests: XCTestCase, @unchecked Sendable {
    private let appId = "testAppId"
    // The keys earlier releases wrote, spelled out so that a changed constant fails these tests
    private let uniqueIdKey = "com.amazonaws.AWSPinpointContextKeychainUniqueIdKey"
    private let endpointProfileKey = "AWSPinpointEndpointProfileKey"
    private let deviceTokenKey = "com.amazonaws.AWSDeviceTokenKey"
    private let endpointAttributesKey = "AWSPinpointEndpointAttributesKey"
    private let endpointMetricsKey = "AWSPinpointEndpointMetricsKey"
    private let sessionKey = "com.amazonaws.AWSPinpointSessionKey"

    private var keychain: MockKeychainStore!
    private var userDefaults: MockUserDefaults!
    private var fileManager: MockFileManager!
    private var rootDirectory: URL!

    private var temporaryDirectory: URL {
        rootDirectory.appendingPathComponent("tmp")
    }

    private var eventDatabaseDirectory: URL {
        temporaryDirectory.appendingPathComponent("com/amazonaws/AWSPinpointRecorder")
    }

    override func setUpWithError() throws {
        rootDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        keychain = MockKeychainStore()
        userDefaults = MockUserDefaults()
        fileManager = MockFileManager(
            applicationSupportDirectory: rootDirectory.appendingPathComponent("ApplicationSupport")
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    // MARK: - Unique ID

    /// Test that a unique ID in the keychain is kept
    ///
    /// - Given: A unique ID in the keychain
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The keychain still has that ID, and no new ID is written
    ///
    func testInit_withUniqueIdInKeychain_shouldKeepIt() throws {
        keychain.stringValues[uniqueIdKey] = "keychainId"

        _ = try createContext()

        XCTAssertEqual(keychain.stringValues[uniqueIdKey], "keychainId")
        XCTAssertEqual(keychain.saveStringCount, 0)
    }

    /// Test that a unique ID in the legacy preferences file moves to the keychain
    ///
    /// - Given: A unique ID only in the legacy preferences file
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The keychain has that ID, and the file is removed
    ///
    func testInit_withUniqueIdInLegacyPreferencesFile_shouldMoveItToKeychain() throws {
        let preferencesFile = fileManager.applicationSupportDirectory
            .appendingPathComponent("com.amazonaws.MobileAnalytics")
            .appendingPathComponent(appId)
            .appendingPathComponent("preferences")
        try createFile(at: preferencesFile, contents: JSONSerialization.data(withJSONObject: ["UniqueId": "legacyId"]))

        _ = try createContext()

        XCTAssertEqual(keychain.stringValues[uniqueIdKey], "legacyId")
        XCTAssertFalse(FileManager.default.fileExists(atPath: preferencesFile.path))
    }

    /// Test that a unique ID in UserDefaults moves to the keychain
    ///
    /// - Given: A unique ID only in UserDefaults
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The keychain has that ID, and UserDefaults no longer does
    ///
    func testInit_withUniqueIdInUserDefaults_shouldMoveItToKeychain() throws {
        userDefaults.data[uniqueIdKey] = "userDefaultsId"

        _ = try createContext()

        XCTAssertEqual(keychain.stringValues[uniqueIdKey], "userDefaultsId")
        XCTAssertNil(userDefaults.data[uniqueIdKey])
    }

    /// Test that a unique ID is created when none exists
    ///
    /// - Given: No unique ID anywhere
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The keychain has a new UUID
    ///
    func testInit_withoutUniqueId_shouldCreateOneInKeychain() throws {
        _ = try createContext()

        let uniqueId = try XCTUnwrap(keychain.stringValues[uniqueIdKey])
        XCTAssertNotNil(UUID(uuidString: uniqueId))
    }

    /// Test that a new unique ID falls back to UserDefaults when the keychain can't be written
    ///
    /// - Given: No unique ID anywhere, and a keychain that fails to save
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - UserDefaults has a new UUID
    ///
    func testInit_withoutUniqueIdAndFailingKeychain_shouldSaveIdInUserDefaults() throws {
        keychain.setError = KeychainStoreError.unknown("Keychain unavailable")

        _ = try createContext()

        let uniqueId = try XCTUnwrap(userDefaults.data[uniqueIdKey] as? String)
        XCTAssertNotNil(UUID(uuidString: uniqueId))
    }

    // MARK: - Legacy stores

    /// Test that the endpoint data is removed from the keychain
    ///
    /// - Given: A keychain with the unique ID, the endpoint profile, the device token, the endpoint attributes and
    ///   metrics that releases before 2.5.0 kept, and an unrelated item
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - Only the unique ID and the unrelated item remain
    ///
    func testInit_shouldRemoveEndpointDataFromKeychain() throws {
        keychain.stringValues[uniqueIdKey] = "keychainId"
        keychain.stringValues["unrelatedAccount"] = "unrelatedValue"
        keychain.dataValues[endpointProfileKey] = Data([1])
        keychain.dataValues[deviceTokenKey] = Data([2])
        keychain.dataValues[endpointAttributesKey] = Data([3])
        keychain.dataValues[endpointMetricsKey] = Data([4])

        _ = try createContext()

        XCTAssertTrue(keychain.dataValues.isEmpty)
        XCTAssertEqual(keychain.stringValues, [uniqueIdKey: "keychainId", "unrelatedAccount": "unrelatedValue"])
    }

    /// Test that the session and the endpoint data are removed from UserDefaults
    ///
    /// - Given: UserDefaults with the session, the endpoint profile, the device token, the endpoint attributes and
    ///   metrics, and an unrelated value
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - Only the unrelated value remains
    ///
    func testInit_shouldRemoveSessionAndEndpointDataFromUserDefaults() throws {
        keychain.stringValues[uniqueIdKey] = "keychainId"
        userDefaults.data = [
            sessionKey: Data([1]),
            endpointProfileKey: Data([2]),
            deviceTokenKey: Data([3]),
            endpointAttributesKey: Data([4]),
            endpointMetricsKey: Data([5]),
            "unrelatedKey": "unrelatedValue"
        ]

        _ = try createContext()

        XCTAssertEqual(Array(userDefaults.data.keys), ["unrelatedKey"])
    }

    /// Test that the event database is removed with its directory
    ///
    /// - Given: The app's event database and its journal
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - Both files and the now empty `AWSPinpointRecorder` directory are gone, and its parent remains
    ///
    func testInit_shouldRemoveEventDatabaseAndItsDirectory() throws {
        try createFile(at: eventDatabaseDirectory.appendingPathComponent(appId))
        try createFile(at: eventDatabaseDirectory.appendingPathComponent("\(appId)-journal"))

        _ = try createContext()

        XCTAssertFalse(FileManager.default.fileExists(atPath: eventDatabaseDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventDatabaseDirectory.deletingLastPathComponent().path))
    }

    /// Test that another app's event database is kept
    ///
    /// - Given: The app's event database and one named after another app id
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - Only the app's own database is removed
    ///
    func testInit_shouldKeepEventDatabaseOfAnotherAppId() throws {
        let ownDatabase = eventDatabaseDirectory.appendingPathComponent(appId)
        let otherDatabase = eventDatabaseDirectory.appendingPathComponent("otherAppId")
        try createFile(at: ownDatabase)
        try createFile(at: otherDatabase)

        _ = try createContext()

        XCTAssertFalse(FileManager.default.fileExists(atPath: ownDatabase.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherDatabase.path))
    }

    /// Test that an app ID that isn't a plain file name removes nothing from the event database directory
    ///
    /// - Given: Another app's event database, and an empty app ID
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The other database and the directory remain
    ///
    func testInit_withEmptyAppId_shouldKeepEventDatabaseDirectory() throws {
        let otherDatabase = eventDatabaseDirectory.appendingPathComponent("otherAppId")
        try createFile(at: otherDatabase)

        _ = try createContext(appId: "")

        XCTAssertTrue(FileManager.default.fileExists(atPath: otherDatabase.path))
        XCTAssertTrue(fileManager.removedPaths.isEmpty)
        XCTAssertTrue(fileManager.removedDirectories.isEmpty)
    }

    /// Test that nothing is removed when no event database exists
    ///
    /// - Given: No event database directory
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - No file removal is attempted
    ///
    func testInit_withoutEventDatabase_shouldNotRemoveFiles() throws {
        _ = try createContext()

        XCTAssertTrue(fileManager.removedPaths.isEmpty)
    }

    /// Test that failing to clean the keychain doesn't stop the other cleanup or the context
    ///
    /// - Given: A keychain that fails to remove items, a session in UserDefaults and an event database
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The context is created, both keychain removals were attempted, and the session and database are gone
    ///
    func testInit_whenKeychainRemovalFails_shouldStillCleanOtherStores() throws {
        keychain.stringValues[uniqueIdKey] = "keychainId"
        keychain.removeError = KeychainStoreError.unknown("Keychain unavailable")
        userDefaults.data[sessionKey] = Data([1])
        let database = eventDatabaseDirectory.appendingPathComponent(appId)
        try createFile(at: database)

        XCTAssertNoThrow(try createContext())

        XCTAssertEqual(
            keychain.removedKeys,
            [endpointProfileKey, deviceTokenKey, endpointAttributesKey, endpointMetricsKey]
        )
        XCTAssertNil(userDefaults.data[sessionKey])
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
    }

    /// Test that failing to remove the event database doesn't stop the context
    ///
    /// - Given: An event database that can't be removed
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - The context is created
    ///
    func testInit_whenDatabaseRemovalFails_shouldStillCreateContext() throws {
        try createFile(at: eventDatabaseDirectory.appendingPathComponent(appId))
        fileManager.removeItemError = CocoaError(.fileWriteNoPermission)

        XCTAssertNoThrow(try createContext())
    }

    // MARK: - Client

    /// Test that the context creates the Pinpoint client for the escape hatch
    ///
    /// - Given: A configuration
    /// - When:
    ///    - A context is created
    /// - Then:
    ///    - Its client is a `PinpointClient`
    ///
    func testInit_shouldCreatePinpointClient() throws {
        let context = try createContext()

        XCTAssertTrue(context.pinpointClient is PinpointClient)
    }

    // MARK: - Helpers

    private func createContext(appId: String? = nil) throws -> PinpointContext {
        try PinpointContext(
            with: PinpointContextConfiguration(
                appId: appId ?? self.appId,
                region: "us-east-1",
                credentialIdentityResolver: MockCredentialsProvider()
            ),
            userDefaults: userDefaults,
            keychainStore: keychain,
            fileManager: fileManager,
            temporaryDirectory: temporaryDirectory
        )
    }

    private func createFile(at url: URL, contents: Data = Data()) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: url)
    }
}
