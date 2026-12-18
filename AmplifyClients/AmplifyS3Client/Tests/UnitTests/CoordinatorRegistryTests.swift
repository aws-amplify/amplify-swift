//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class CoordinatorRegistryTests: XCTestCase {

    private let defaultScope = TransferScope(bucket: "my-app-bucket", region: "us-east-1")
    private let photosScope = TransferScope(bucket: "my-photos", region: "eu-west-1")

    /// A client registers its context once for each configured scope.
    ///
    /// - Given: a configuration whose `buckets` list the default bucket and a second one
    /// - When:
    ///    - a client is created
    /// - Then:
    ///    - its context is registered once for each of the two scopes, and for no other
    ///
    func testAClientRegistersForEachConfiguredScope() throws {
        let registry = CoordinatorRegistry()
        let configuration = AmplifyS3ClientConfiguration(
            region: "us-east-1",
            bucket: "my-app-bucket",
            buckets: [
                "default": S3BucketInfo(bucketName: "my-app-bucket", region: "us-east-1"),
                "photos": S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")
            ]
        )
        let client = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(registry: registry))
        let context = client.core.context

        XCTAssertEqual(context.settings.configuredScopes, [defaultScope, photosScope])
        XCTAssertEqual(registry.contextEntryCount, 2)
        XCTAssertEqual(registry.contexts(for: defaultScope).map(ObjectIdentifier.init), [ObjectIdentifier(context)])
        XCTAssertEqual(registry.contexts(for: photosScope).map(ObjectIdentifier.init), [ObjectIdentifier(context)])
        XCTAssertTrue(registry.contexts(for: TransferScope(bucket: "my-photos", region: "us-east-1")).isEmpty)
    }

    /// Clients for one scope are all registered, oldest first.
    ///
    /// - Given: two clients for the same bucket and region
    /// - When:
    ///    - the scope's contexts are read
    /// - Then:
    ///    - both contexts are listed, in creation order
    ///
    func testClientsForOneScopeAreAllRegistered() throws {
        let registry = CoordinatorRegistry()
        let first = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        let second = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        XCTAssertEqual(
            registry.contexts(for: defaultScope).map(ObjectIdentifier.init),
            [ObjectIdentifier(first.core.context), ObjectIdentifier(second.core.context)]
        )
    }

    /// The registry holds contexts weakly, and the next registration forgets released ones.
    ///
    /// - Given: a client that is released, and one that stays
    /// - When:
    ///    - the scope's contexts are read, and a third client registers
    /// - Then:
    ///    - only the live clients' contexts are listed, and the released one's entry is gone
    ///
    func testReleasedContextsAreForgotten() throws {
        let registry = CoordinatorRegistry()
        func makeAndRelease() throws {
            _ = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        }
        try makeAndRelease()
        let kept = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        XCTAssertEqual(registry.contexts(for: defaultScope).map(ObjectIdentifier.init), [ObjectIdentifier(kept.core.context)])

        let third = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        XCTAssertEqual(registry.contextEntryCount, 2)
        XCTAssertEqual(
            registry.contexts(for: defaultScope).map(ObjectIdentifier.init),
            [ObjectIdentifier(kept.core.context), ObjectIdentifier(third.core.context)]
        )
    }

    /// A registration forgets the released contexts of every scope, not only of the scopes it registers for.
    ///
    /// - Given: a released client whose only scope is the photos bucket
    /// - When:
    ///    - a client for the default bucket registers
    /// - Then:
    ///    - the released client's entry is gone, and the registry holds only the new client's
    ///
    func testARegistrationForgetsReleasedContextsOfOtherScopes() throws {
        let registry = CoordinatorRegistry()
        let photos = AmplifyS3ClientConfiguration(region: photosScope.region, bucket: photosScope.bucket)
        func makeAndRelease() throws {
            _ = try AmplifyS3Client.test(configuration: photos, dependencies: .test(registry: registry))
        }
        try makeAndRelease()
        XCTAssertEqual(registry.contextEntryCount, 1)

        let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        XCTAssertEqual(registry.contextEntryCount, 1)
        XCTAssertEqual(registry.contexts(for: defaultScope).map(ObjectIdentifier.init), [ObjectIdentifier(client.core.context)])
    }

    /// Concurrent registrations are all kept.
    ///
    /// - Given: eight live contexts and a registry
    /// - When:
    ///    - they are registered 2,000 times at once, on GCD threads
    /// - Then:
    ///    - every registration is kept
    ///
    func testConcurrentRegistrationsAreAllKept() throws {
        let clients = try (0 ..< 8).map { _ in try AmplifyS3Client.test() }
        let contexts = clients.map(\.core.context)
        let registry = CoordinatorRegistry()
        let scope = defaultScope
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            registry.register(contexts[index % contexts.count], for: [scope])
        }
        XCTAssertEqual(registry.contextEntryCount, 2_000)
        XCTAssertEqual(registry.contexts(for: scope).count, 2_000)
        withExtendedLifetime(clients) {}
    }

    /// A context whose last owner lets go while the registry is pruning deinitializes outside the registry's lock.
    ///
    /// - Given: a client whose identity ID provider owns an object, and a registry that drops the client's last
    ///   reference right after its prune loads the client's context
    /// - When:
    ///    - another client registers
    /// - Then:
    ///    - the owned object deinitializes during that registration, with the registry's lock free
    ///
    func testAContextReleasedMidPruneDeinitializesOutsideTheLock() throws {
        let holder = ClientList()
        let registry = CoordinatorRegistry(didLoadEntry: { holder.removeAll() })
        let observation = DeinitObservation()
        // Builds the canary and options in their own scope, so only the client's context keeps the canary alive.
        func makeClientOwningACanary() throws {
            let canary = Canary(registry: registry, observation: observation)
            let options = AmplifyS3ClientOptions(identityIDProvider: { [canary] in
                _ = canary
                return "us-east-1:identity"
            })
            holder.append(try AmplifyS3Client.test(options: options, dependencies: .test(registry: registry)))
        }
        try makeClientOwningACanary()
        XCTAssertFalse(observation.deinitialized)

        let other = try AmplifyS3Client.test(dependencies: .test(registry: registry))

        XCTAssertTrue(observation.deinitialized)
        XCTAssertEqual(observation.lockWasHeld, false)
        XCTAssertEqual(registry.contexts(for: defaultScope).map(ObjectIdentifier.init), [ObjectIdentifier(other.core.context)])
    }

    // MARK: - Leases

    /// 64 concurrent leases of one scope build exactly one coordinator.
    ///
    /// - Given: a registry with no coordinator
    /// - When:
    ///    - 64 leases of one scope are taken at once, on GCD threads
    /// - Then:
    ///    - one coordinator was built, every lease has it and its own ID, and the entry has 64 leases at generation 63;
    ///      once all are released, the coordinator drains
    ///
    func testSixtyFourConcurrentLeasesBuildOneCoordinator() async {
        let harness = CoordinatorHarness()
        let registry = harness.registry
        let environment = harness.environment
        let builds = Counter()
        let leases = LeaseList()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            let lease = registry.lease(.test) { predecessor in
                builds.increment()
                return TransferCoordinator(scope: .test, environment: environment, predecessor: predecessor, registry: registry)
            }
            leases.append(lease)
        }

        XCTAssertEqual(builds.value, 1)
        XCTAssertEqual(Set(leases.all.map { ObjectIdentifier($0.coordinator) }).count, 1)
        XCTAssertEqual(Set(leases.all.map(\.id)).count, 64)
        let state = registry.state(of: .test)
        XCTAssertEqual(state?.leaseCount, 64)
        XCTAssertEqual(state?.generation, 63)

        leases.removeAll()
        let drained = await waitUntil { registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    /// Marking a coordinator invalidating needs its entry, no lease, the current generation, and a live entry.
    ///
    /// - Given: a coordinator, built to leave its own drain to the test
    /// - When:
    ///    - it is marked while leased, after its lease goes with the old generation, as another coordinator, with the
    ///      current generation, and again
    /// - Then:
    ///    - only the mark with the current generation, with no lease, succeeds; the entry is then invalidating
    ///
    func testMarkingNeedsNoLeaseAndTheCurrentGeneration() throws {
        let harness = CoordinatorHarness()
        let registry = CoordinatorRegistry()
        var lease: CoordinatorLease? = registry.lease(.test) { harness.makeCoordinator(predecessor: $0) }
        let coordinator = try XCTUnwrap(lease).coordinator
        XCTAssertNil(registry.markInvalidating(.test, generation: 0, coordinator: coordinator))

        lease = nil
        XCTAssertEqual(registry.state(of: .test)?.generation, 1)
        XCTAssertNil(registry.markInvalidating(.test, generation: 0, coordinator: coordinator))
        XCTAssertNil(registry.markInvalidating(.test, generation: 1, coordinator: harness.makeCoordinator()))
        XCTAssertNotNil(registry.markInvalidating(.test, generation: 1, coordinator: coordinator))
        XCTAssertEqual(registry.state(of: .test)?.isInvalidating, true)
        XCTAssertNil(registry.markInvalidating(.test, generation: 1, coordinator: coordinator))
        withExtendedLifetime(lease) {}
    }

    /// A lease of an invalidating coordinator builds a successor that waits for it, and the predecessor's finish leaves
    /// the successor's entry.
    ///
    /// - Given: a coordinator marked invalidating, built to leave its own drain to the test
    /// - When:
    ///    - the scope is leased, the predecessor finishes invalidating, and then the successor drains and finishes
    /// - Then:
    ///    - the successor was built with the predecessor's signal and has a live entry; the predecessor's finish kept it,
    ///      and the successor's own finish removed it
    ///
    func testALeaseOfAnInvalidatingCoordinatorBuildsASuccessor() throws {
        let harness = CoordinatorHarness()
        let registry = CoordinatorRegistry()
        var lease: CoordinatorLease? = registry.lease(.test) { harness.makeCoordinator(predecessor: $0) }
        let predecessor = try XCTUnwrap(lease).coordinator
        lease = nil
        let signal = try XCTUnwrap(registry.markInvalidating(.test, generation: 1, coordinator: predecessor))

        var given: InvalidationSignal?
        var successorLease: CoordinatorLease? = registry.lease(.test) { predecessor in
            given = predecessor
            return harness.makeCoordinator(predecessor: predecessor)
        }
        let successor = try XCTUnwrap(successorLease).coordinator
        XCTAssertTrue(given === signal)
        XCTAssertFalse(successor === predecessor)
        var state = try XCTUnwrap(registry.state(of: .test))
        XCTAssertTrue(state.coordinator === successor)
        XCTAssertEqual(state.leaseCount, 1)
        XCTAssertEqual(state.generation, 0)
        XCTAssertFalse(state.isInvalidating)

        registry.didFinishInvalidating(.test, coordinator: predecessor)
        state = try XCTUnwrap(registry.state(of: .test))
        XCTAssertTrue(state.coordinator === successor)

        successorLease = nil
        XCTAssertNotNil(registry.markInvalidating(.test, generation: 1, coordinator: successor))
        registry.didFinishInvalidating(.test, coordinator: successor)
        XCTAssertEqual(registry.coordinatorCount, 0)
        withExtendedLifetime((lease, successorLease)) {}
    }

    /// A client that registers while its scope's coordinator runs is bound to it at once, for the transfers the
    /// coordinator found in its store (§5.10); one for another scope isn't.
    ///
    /// - Given: a coordinator a client leased for the default scope
    /// - When:
    ///    - a second client of the default bucket is created, and one of another bucket
    /// - Then:
    ///    - the coordinator has bound the first client's context and the second's, once each, and not the third's
    ///
    func testAClientRegisteringWhileItsScopesCoordinatorRunsIsBoundToIt() async throws {
        let harness = CoordinatorHarness()
        let first = try harness.makeClient()
        let coordinator = first.coordinator()

        let second = try harness.makeClient()
        let other = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-west-1", bucket: "my-photos"),
            dependencies: harness.dependencies
        )
        await coordinator.barrier()

        let bound = await coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(bound, [ObjectIdentifier(first.core.context), ObjectIdentifier(second.core.context)])
        _ = second.coordinator()
        await coordinator.barrier()
        let again = await coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(again, bound)
        withExtendedLifetime(other) {}
    }

    /// Releasing a lease again does nothing, and only the last release moves the generation on.
    ///
    /// - Given: two leases of one scope
    /// - When:
    ///    - the first is released twice by ID and then deinitializes, and then the second goes
    /// - Then:
    ///    - the first release dropped one lease without a drain's generation, the repeats changed nothing, and the last
    ///      release moved the generation on
    ///
    func testReleasingALeaseAgainDoesNothing() throws {
        let harness = CoordinatorHarness()
        let registry = CoordinatorRegistry()
        var second: CoordinatorLease?
        do {
            let first = registry.lease(.test) { harness.makeCoordinator(predecessor: $0) }
            second = registry.lease(.test) { harness.makeCoordinator(predecessor: $0) }
            XCTAssertEqual(registry.state(of: .test)?.generation, 1)
            registry.release(.test, leaseID: first.id)
            registry.release(.test, leaseID: first.id)
            XCTAssertEqual(registry.state(of: .test)?.leaseCount, 1)
            XCTAssertEqual(registry.state(of: .test)?.generation, 1)
        }
        XCTAssertEqual(registry.state(of: .test)?.leaseCount, 1)
        XCTAssertEqual(registry.state(of: .test)?.generation, 1)

        second = nil
        XCTAssertEqual(registry.state(of: .test)?.leaseCount, 0)
        XCTAssertEqual(registry.state(of: .test)?.generation, 2)
        withExtendedLifetime(second) {}
    }

    // MARK: - Scopes by hash

    /// A scope is found by its hash while it has a coordinator, live or invalidating, or a live context.
    ///
    /// - Given: a registry with a coordinator for the default scope, a live client registered for a second scope, a
    ///   released client's registration, not yet forgotten, for a third, and nothing for a fourth
    /// - When:
    ///    - each scope's hash is looked up, and the default scope's again once its coordinator is invalidating
    /// - Then:
    ///    - the first two are found, the first also while invalidating, and the third and fourth are not
    ///
    func testAScopeIsFoundByItsHashWhileItHasACoordinatorOrALiveContext() throws {
        let harness = CoordinatorHarness()
        let registry = CoordinatorRegistry()
        var lease: CoordinatorLease? = registry.lease(.test) { harness.makeCoordinator(predecessor: $0) }
        let coordinator = try XCTUnwrap(lease).coordinator
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-west-1", bucket: "my-photos"),
            dependencies: .test(registry: registry)
        )
        let released = TransferScope(bucket: "my-videos", region: "eu-west-1")
        func registerAndRelease() throws {
            _ = try AmplifyS3Client.test(
                configuration: AmplifyS3ClientConfiguration(region: released.region, bucket: released.bucket),
                dependencies: .test(registry: registry)
            )
        }
        try registerAndRelease()

        XCTAssertEqual(registry.scope(withHash16: TransferScope.test.hash16), .test)
        XCTAssertEqual(registry.scope(withHash16: photosScope.hash16), photosScope)
        XCTAssertNil(registry.scope(withHash16: released.hash16))
        XCTAssertNil(registry.scope(withHash16: TransferScope(bucket: "my-music", region: "eu-west-1").hash16))
        XCTAssertEqual(registry.contextEntryCount, 2)

        lease = nil
        XCTAssertNotNil(registry.markInvalidating(.test, generation: 1, coordinator: coordinator))
        XCTAssertEqual(registry.scope(withHash16: TransferScope.test.hash16), .test)
        withExtendedLifetime((lease, client)) {}
    }

    /// A context whose last owner lets go while a lookup by hash loads it deinitializes outside the registry's lock.
    ///
    /// - Given: a client whose identity ID provider owns an object, and a registry that drops the client's last
    ///   reference right after a lookup by hash loads the client's context
    /// - When:
    ///    - the client's scope is looked up by its hash
    /// - Then:
    ///    - the scope is found, and the owned object deinitializes during the lookup, with the registry's lock free
    ///
    func testAContextReleasedDuringALookupByHashDeinitializesOutsideTheLock() throws {
        let holder = ClientList()
        let registry = CoordinatorRegistry(didLoadEntry: { holder.removeAll() })
        let observation = DeinitObservation()
        func makeClientOwningACanary() throws {
            let canary = Canary(registry: registry, observation: observation)
            let options = AmplifyS3ClientOptions(identityIDProvider: { [canary] in
                _ = canary
                return "us-east-1:identity"
            })
            holder.append(try AmplifyS3Client.test(options: options, dependencies: .test(registry: registry)))
        }
        try makeClientOwningACanary()
        XCTAssertFalse(observation.deinitialized)

        let found = registry.scope(withHash16: defaultScope.hash16)

        XCTAssertEqual(found, defaultScope)
        XCTAssertEqual(holder.count, 0)
        XCTAssertTrue(observation.deinitialized)
        XCTAssertEqual(observation.lockWasHeld, false)
    }

    /// A lookup by hash survives a context whose last owner lets go of it on another thread while the lookup runs.
    ///
    /// - Given: a thread that, for half a second, registers a new context for a scope and lets go of it up to 20 µs
    ///   later, outside the registry's lock, as releasing a client does, again and again
    /// - When:
    ///    - the test's thread looks the scope up by its hash all the while, up to 10 µs apart, so that the other thread
    ///      gets the lock too
    /// - Then:
    ///    - every lookup returns, whether or not it finds the scope
    ///
    func testALookupByHashSurvivesAContextReleasedOnAnotherThread() throws {
        let registry = CoordinatorRegistry()
        let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        let context = client.core.context
        let scope = photosScope
        let hash16 = scope.hash16
        let deadline = DispatchTime.now() + 0.5
        let done = DispatchSemaphore(value: 0)
        // A thread, not a task: under the test plan's strict pool, tasks would run one after another.
        Thread {
            while DispatchTime.now() < deadline {
                let released = ServiceContext(settings: context.settings, clients: context.clients, identityIDProvider: nil)
                registry.register(released, for: [scope])
                // Held for a while, so that it goes at any point of a lookup.
                withExtendedLifetime(released) {
                    spin(upToNanoseconds: 20_000)
                }
            }
            done.signal()
        }.start()

        var lookups = 0
        while DispatchTime.now() < deadline {
            _ = registry.scope(withHash16: hash16)
            lookups += 1
            spin(upToNanoseconds: 10_000)
        }

        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertGreaterThan(lookups, 0)
        withExtendedLifetime(client) {}
    }
}

/// Busy-waits for a random time below `bound`, so that two threads' steps interleave at random.
private func spin(upToNanoseconds bound: UInt64) {
    let until = DispatchTime.now().uptimeNanoseconds + UInt64.random(in: 0 ..< bound)
    while DispatchTime.now().uptimeNanoseconds < until {}
}

/// Leases a test holds, from any thread.
///
/// - Note: `@unchecked Sendable`: `leases` is only touched while holding `lock`.
private final class LeaseList: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [CoordinatorLease] = []

    var all: [CoordinatorLease] {
        lock.lock()
        defer { lock.unlock() }
        return leases
    }

    func append(_ lease: CoordinatorLease) {
        lock.lock()
        leases.append(lease)
        lock.unlock()
    }

    /// Lets go of every lease after unlocking, so their releases run outside this list's lock.
    func removeAll() {
        lock.lock()
        let released = leases
        leases = []
        lock.unlock()
        withExtendedLifetime(released) {}
    }
}

/// Clients a test keeps alive, or lets go of, from any thread.
///
/// - Note: `@unchecked Sendable`: `clients` is only touched while holding `lock`.
private final class ClientList: @unchecked Sendable {
    private let lock = NSLock()
    private var clients: [AmplifyS3Client] = []

    var all: [AmplifyS3Client] {
        lock.lock()
        defer { lock.unlock() }
        return clients
    }

    var count: Int {
        all.count
    }

    func append(_ client: AmplifyS3Client) {
        lock.lock()
        clients.append(client)
        lock.unlock()
    }

    /// Lets go of every client after unlocking, so their deinits run outside this list's lock.
    func removeAll() {
        lock.lock()
        let released = clients
        clients = []
        lock.unlock()
        withExtendedLifetime(released) {}
    }
}

/// Whether a `Canary` deinitialized, and whether the registry's lock was held then.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
private final class DeinitObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Bool?

    var deinitialized: Bool {
        lockWasHeld != nil
    }

    /// `nil` until the canary deinitializes.
    var lockWasHeld: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(lockWasHeld: Bool) {
        lock.lock()
        recorded = lockWasHeld
        lock.unlock()
    }
}

/// Records, as it deinitializes, whether the registry's lock is held.
///
/// - Note: `@unchecked Sendable`: its stored properties never change after `init`.
private final class Canary: @unchecked Sendable {
    private weak var registry: CoordinatorRegistry?
    private let observation: DeinitObservation

    init(registry: CoordinatorRegistry, observation: DeinitObservation) {
        self.registry = registry
        self.observation = observation
    }

    deinit {
        observation.record(lockWasHeld: registry?.isLocked ?? false)
    }
}
