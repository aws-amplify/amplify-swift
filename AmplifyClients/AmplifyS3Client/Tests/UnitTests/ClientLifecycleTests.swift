//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class ClientLifecycleTests: XCTestCase {

    private let photosScope = TransferScope(bucket: "my-photos", region: "eu-west-1")

    /// A client leases nothing until a transfer first uses a scope.
    ///
    /// - Given: a registry
    /// - When:
    ///    - a client is created
    /// - Then:
    ///    - the registry has no coordinator, and the client holds no lease
    ///
    func testAClientLeasesNothingUntilItsFirstTransfer() throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(client.core.lifecycle.leasedScopes, [])
    }

    /// A client leases each scope once, on first use, and binds its context once per scope.
    ///
    /// - Given: a client
    /// - When:
    ///    - it uses the default scope twice and another scope once
    /// - Then:
    ///    - it holds one lease of each, each coordinator has one lease, and each bound the client's context once
    ///
    func testAClientLeasesEachScopeOnceAndBindsOnce() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        XCTAssertTrue(client.coordinator() === coordinator)
        let photos = client.coordinator(for: photosScope)
        XCTAssertFalse(photos === coordinator)

        XCTAssertEqual(client.core.lifecycle.leasedScopes, [.test, photosScope])
        XCTAssertEqual(harness.registry.coordinatorCount, 2)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        XCTAssertEqual(harness.registry.state(of: photosScope)?.leaseCount, 1)
        for leased in [coordinator, photos] {
            await leased.barrier()
            let bound = await leased.liveBoundContexts.map(ObjectIdentifier.init)
            XCTAssertEqual(bound, [ObjectIdentifier(client.core.context)])
        }
    }

    /// A released client releases its leases, and its idle coordinators drain.
    ///
    /// - Given: a client that used two scopes
    /// - When:
    ///    - it is released
    /// - Then:
    ///    - both coordinators drain and leave the registry
    ///
    func testAReleasedClientsIdleCoordinatorsDrain() async throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        _ = try XCTUnwrap(client).coordinator()
        _ = try XCTUnwrap(client).coordinator(for: photosScope)
        XCTAssertEqual(harness.registry.coordinatorCount, 2)

        client = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime(client) {}
    }
}
