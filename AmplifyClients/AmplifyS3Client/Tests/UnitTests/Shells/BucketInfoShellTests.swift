//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// Delete this file when `bucketInfo(forBackgroundSessionIdentifier:)` is implemented.
final class BucketInfoShellTests: XCTestCase {

    /// The background-session bucket lookup recognizes no identifier yet.
    ///
    /// - Given: an identifier with this client's prefix
    /// - When:
    ///    - its bucket is looked up
    /// - Then:
    ///    - the lookup returns `nil`
    ///
    func testBucketInfoRecognizesNothingYet() async {
        let bucketInfo = await AmplifyS3Client.bucketInfo(
            forBackgroundSessionIdentifier: "com.amazonaws.amplify.storage.7854079d79d63ca3"
        )
        XCTAssertNil(bucketInfo)
    }
}
