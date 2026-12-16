//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class CoordinatorInputTests: XCTestCase {

    /// A refused effect's result is its own kind's failure, for its tag, with the error it was refused with.
    ///
    /// - Given: a presign effect and a start-task effect, each for an attempt of its own
    /// - When:
    ///    - each is refused with an error of the test's own
    /// - Then:
    ///    - the presign's result is a failed presign and the start's a failed task, each for its effect's tag and with
    ///      that error
    ///
    func testARefusedEffectFailsAsItsKind() throws {
        let client = try AmplifyS3Client.test()
        let id = TransferID.new()
        let presignTag = TaskTag(transfer: id, part: 0, attempt: 1)
        let startTag = TaskTag(transfer: id, part: 1, attempt: 2)
        let request = TransportRequest.download(URLRequest(url: URL(string: "https://my-app-bucket.s3.amazonaws.com/public/test.txt")!))
        let presign = TransferEffect.presign(presignTag, TestTransferMachine.presignRequest, client.core.context)
        let start = TransferEffect.startTask(startTag, request)

        guard case .presignFailed(let tag, let error) = presign.refused(with: FixtureError()) else {
            return XCTFail("Expected a failed presign")
        }
        XCTAssertEqual(tag, presignTag)
        XCTAssertTrue(error is FixtureError, "\(error)")

        guard case .taskFailed(let tag, let error) = start.refused(with: FixtureError()) else {
            return XCTFail("Expected a failed task")
        }
        XCTAssertEqual(tag, startTag)
        XCTAssertTrue(error is FixtureError, "\(error)")
    }
}
