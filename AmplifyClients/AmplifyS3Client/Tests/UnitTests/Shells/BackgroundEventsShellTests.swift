//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `handleBackgroundEvents(identifier:)` is implemented.
final class BackgroundEventsShellTests: XCTestCase {

    /// Background events are handled for no identifier yet.
    ///
    /// - Given: an identifier with this client's prefix
    /// - When:
    ///    - its events are handled
    /// - Then:
    ///    - handling returns `false`, V2's answer for an unknown identifier
    ///
    func testBackgroundEventsAreHandledForNoIdentifierYet() async {
        let handled = await AmplifyS3Client.handleBackgroundEvents(identifier: "com.amazonaws.amplify.storage.7854079d79d63ca3")
        XCTAssertFalse(handled)
    }
}
