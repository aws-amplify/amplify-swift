//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

/// The release guard for not-yet-implemented stubs: a unit test, run with the client's unit tests in CI, that scans the
/// sources, code and comments, for any trace of a stub.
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

    /// A stub's trace: "not yet implemented" in any case, spacing or contraction, in a name too, or "unimplemented".
    private static func stubPattern() throws -> NSRegularExpression {
        try NSRegularExpression(
            pattern: #"(not|n['’]t)[\s_-]*(yet[\s_-]*)?(been[\s_-]*)?implemented|unimplemented"#,
            options: .caseInsensitive
        )
    }

    /// No stub is left in the sources, in code or in a comment.
    ///
    /// - Given: the client's sources, which the scan reaches
    /// - When:
    ///    - every Swift file under `Sources` is scanned for the stub pattern
    /// - Then:
    ///    - nothing matches: no API is a stub, and no stub's helper, error or message is left
    ///
    func testNoStubRemains() throws {
        let files = try Self.sourceFiles()
        XCTAssertTrue(files.contains { $0.path == "S3Error.swift" }, "the scan's path is wrong")
        let stub = try Self.stubPattern()
        var found: [String] = []
        for file in files {
            let range = NSRange(file.text.startIndex..., in: file.text)
            for match in stub.matches(in: file.text, range: range) {
                if let text = Range(match.range, in: file.text) {
                    found.append("\(file.path): \(file.text[text])")
                }
            }
        }
        XCTAssertEqual(
            found,
            [],
            "a not-yet-implemented stub is back; if a match is comment or log text, not a stub, reword it"
        )
    }

    /// The pattern finds a stub in every shape one could come back in.
    ///
    /// - Given: samples of the ways a stub could come back: a re-declared helper, case or static, a call with a
    ///   literal, `#function` or a variable, a stub error type, and stub messages in other words
    /// - When:
    ///    - the stub pattern runs over each sample
    /// - Then:
    ///    - it matches every one, so a narrower pattern fails this test
    ///
    func testTheStubPatternFindsEveryStubShape() throws {
        let samples = [
            #"case notYetImplemented(String)"#,
            #"throw S3Error.notYetImplemented(#function)"#,
            #"throw S3Error.notYetImplemented(name)"#,
            #"static let notYetImplemented = S3Error.unknown("", "")"#,
            #"throw S3Error.notYetImplemented"#,
            #"throw S3Error.notImplemented"#,
            #"struct NotYetImplementedError: Error {}"#,
            #"notYetImplemented("uploadFile")"#,
            #""\(api) is not implemented yet.""#,
            #""\(api) isn't implemented.""#,
            #""\(api) isn’t implemented.""#,
            #""\(api) hasn't been implemented.""#,
            #"fatalError("unimplemented")"#,
        ]
        let stub = try Self.stubPattern()
        let misses = samples.filter { sample in
            stub.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) == nil
        }
        XCTAssertEqual(misses, [], "the stub pattern misses these")
    }
}
