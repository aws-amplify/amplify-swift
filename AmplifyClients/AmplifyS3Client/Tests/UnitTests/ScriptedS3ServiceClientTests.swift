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

    /// An unscripted call throws, naming the operation.
    ///
    /// - Given: a scripted client with no scripts
    /// - When:
    ///    - it is asked for a ListObjectsV2
    /// - Then:
    ///    - it throws `.notScripted("ListObjectsV2")` and records the call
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

    /// A presign's input and expiry are recorded.
    ///
    /// - Given: a script for PresignGetObject
    /// - When:
    ///    - a GET URL is presigned for 60 seconds
    /// - Then:
    ///    - the script's URL is returned, and the recorded input has the key and the expiry
    ///
    func testAPresignRecordsItsInputAndExpiry() async throws {
        let scripted = ScriptedS3ServiceClient()
        let url = try XCTUnwrap(URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt"))
        scripted.once("PresignGetObject") { (_: S3Presign<GetObjectInput>) in url }

        let presigned = try await scripted.presignedURLForGetObject(
            input: GetObjectInput(bucket: "my-app-bucket", key: "a.txt"),
            expiration: 60
        )
        XCTAssertEqual(presigned, url)
        let recorded = scripted.inputs("PresignGetObject", as: S3Presign<GetObjectInput>.self)
        XCTAssertEqual(recorded.map(\.input.key), ["a.txt"])
        XCTAssertEqual(recorded.map(\.expiration), [60])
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
