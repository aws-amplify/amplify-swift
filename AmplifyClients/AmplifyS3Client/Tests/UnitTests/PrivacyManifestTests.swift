//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

/// The privacy manifest against the sources: a unit test, run with the client's unit tests in CI, so that a
/// required-reason API the sources call and the manifest doesn't declare fails here, not in App Store Connect.
final class PrivacyManifestTests: XCTestCase {

    /// `AmplifyClients/AmplifyS3Client`, from this file's path.
    private static let client = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Apple's required-reason API categories: a pattern for the APIs of each, and the reasons the client calls them
    /// for, empty for a category it has no reason for yet.
    private static let categories: [(name: String, pattern: String, reasons: [String])] = [
        (
            "NSPrivacyAccessedAPICategoryFileTimestamp",
            #"\b[fl]?stat(at)?\(|getattrlist|creationDate|contentModificationDate"#,
            // Files in the app's container, and files the user granted access to: an upload's file is either.
            ["C617.1", "3B52.1"]
        ),
        (
            "NSPrivacyAccessedAPICategorySystemBootTime",
            #"systemUptime|mach_absolute_time|uptimeNanoseconds"#,
            // Time between events in the app: the transfer clock.
            ["35F9.1"]
        ),
        (
            "NSPrivacyAccessedAPICategoryDiskSpace",
            #"volume(Available|Total)Capacity|systemFreeSize|systemSize|\bf?statv?fs\("#,
            // Whether there is room to write a file: the check before `uploadData` writes its copy.
            ["E174.1"]
        ),
        ("NSPrivacyAccessedAPICategoryUserDefaults", #"UserDefaults"#, []),
        ("NSPrivacyAccessedAPICategoryActiveKeyboards", #"activeInputModes"#, []),
    ]

    /// The manifest declares exactly the required-reason API categories the sources call, each with its reasons.
    ///
    /// - Given: the client's Swift sources and `Sources/Resources/PrivacyInfo.xcprivacy`
    /// - When:
    ///    - each category's APIs are searched for in the sources, comments included
    /// - Then:
    ///    - `NSPrivacyAccessedAPITypes` declares each category found, with the reasons listed here, and no other
    ///
    func testTheManifestDeclaresEveryRequiredReasonAPITheSourcesCall() throws {
        let sources = try Self.sources()
        var called: [String: [String]] = [:]
        for category in Self.categories {
            let pattern = try NSRegularExpression(pattern: category.pattern)
            if pattern.firstMatch(in: sources, range: NSRange(sources.startIndex..., in: sources)) != nil {
                called[category.name] = category.reasons
            }
        }
        XCTAssertFalse(sources.isEmpty, "no source was found")
        XCTAssertEqual(
            try Self.declaredReasons(),
            called,
            "declare each required-reason API category the sources call, with its reasons, and only those"
        )
    }

    /// Every Swift source of the client, one after another.
    private static func sources() throws -> String {
        let directory = client.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    /// The manifest's `NSPrivacyAccessedAPITypes`, as each category's reasons.
    private static func declaredReasons() throws -> [String: [String]] {
        let data = try Data(contentsOf: client.appendingPathComponent("Sources/Resources/PrivacyInfo.xcprivacy"))
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let types = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var declared: [String: [String]] = [:]
        for type in types {
            let name = try XCTUnwrap(type["NSPrivacyAccessedAPIType"] as? String)
            declared[name] = try XCTUnwrap(type["NSPrivacyAccessedAPITypeReasons"] as? [String])
        }
        return declared
    }
}
