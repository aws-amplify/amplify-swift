//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class ScriptedS3ServiceClientTests: XCTestCase {

    /// An unscripted call throws, naming the operation, and is reported even if its error is caught.
    ///
    /// - Given: a scripted client with no scripts
    /// - When:
    ///    - it is asked for a ListObjectsV2, and the error is caught
    /// - Then:
    ///    - it throws `.notScripted("ListObjectsV2")` and records the call, and `assertConsumed()` reports the call
    ///
    func testAnUnscriptedCallThrows() async {
        let scripted = ScriptedS3ServiceClient()
        do {
            _ = try await scripted.listObjectsV2(input: ListObjectsV2Input(bucket: "my-app-bucket"))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? ScriptedS3Error, .notScripted("ListObjectsV2"))
        }
        XCTAssertEqual(scripted.operations, ["ListObjectsV2"])
        XCTAssertEqual(scripted.unconsumed, ["ListObjectsV2 (unscripted)"])
    }

    /// `once` answers are used in order, before `always`.
    ///
    /// - Given: two `once` answers and an `always` answer for HeadObject
    /// - When:
    ///    - three HeadObjects are sent
    /// - Then:
    ///    - they get the two `once` answers in order, then the `always` one, and every script was used
    ///
    func testOnceAnswersComeBeforeAlways() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 1) }
        scripted.once("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 2) }
        scripted.always("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 3) }

        var lengths: [Int?] = []
        for _ in 0 ..< 3 {
            lengths.append(try await scripted.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt")).contentLength)
        }
        XCTAssertEqual(lengths, [1, 2, 3])
        scripted.assertConsumed()
    }

    /// An `always` answer that replaces a used one must be used too.
    ///
    /// - Given: an `always` answer for HeadObject, which one HeadObject uses, then another `always` answer for it
    /// - When:
    ///    - no other HeadObject is sent
    /// - Then:
    ///    - the scripts left unused, which `assertConsumed()` reports, name the second answer
    ///
    func testAReplacedAlwaysAnswerMustBeUsedToo() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.always("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 1) }
        _ = try await scripted.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        scripted.always("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 2) }
        XCTAssertEqual(scripted.unconsumed, ["HeadObject (always)"])
    }

    /// A call's input is recorded.
    ///
    /// - Given: a script for HeadObject that returns a length of 7
    /// - When:
    ///    - a HeadObject is sent for a key
    /// - Then:
    ///    - the script's output is returned, and the recorded input has the bucket and the key
    ///
    func testACallRecordsItsInput() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 7) }

        let output = try await scripted.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        XCTAssertEqual(output.contentLength, 7)
        let recorded = scripted.inputs("HeadObject", as: HeadObjectInput.self)
        XCTAssertEqual(recorded.map(\.bucket), ["my-app-bucket"])
        XCTAssertEqual(recorded.map(\.key), ["a.txt"])
    }

    /// A script of the wrong type throws instead of crashing the test run.
    ///
    /// - Given: a HeadObject script that returns another operation's output
    /// - When:
    ///    - a HeadObject is sent
    /// - Then:
    ///    - it throws `.wrongType("HeadObject")`
    ///
    func testAScriptOfTheWrongTypeThrows() async {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in DeleteObjectOutput() }
        do {
            _ = try await scripted.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? ScriptedS3Error, .wrongType("HeadObject"))
        }
    }
}
