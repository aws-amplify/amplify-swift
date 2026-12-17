//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferStoreLocationTests: XCTestCase {

    private let applicationSupport = URL(fileURLWithPath: "/Users/tester/Library/Application Support", isDirectory: true)
    private let caches = URL(fileURLWithPath: "/Users/tester/Library/Caches", isDirectory: true)

    /// A scope's store and lock file are in the base directory, named after the scope's hash.
    ///
    /// - Given: a base directory
    /// - When:
    ///    - the `my-photos` scope's location is made
    /// - Then:
    ///    - the store is `<base>/awss3transfer_7854079d79d63ca3.db` and its lock file has `.lock` appended
    ///
    func testTheStoreAndItsLockAreInTheBaseDirectory() {
        let base = URL(fileURLWithPath: "/tmp/stores", isDirectory: true)
        let location = TransferStoreLocation(scope: .photos, baseDirectory: base)
        XCTAssertEqual(location.directory, base)
        XCTAssertEqual(location.storeFile.path, "/tmp/stores/awss3transfer_7854079d79d63ca3.db")
        XCTAssertEqual(location.lockFile.path, "/tmp/stores/awss3transfer_7854079d79d63ca3.db.lock")
    }

    /// A location made from a scope's hash, as a background session's identifier carries it, is the scope's.
    ///
    /// - Given: a base directory and the hash of the `my-photos` scope
    /// - When:
    ///    - a location is made from the hash
    /// - Then:
    ///    - it is the scope's location: the same directory, store and lock file
    ///
    func testALocationFromAScopesHashIsTheScopes() throws {
        let base = URL(fileURLWithPath: "/tmp/stores", isDirectory: true)
        let hash16 = try XCTUnwrap(TransferScope.Hash16(utf8: "7854079d79d63ca3".utf8))
        let location = TransferStoreLocation(hash16: hash16, baseDirectory: base)
        XCTAssertEqual(location, TransferStoreLocation(scope: .photos, baseDirectory: base))
        XCTAssertEqual(location.storeFile.lastPathComponent, TransferScope.photos.storeFileName)
    }

    /// On iOS, watchOS and visionOS, the default base directory is `amplify-s3` in Application Support.
    ///
    /// - Given: an Application Support directory, a Caches directory, a bundle identifier and an executable name
    /// - When:
    ///    - the default base directory is made for the layout of platforms other than a Mac and tvOS
    /// - Then:
    ///    - it is `<Application Support>/amplify-s3/`, whatever the bundle identifier
    ///
    func testTheDefaultBaseDirectoryIsInApplicationSupport() {
        let directory = TransferStoreLocation.defaultBaseDirectory(
            applicationSupport: applicationSupport,
            caches: caches,
            bundleIdentifier: "com.example.photos",
            executableName: "Photos",
            layout: .other
        )
        XCTAssertEqual(directory.path, "/Users/tester/Library/Application Support/amplify-s3")
        XCTAssertTrue(directory.hasDirectoryPath)
    }

    /// On tvOS, the default base directory is `amplify-s3` in Caches, since tvOS keeps only purgeable local data.
    ///
    /// - Given: an Application Support directory, a Caches directory, a bundle identifier and an executable name
    /// - When:
    ///    - the default base directory is made for tvOS's layout
    /// - Then:
    ///    - it is `<Caches>/amplify-s3/`, with no folder for the app, since a tvOS app is always sandboxed
    ///
    func testOnTVTheDefaultBaseDirectoryIsInCaches() {
        let directory = TransferStoreLocation.defaultBaseDirectory(
            applicationSupport: applicationSupport,
            caches: caches,
            bundleIdentifier: "com.example.photos",
            executableName: "Photos",
            layout: .tvOS
        )
        XCTAssertEqual(directory.path, "/Users/tester/Library/Caches/amplify-s3")
        XCTAssertTrue(directory.hasDirectoryPath)
    }

    /// On a Mac, the default base directory is the app's own, since unsandboxed apps share Application Support.
    ///
    /// - Given: an Application Support directory
    /// - When:
    ///    - the default base directory is made on a Mac with a bundle identifier, with none, and with an empty one
    /// - Then:
    ///    - it is `<Application Support>/<bundle identifier>/amplify-s3/`, or the executable name's folder without one
    ///
    func testOnAMacTheDefaultBaseDirectoryIsTheApps() {
        func directory(bundleIdentifier: String?) -> String {
            TransferStoreLocation.defaultBaseDirectory(
                applicationSupport: applicationSupport,
                caches: caches,
                bundleIdentifier: bundleIdentifier,
                executableName: "photo-sync",
                layout: .mac
            ).path
        }
        XCTAssertEqual(
            directory(bundleIdentifier: "com.example.photos"),
            "/Users/tester/Library/Application Support/com.example.photos/amplify-s3"
        )
        XCTAssertEqual(directory(bundleIdentifier: nil), "/Users/tester/Library/Application Support/photo-sync/amplify-s3")
        XCTAssertEqual(directory(bundleIdentifier: ""), "/Users/tester/Library/Application Support/photo-sync/amplify-s3")
    }

    /// The live default follows this platform's layout, in this process's Application Support, or Caches on tvOS.
    ///
    /// - Given: this process
    /// - When:
    ///    - the live default base directory is read
    /// - Then:
    ///    - it is the layout for this platform, from the process's Application Support or Caches, bundle identifier and
    ///      name
    ///
    func testTheLiveDefaultFollowsThisPlatform() throws {
        let applicationSupport = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        )
        #if os(macOS) || targetEnvironment(macCatalyst)
        let name = Bundle.main.bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? ProcessInfo.processInfo.processName
        let expected = applicationSupport.appendingPathComponent(name).appendingPathComponent("amplify-s3")
        XCTAssertEqual(TransferStoreLocation.layout, .mac)
        #elseif os(tvOS)
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let expected = caches.appendingPathComponent("amplify-s3")
        XCTAssertEqual(TransferStoreLocation.layout, .tvOS)
        #else
        let expected = applicationSupport.appendingPathComponent("amplify-s3")
        XCTAssertEqual(TransferStoreLocation.layout, .other)
        #endif
        XCTAssertEqual(TransferStoreLocation.defaultBaseDirectory.path, expected.path)
    }
}
