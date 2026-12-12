//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TaskTagDescriptionTests: XCTestCase {

    /// A tag's task description names the transfer, the part and the attempt, and reads back as the tag.
    ///
    /// - Given: the tag of a transfer with one request, of a multipart upload's part on its third attempt, and of a
    ///   transfer whose ID, say from a damaged store, holds `/`
    /// - When:
    ///    - each is written as a task description, and read back
    /// - Then:
    ///    - the descriptions are `amplify-s3/1/<transferId>/<part>/<attempt>`, and each reads back as its tag, the
    ///      whole ID included
    ///
    func testATagsTaskDescriptionReadsBackAsTheTag() {
        let id = TransferID("6F9619FF-8B86-D011-B42D-00C04FC964FF")
        let single = TaskTag(transfer: id, part: 0, attempt: 1)
        let part = TaskTag(transfer: id, part: 12, attempt: 3)
        let slashed = TaskTag(transfer: TransferID("6F9619FF/8B86/D011"), part: 2, attempt: 4)

        XCTAssertEqual(single.taskDescription, "amplify-s3/1/6F9619FF-8B86-D011-B42D-00C04FC964FF/0/1")
        XCTAssertEqual(part.taskDescription, "amplify-s3/1/6F9619FF-8B86-D011-B42D-00C04FC964FF/12/3")
        XCTAssertEqual(slashed.taskDescription, "amplify-s3/1/6F9619FF/8B86/D011/2/4")
        XCTAssertEqual(TaskTag(taskDescription: single.taskDescription), single)
        XCTAssertEqual(TaskTag(taskDescription: part.taskDescription), part)
        XCTAssertEqual(TaskTag(taskDescription: slashed.taskDescription), slashed)
    }

    /// A description this format did not write names no tag.
    ///
    /// - Given: no description, an empty one, another app's, a later format's, and malformed ones
    /// - When:
    ///    - each is read
    /// - Then:
    ///    - none names a tag
    ///
    func testOtherDescriptionsNameNoTag() {
        let descriptions: [String?] = [
            nil,
            "",
            "com.example.app.download",
            "amplify-s3/2/6F9619FF/0/1",
            "Amplify-S3/1/6F9619FF/0/1",
            "amplify-s3/1/6F9619FF/0",
            "amplify-s3/1//0/1",
            "amplify-s3/1/6F9619FF/-1/1",
            "amplify-s3/1/6F9619FF/0/0",
            "amplify-s3/1/6F9619FF/one/1",
            "amplify-s3/1/6F9619FF/0/1/"
        ]
        for description in descriptions {
            XCTAssertNil(TaskTag(taskDescription: description), String(describing: description))
        }
    }
}
