//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSPinpoint
import UserNotifications
import XCTest
@testable import AWSPinpointPushNotificationsPlugin
@_spi(InternalAWSPinpoint) @testable import InternalAWSPinpoint

// `@unchecked Sendable`: `XCTestCase` is not `Sendable`, but the test body is captured by the
// `@Sendable` closures the API now takes. XCTest runs one test at a time.
class AWSPinpointPushNotificationsPluginClientBehaviourTests: AWSPinpointPushNotificationsPluginTestBase, @unchecked Sendable {
    private let openedDeeplinks = AtomicValue<[URL]>(initialValue: [])

    override func setUp() async throws {
        try await super.setUp()
        plugin.configure(
            pinpoint: mockPinpoint,
            remoteNotificationsHelper: mockRemoteNotifications
        )
        plugin.openDeeplink = { [openedDeeplinks] url in
            openedDeeplinks.append(url)
        }
    }

    // MARK: - Identify User tests

    /// Test that identifyUser fails with the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - identifyUser is called without a profile
    /// - Then:
    ///    - It throws the end-of-support service error for identifying users
    ///
    func testIdentifyUser_shouldThrowEndOfSupport() async {
        await assertEndOfSupport("Identifying users") {
            try await self.plugin.identifyUser(userId: "userId", userProfile: nil)
        }
    }

    /// Test that identifyUser with a profile fails with the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - identifyUser is called with a `PinpointUserProfile`
    /// - Then:
    ///    - It throws the end-of-support service error for identifying users
    ///
    func testIdentifyUser_withProfile_shouldThrowEndOfSupport() async {
        let profile = PinpointUserProfile(name: "name", email: "email", optedOutOfMessages: true)

        await assertEndOfSupport("Identifying users") {
            try await self.plugin.identifyUser(userId: "userId", userProfile: profile)
        }
    }

    // MARK: - Register Device tests

    /// Test that registerDevice fails with the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - registerDevice is called
    /// - Then:
    ///    - It throws the end-of-support service error for registering devices
    ///
    func testRegisterDevice_shouldThrowEndOfSupport() async {
        await assertEndOfSupport("Registering devices with Amazon Pinpoint") {
            try await self.plugin.registerDevice(apnsToken: Data([0x01, 0x02]))
        }
    }

    // MARK: - Record Notification received tests

    /// Test that recordNotificationReceived fails with the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationReceived is called with a Pinpoint payload
    /// - Then:
    ///    - It throws the end-of-support service error for recording notification events
    ///
    func testRecordNotificationReceived_shouldThrowEndOfSupport() async {
        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationReceived(self.createUserInfo(source: "campaign"))
        }
    }

    /// Test that recordNotificationReceived fails with the end of support for any payload
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationReceived is called with a payload that isn't from Pinpoint
    /// - Then:
    ///    - It throws the end-of-support service error for recording notification events
    ///
    func testRecordNotificationReceived_withoutPinpointPayload_shouldThrowEndOfSupport() async {
        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationReceived(["aps": ["alert": "message"]])
        }
    }

    // MARK: - Record Notification opened tests
#if !os(tvOS)
    /// Test that recordNotificationOpened opens the deep link and then fails with the end of support
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationOpened is called with a Pinpoint payload that has a deep link
    /// - Then:
    ///    - The deep link is opened, and it throws the end-of-support service error for recording notification events
    ///
    func testRecordNotificationOpened_withDeeplink_shouldOpenItAndThrowEndOfSupport() async {
        let response = createResponse(userInfo: createUserInfo(source: "campaign", deeplink: "myapp://screen"))

        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationOpened(response)
        }

        XCTAssertEqual(openedDeeplinks.get(), [URL(string: "myapp://screen")])
    }

    /// Test that recordNotificationOpened opens a journey's deep link
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationOpened is called with a journey payload that has a deep link
    /// - Then:
    ///    - The deep link is opened, and it throws the end-of-support service error
    ///
    func testRecordNotificationOpened_withJourneyDeeplink_shouldOpenIt() async {
        let response = createResponse(userInfo: createUserInfo(source: "journey", deeplink: "myapp://screen"))

        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationOpened(response)
        }

        XCTAssertEqual(openedDeeplinks.get(), [URL(string: "myapp://screen")])
    }

    /// Test that recordNotificationOpened without a deep link only fails
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationOpened is called with a Pinpoint payload without a deep link
    /// - Then:
    ///    - Nothing is opened, and it throws the end-of-support service error
    ///
    func testRecordNotificationOpened_withoutDeeplink_shouldThrowEndOfSupport() async {
        let response = createResponse(userInfo: createUserInfo(source: "campaign"))

        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationOpened(response)
        }

        XCTAssertTrue(openedDeeplinks.get().isEmpty)
    }

    /// Test that recordNotificationOpened ignores a deep link outside a Pinpoint campaign or journey
    ///
    /// - Given: A configured plugin
    /// - When:
    ///    - recordNotificationOpened is called with a deep link but no campaign or journey attributes
    /// - Then:
    ///    - Nothing is opened, as before, and it throws the end-of-support service error
    ///
    func testRecordNotificationOpened_withoutPinpointPayload_shouldNotOpenDeeplink() async {
        let response = createResponse(userInfo: createUserInfo(source: nil, deeplink: "myapp://screen"))

        await assertEndOfSupport("Recording notification events") {
            try await self.plugin.recordNotificationOpened(response)
        }

        XCTAssertTrue(openedDeeplinks.get().isEmpty)
    }
#endif

    // - MARK: Escape Hatch tests
    /// Given: A configured AWSPinpointPushNotificationsPlugin instance
    /// When: The getEscapeHatch API is invoked
    /// Then: The underlying PinpointClientProtocol instance is retrieved
    func testGetEscapeHatch_shouldReturnPinpointClient() {
        guard let escapeHatch = plugin.getEscapeHatch() as? PinpointClient else {
            XCTFail("Unable to retrieve PinpointClient")
            return
        }

        XCTAssertTrue(escapeHatch === (mockPinpoint.pinpointClient as? PinpointClient))
    }

    // MARK: - Helpers

    private func assertEndOfSupport(
        _ operation: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ call: () async throws -> Void
    ) async {
        do {
            try await call()
            XCTFail("Expected the end-of-support error", file: file, line: line)
        } catch let PushNotificationsError.service(description, recoverySuggestion, underlyingError) {
            XCTAssertEqual(description, PinpointEndOfSupport.unsupportedMessage(operation), file: file, line: line)
            XCTAssertEqual(
                recoverySuggestion,
                PinpointEndOfSupport.pushNotificationsRecoverySuggestion,
                file: file,
                line: line
            )
            XCTAssertNil(underlyingError, file: file, line: line)
        } catch {
            XCTFail("Expected the end-of-support service error, got \(error)", file: file, line: line)
        }
    }

    private func createUserInfo(source: String?, deeplink: String? = nil) -> Notifications.Push.UserInfo {
        var pinpoint: [String: Any] = [:]
        if let source {
            pinpoint[source] = ["campaign_id": "_DIRECT"]
        }
        if let deeplink {
            pinpoint["deeplink"] = deeplink
        }
        return ["data": ["pinpoint": pinpoint]]
    }

#if !os(tvOS)
    private func createResponse(userInfo: Notifications.Push.UserInfo) -> UNNotificationResponse {
        let archiver = MockedKeyedArchiver(requiringSecureCoding: false)
        archiver.userInfo = userInfo
        return UNNotificationResponse(coder: archiver)!
    }

    private class MockedKeyedArchiver: NSKeyedArchiver {
        var userInfo: Notifications.Push.UserInfo = [:]

        override func decodeObject(forKey key: String) -> Any {
            switch key {
            case "notification":
                return UNNotification(coder: self) as Any
            case "request":
                return UNNotificationRequest(
                    identifier: "identifier",
                    content: UNNotificationContent(coder: self)!,
                    trigger: nil
                )
            case "userInfo":
                return userInfo
            default:
                return ""
            }
        }

        override func decodeInt64(forKey _: String) -> Int64 { 0 }
        override func decodeBool(forKey _: String) -> Bool { true }
        override func containsValue(forKey _: String) -> Bool { false }
        override func decodeFloat(forKey _: String) -> Float { 0.0 }
    }
#endif
}
