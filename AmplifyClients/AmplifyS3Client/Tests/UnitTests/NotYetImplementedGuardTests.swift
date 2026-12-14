//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

/// The release guard for not-yet-implemented stubs: it scans the sources, so that no stub can come back through a call,
/// the `notYetImplemented` helper or a hand-written "not implemented yet" message.
final class NotYetImplementedGuardTests: XCTestCase {

    /// `AmplifyClients/AmplifyS3Client/Sources`, from this file's path.
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources")

    /// Every Swift file in the client's sources, by its path under `Sources`, with its text.
    private static func sourceFiles() throws -> [(path: String, text: String)] {
        var files: [(path: String, text: String)] = []
        let enumerator = FileManager.default.enumerator(atPath: sources.path)
        while let path = enumerator?.nextObject() as? String {
            guard path.hasSuffix(".swift") else {
                continue
            }
            try files.append((path, String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// No API is a stub any more.
    ///
    /// - Given: the client's sources, which the scan reaches
    /// - When:
    ///    - they are scanned for `notYetImplemented("<api>")` calls
    /// - Then:
    ///    - none is found: every API is implemented
    ///
    func testNoStubCallRemains() throws {
        let files = try Self.sourceFiles()
        XCTAssertTrue(files.contains { $0.path == "S3Error.swift" }, "the scan's path is wrong")
        let call = try NSRegularExpression(pattern: #"\bnotYetImplemented\(\s*"([^"]*)"\s*\)"#)
        var found: [String] = []
        for file in files {
            let range = NSRange(file.text.startIndex..., in: file.text)
            for match in call.matches(in: file.text, range: range) {
                if let api = Range(match.range(at: 1), in: file.text) {
                    found.append("\(file.path): \(file.text[api])")
                }
            }
        }
        XCTAssertEqual(found, [], "these APIs still throw notYetImplemented")
    }

    /// Neither the stubs' helper nor their message is left.
    ///
    /// - Given: the client's sources, which the scan reaches
    /// - When:
    ///    - they are scanned for the stubs' helper and its message
    /// - Then:
    ///    - neither `func notYetImplemented` nor the text "not implemented yet" appears, so a stub can't come back
    ///      through the helper or a hand-written message the call scan would miss
    ///
    func testNoStubHelperOrMessageRemains() throws {
        let files = try Self.sourceFiles()
        XCTAssertTrue(files.contains { $0.path == "S3Error.swift" }, "the scan's path is wrong")
        let helper = try NSRegularExpression(pattern: #"func\s+notYetImplemented\b"#)
        let message = try NSRegularExpression(pattern: "not implemented yet", options: .caseInsensitive)
        var hits: [String] = []
        for file in files {
            let range = NSRange(file.text.startIndex..., in: file.text)
            if helper.firstMatch(in: file.text, range: range) != nil || message.firstMatch(in: file.text, range: range) != nil {
                hits.append(file.path)
            }
        }
        XCTAssertEqual(hits, [], "a not-yet-implemented stub is back")
    }
}
