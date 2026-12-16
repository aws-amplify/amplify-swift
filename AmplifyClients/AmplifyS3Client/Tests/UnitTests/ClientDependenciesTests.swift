//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class ClientDependenciesTests: XCTestCase {

    /// The live jitter is a random value in `0 ..< 1`.
    ///
    /// - Given: the live dependencies
    /// - When:
    ///    - their random value is drawn 1,000 times
    /// - Then:
    ///    - every draw is at least 0 and below 1, and the draws differ
    ///
    func testTheLiveJitterIsRandomInZeroToOne() {
        let draws = (0 ..< 1_000).map { _ in ClientDependencies.live.random() }

        XCTAssertEqual(draws.filter { !(0 ..< 1).contains($0) }, [])
        XCTAssertGreaterThan(Set(draws).count, 1)
    }

    /// The live store is the scope's SQLite store in the base directory it is given, which it leaves alone until the
    /// store's first call.
    ///
    /// - Given: the live dependencies, and a base directory that doesn't exist
    /// - When:
    ///    - they build the default scope's store in it
    /// - Then:
    ///    - it is an SQLite store of that scope, at that scope's location in the base directory, which still doesn't
    ///      exist
    ///
    func testTheLiveStoreIsTheScopesSQLiteStoreInTheBaseDirectory() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)

        let store = try XCTUnwrap(ClientDependencies.live.makeStore(.test, base) as? SQLiteTransferStore)

        XCTAssertEqual(store.scope, .test)
        XCTAssertEqual(store.location, TransferStoreLocation(scope: .test, baseDirectory: base))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
    }
}
