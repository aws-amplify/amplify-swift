//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The configuration of a scope's session, checked without making one: a background session can't run in a test.
final class TransferSessionConfigurationTests: XCTestCase {

    /// A background session runs on the scope's identifier, with every transfer session's settings.
    ///
    /// - Given: `my-photos` in `us-east-1`, whose hash is the golden one of `TransferScopeNamesTests`
    /// - When:
    ///    - its background configuration is made, as on iOS, tvOS and watchOS
    /// - Then:
    ///    - its identifier is `com.amazonaws.amplify.storage.7854079d79d63ca3`, which `isBackgroundSessionIdentifier`
    ///      recognizes; it has no cache, allows cellular access, has no shared container, keeps the system's 7-day
    ///      resource timeout and sends the transfer user agent
    ///
    func testABackgroundSessionRunsOnTheScopesIdentifier() {
        let configuration = TransferSessionConfiguration.make(for: .photos, background: true)

        XCTAssertEqual(configuration.identifier, "com.amazonaws.amplify.storage.7854079d79d63ca3")
        XCTAssertTrue(AmplifyS3Client.isBackgroundSessionIdentifier(configuration.identifier ?? ""))
        assertTransferSettings(configuration)
    }

    /// A default session has the same settings, and no identifier.
    ///
    /// - Given: `my-photos` in `us-east-1`
    /// - When:
    ///    - its default configuration is made, as on macOS and visionOS
    /// - Then:
    ///    - it has no identifier, and every transfer session's settings; it is not an ephemeral one, which keeps its
    ///      cookies apart
    ///
    func testADefaultSessionHasTheSameSettings() {
        let configuration = TransferSessionConfiguration.make(for: .photos, background: false)

        XCTAssertNil(configuration.identifier)
        assertTransferSettings(configuration)
    }

    /// The live transport gives the platform the tests run on its kind of session; the other platforms' kinds are the
    /// compile-time branches this test and the configuration share.
    ///
    /// - Given: the platform the tests run on
    /// - When:
    ///    - the live dependencies' transport makes its configuration of `my-photos` in `us-east-1`, which opens no
    ///      session
    /// - Then:
    ///    - on macOS and visionOS it is a default session's; on iOS, tvOS and watchOS a background session's, on the
    ///      scope's identifier; either way with every transfer session's settings
    ///
    func testThisPlatformGetsItsKindOfSession() throws {
        let transport = try XCTUnwrap(ClientDependencies.live.transport as? LiveTransport)
        let configuration = transport.makeConfiguration(.photos)

        #if os(macOS) || os(visionOS)
        XCTAssertFalse(TransferSessionConfiguration.usesBackgroundSession)
        XCTAssertNil(configuration.identifier)
        #else
        XCTAssertTrue(TransferSessionConfiguration.usesBackgroundSession)
        XCTAssertEqual(configuration.identifier, "com.amazonaws.amplify.storage.7854079d79d63ca3")
        #endif
        assertTransferSettings(configuration)
    }

    /// The transfer user agent carries Amplify's tokens once each, then V2's OS token; a part adds V2's UploadPart
    /// token.
    ///
    /// - Given: the platform the tests run on
    /// - When:
    ///    - the user agent of a single-request transfer and of a multipart upload's part is read
    /// - Then:
    ///    - the first is `lib/amplify-swift#<version> md/amplify-s3#<version> os/<platform>#<OS version>`, with the
    ///      client's token as the client's SDK requests send it, and Mac Catalyst named `macOS`, since its version is
    ///      the Mac's; the part's adds ` MultiPart/UploadPart`
    ///
    func testTheUserAgentCarriesAmplifysTokensOnce() {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion == 0 ? "" : ".\(version.patchVersion)")
        #if targetEnvironment(macCatalyst)
        let system = "os/macOS#\(release)"
        #elseif os(iOS)
        let system = "os/iOS#\(release)"
        #elseif os(tvOS)
        let system = "os/tvOS#\(release)"
        #elseif os(watchOS)
        let system = "os/watchOS#\(release)"
        #elseif os(visionOS)
        let system = "os/visionOS#\(release)"
        #else
        let system = "os/macOS#\(release)"
        #endif

        let single = TransferUserAgent.value(for: TaskTag(transfer: .new(), part: 0, attempt: 1))
        let part = TransferUserAgent.value(for: TaskTag(transfer: .new(), part: 1, attempt: 2))

        XCTAssertEqual(single.split(separator: " ").map(String.init), [AmplifyUserAgent.library, AmplifyUserAgent.client, system])
        XCTAssertEqual(single, TransferUserAgent.value)
        XCTAssertEqual(part, "\(TransferUserAgent.value) MultiPart/UploadPart")
    }

    /// Checks the settings every transfer session has, and that it is not an ephemeral session, whose cookie storage is
    /// its own: a default or background one shares the app's.
    private func assertTransferSettings(_ configuration: URLSessionConfiguration, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(configuration.httpCookieStorage === HTTPCookieStorage.shared, "an ephemeral session", file: file, line: line)
        XCTAssertNil(configuration.urlCache, file: file, line: line)
        XCTAssertTrue(configuration.allowsCellularAccess, file: file, line: line)
        XCTAssertNil(configuration.sharedContainerIdentifier, file: file, line: line)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 604_800, file: file, line: line)
        XCTAssertEqual(
            configuration.httpAdditionalHeaders as? [String: String],
            ["User-Agent": TransferUserAgent.value],
            file: file,
            line: line
        )
    }
}
