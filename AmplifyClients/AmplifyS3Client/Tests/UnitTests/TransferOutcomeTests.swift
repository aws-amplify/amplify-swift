//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferOutcomeTests: XCTestCase {
    private let upload = S3UploadResult(item: S3Item(path: "public/upload.txt", size: 1))
    private let download = S3DownloadResult(
        item: S3Item(path: "public/download.txt", size: 2),
        localURL: URL(fileURLWithPath: "/tmp/download.txt")
    )
    private let downloadData = S3DownloadDataResult(item: S3Item(path: "public/data.txt", size: 3), data: Data("abc".utf8))

    /// Each result type takes its own kind's result from a transfer's value, and no other kind's.
    ///
    /// - Given: an upload's, a download's and a `downloadData` result, each as a transfer's value
    /// - When:
    ///    - each result type is made from each value
    /// - Then:
    ///    - each type has its own kind's result, unchanged, and nothing from the other two kinds
    ///
    func testEachResultTypeTakesOnlyItsOwnKind() {
        let values: [TransferValue] = [.upload(upload), .download(download), .downloadData(downloadData)]

        XCTAssertEqual(values.map { S3UploadResult($0) }, [upload, nil, nil])
        XCTAssertEqual(values.map { S3DownloadResult($0) }, [nil, download, nil])
        XCTAssertEqual(values.map { S3DownloadDataResult($0) }, [nil, nil, downloadData])
    }

    /// A handle given another kind's result than its operation's fails with the mismatched-result error; given its own
    /// kind's, it has it.
    ///
    /// - Given: two `downloadData` handles
    /// - When:
    ///    - the first is given an upload's result, and the second a `downloadData` result, each with a final snapshot
    /// - Then:
    ///    - both store what they were given: the first fails with `.unknown`, saying the transfer ended with another
    ///      kind of result, and the second has the result; each has its final snapshot
    ///
    func testAHandleGivenAnotherKindsResultFails() async throws {
        let mismatched = makeHandle()
        let matched = makeHandle()

        XCTAssertTrue(mismatched.deliver(.success(.upload(upload)), final: .completed))
        XCTAssertTrue(matched.deliver(.success(.downloadData(downloadData)), final: .completed))

        do {
            _ = try await mismatched.value
            XCTFail("Expected the mismatched-result error")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer ended with another kind of result than its operation's.",
                suggestion: "This is a bug in AmplifyS3Client: report it, then start the transfer again."
            ))
        }
        let value = try await matched.value
        XCTAssertEqual(value, downloadData)
        XCTAssertEqual(mismatched.snapshot, .completed)
        XCTAssertEqual(matched.snapshot, .completed)
    }

    private func makeHandle() -> TransferHandle<S3DownloadDataResult> {
        TransferHandle(id: .new(), initial: .waiting, control: RecordingTransferControl())
    }
}
