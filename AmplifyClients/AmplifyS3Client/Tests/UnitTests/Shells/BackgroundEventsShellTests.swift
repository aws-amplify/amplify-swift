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
    /// - Given: an identifier with this client's prefix, and another app's identifier
    /// - When:
    ///    - each one's events are handled
    /// - Then:
    ///    - handling returns `.deferred` for the first, whose events wait, and `.unrecognized` for the other
    ///
    func testBackgroundEventsAreHandledForNoIdentifierYet() async {
        let result = await AmplifyS3Client.handleBackgroundEvents(identifier: "com.amazonaws.amplify.storage.7854079d79d63ca3")
        XCTAssertEqual(result, .deferred)
        let other = await AmplifyS3Client.handleBackgroundEvents(identifier: "com.example.app.session")
        XCTAssertEqual(other, .unrecognized)
    }
}
