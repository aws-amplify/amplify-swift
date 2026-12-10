//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

final class StrictPoolEnvironmentTests: XCTestCase {

    /// The scheme's test plan runs these tests on a strict cooperative thread pool.
    ///
    /// - Given: a test run through the `AmplifyS3Client` scheme, whose test plan sets the variable
    /// - When:
    ///    - the environment is read
    /// - Then:
    ///    - `LIBDISPATCH_COOPERATIVE_POOL_STRICT` is `1`, so a blocking wait on the pool hangs the run instead of passing
    ///
    func testSchemeSetsStrictCooperativePool() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipIf(environment["XCTestConfigurationFilePath"] == nil, "Only an xcodebuild run reads the scheme.")
        XCTAssertEqual(environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"], "1")
    }
}
