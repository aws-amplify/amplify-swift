//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

/// The README's install snippet against the release lane, which sets the snippet's version at each release and only
/// logs when it can't: a unit test, run with the client's unit tests in CI, so a snippet the lane can't set fails here.
final class InstallSnippetTests: XCTestCase {

    /// `AmplifyClients/AmplifyS3Client`, from this file's path.
    private static let client = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The repository's root.
    private static let root = client.deletingLastPathComponent().deletingLastPathComponent()

    /// The release lane can set the version in the README's install snippet.
    ///
    /// - Given: the client's README and `fastlane/Fastfile`
    /// - When:
    ///    - the README is searched for the snippet that the release lane rewrites
    /// - Then:
    ///    - it has exactly one, and the lane's list of READMEs names this one
    ///
    func testTheReleaseLaneCanSetTheInstallSnippetsVersion() throws {
        let readme = try String(contentsOf: Self.client.appendingPathComponent("README.md"), encoding: .utf8)
        // The lane's pattern, `(aws-amplify\/amplify-swift", exact: ")[^"\n]*`, up to the version's closing quote.
        let snippet = try NSRegularExpression(pattern: #"aws-amplify/amplify-swift", exact: "[^"\n]*""#)
        let matches = snippet.numberOfMatches(in: readme, range: NSRange(readme.startIndex..., in: readme))
        XCTAssertEqual(matches, 1, "the release lane sets the version of exactly one install snippet")
        let fastfile = try String(contentsOf: Self.root.appendingPathComponent("fastlane/Fastfile"), encoding: .utf8)
        XCTAssertTrue(
            fastfile.contains(#""AmplifyClients/AmplifyS3Client/README.md""#),
            "the release lane's list of READMEs doesn't name this one"
        )
    }
}
