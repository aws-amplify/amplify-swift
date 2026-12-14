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

    /// The `deinit` safety net: a client released without `close()` releases its leases as it goes, and unregisters
    /// nothing, since the registry holds its context weakly.
    ///
    /// - Given: a client registered for the default scope, which leased it and another, and whose binds both
    ///   coordinators have applied
    /// - When:
    ///    - it is released without `close()`
    /// - Then:
    ///    - at once, neither scope has a lease left, and the registration is still counted but holds no live context;
    ///      both coordinators then drain
    ///
    func testAClientReleasedWithoutCloseReleasesItsLeasesAndUnregistersNothing() async throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        let coordinators = try [XCTUnwrap(client).coordinator(), XCTUnwrap(client).coordinator(for: photosScope)]
        // A `.bind` holds the context until its coordinator applies it.
        for coordinator in coordinators {
            await coordinator.barrier()
        }
        XCTAssertEqual(harness.registry.contextEntryCount, 1)
        XCTAssertEqual(harness.registry.contexts(for: .test).count, 1)

        client = nil

        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount ?? 0, 0)
        XCTAssertEqual(harness.registry.state(of: photosScope)?.leaseCount ?? 0, 0)
        XCTAssertEqual(harness.registry.contextEntryCount, 1)
        XCTAssertEqual(harness.registry.contexts(for: .test).count, 0)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime(client) {}
    }

    /// Concurrent `close()` calls share one teardown, and each returns only once the teardown has released the lease;
    /// a call after that returns at once.
    ///
    /// - Given: a lifecycle that leased a scope, whose teardown is held before it releases the lease
    /// - When:
    ///    - 8 tasks close it at once; then the teardown is let go; then it is closed again
    /// - Then:
    ///    - while the teardown is held, the lifecycle is closed, leases nothing more and holds no lease, the registry
    ///      still counts the lease, and no call has returned; once let go, each call returns after the lease is
    ///      released; the teardown ran once, the later call included
    ///
    func testConcurrentClosesShareOneTeardownAndReturnAfterIt() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let gate = Gate()
        let teardowns = Counter()
        let lifecycle = ClientLifecycle(registry: harness.registry, environment: harness.environment, context: client.core.context) {
            teardowns.increment()
            await gate.wait()
        }
        XCTAssertNotNil(lifecycle.withCoordinator(for: .test) { $0 })
        let registry = harness.registry
        let entered = Counter()
        let closes = (0 ..< 8).map { _ in
            Task {
                entered.increment()
                await lifecycle.close()
                return registry.state(of: .test)?.leaseCount ?? 0
            }
        }
        let held = await waitUntil { teardowns.value == 1 && entered.value == 8 }
        XCTAssertTrue(held)

        XCTAssertTrue(lifecycle.isClosed)
        XCTAssertNil(lifecycle.withCoordinator(for: .test) { $0 })
        XCTAssertEqual(lifecycle.leasedScopes, [])
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        await gate.open()
        var leasesLeft: [Int] = []
        for close in closes {
            leasesLeft.append(await close.value)
        }

        XCTAssertEqual(leasesLeft, Array(repeating: 0, count: 8))
        await lifecycle.close()
        XCTAssertEqual(teardowns.value, 1)
        withExtendedLifetime(client) {}
    }

    /// A call's lease is one of its own, beside the client's, which it takes and binds on the client's first use of the
    /// scope; releasing it leaves the client's.
    ///
    /// - Given: a client that hasn't used the default scope
    /// - When:
    ///    - it takes a call's lease of the scope, and then releases it
    /// - Then:
    ///    - the coordinator has two leases, the client's and the call's, on one coordinator, and bound the client's
    ///      context once; after the release it has the client's alone, and is live
    ///
    func testACallsLeaseIsOneOfItsOwnBesideTheClients() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()

        let lease = try XCTUnwrap(client.core.leaseForCall(.test))

        XCTAssertEqual(client.core.lifecycle.leasedScopes, [.test])
        XCTAssertTrue(lease.coordinator === client.coordinator())
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 2)
        await lease.coordinator.barrier()
        let bound = await lease.coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(bound, [ObjectIdentifier(client.core.context)])
        lease.release()
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
    }

    /// `close()` marks the client's context closed, which transfers found in a store then never take, and a closed
    /// client takes no call's lease.
    ///
    /// - Given: an open client, whose context is not closed
    /// - When:
    ///    - it is closed, and then a call's lease is asked of it
    /// - Then:
    ///    - its context is closed and stays registered; no lease is given, and no coordinator was built
    ///
    func testCloseMarksTheContextClosedAndLeasesNoCall() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        XCTAssertFalse(client.core.context.isClosed)

        await client.close()

        XCTAssertTrue(client.core.context.isClosed)
        XCTAssertEqual(harness.registry.contexts(for: .test).map(ObjectIdentifier.init), [ObjectIdentifier(client.core.context)])
        XCTAssertNil(client.core.leaseForCall(.test))
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
    }

    /// A client released without `close()` marks its context closed as it deinitializes, so transfers found in a store
    /// never take it, even while a transfer the client started keeps it alive.
    ///
    /// - Given: an open client, whose context the test holds, as a transfer of the client would
    /// - When:
    ///    - the client is released
    /// - Then:
    ///    - its context is closed, and stays registered while it lives
    ///
    func testAReleasedClientsContextIsClosed() throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        let context = try XCTUnwrap(client).core.context
        XCTAssertFalse(context.isClosed)

        client = nil

        XCTAssertTrue(context.isClosed)
        XCTAssertEqual(harness.registry.contexts(for: .test).map(ObjectIdentifier.init), [ObjectIdentifier(context)])
    }

    /// A closed client's submit takes no lease and submits nothing, even past the transfer APIs' own check: the
    /// lifecycle lock decides.
    ///
    /// - Given: a closed client that never leased a scope
    /// - When:
    ///    - a transfer is submitted to the default scope through `ClientCore.submit`
    /// - Then:
    ///    - it returns `nil`, and the registry has no coordinator
    ///
    func testAClosedClientsSubmitTakesNoLease() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        await client.close()

        let machine = harness.machine()
        let operation: S3Operation<S3UploadResult>? = client.core.submit(
            machine,
            id: machine.id,
            to: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            isPersisted: false
        )

        XCTAssertNil(operation)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.log.lines(for: machine.id), [])
    }
}
