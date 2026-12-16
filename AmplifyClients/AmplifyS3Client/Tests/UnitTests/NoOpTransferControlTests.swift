//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class NoOpTransferControlTests: XCTestCase {

    /// The no-op control keeps none of the handles that send it commands.
    ///
    /// - Given: a waiting handle on the no-op control, which only the test holds
    /// - When:
    ///    - it is paused, resumed and cancelled, and then the test lets go of it
    /// - Then:
    ///    - the handle is released: the control kept no handle that sent it a command
    ///
    func testTheNoOpControlKeepsNoSender() {
        weak var released: TransferHandle<S3UploadResult>?
        do {
            let handle = TransferHandle<S3UploadResult>(id: .new(), initial: .waiting, control: NoOpTransferControl())
            released = handle
            handle.send(.pause)
            handle.send(.resume)
            handle.send(.cancel)
        }
        XCTAssertNil(released)
    }
}
