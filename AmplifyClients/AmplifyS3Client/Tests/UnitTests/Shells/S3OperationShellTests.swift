//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when the last transfer API that returns this failing handle is implemented.
final class S3OperationShellTests: XCTestCase {

    /// The failing handle the transfer APIs return until they are implemented.
    ///
    /// - Given: a handle built with `init(failedWith:)`
    /// - When:
    ///    - its controls are called and its progress, state and value are read
    /// - Then:
    ///    - progress yields one `.failed` snapshot and finishes, state is `.failed`, and value throws the error
    ///
    func testFailedHandle() async {
        let operation = S3Operation<S3UploadResult>(failedWith: .notYetImplemented("uploadFile"))
        operation.pause()
        operation.resume()
        operation.cancel()

        var snapshots: [S3TransferProgress] = []
        for await snapshot in operation.progress {
            snapshots.append(snapshot)
        }
        XCTAssertEqual(snapshots, [S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .failed)])
        XCTAssertFalse(operation.transferId.isEmpty)
        await assertFailsNotYetImplemented(operation, "uploadFile")
    }
}
