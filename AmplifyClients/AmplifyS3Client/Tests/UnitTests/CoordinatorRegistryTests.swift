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
        XCTAssertEqual(registry.entryCount, 2)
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
        XCTAssertEqual(registry.entryCount, 2)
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
        XCTAssertEqual(registry.entryCount, 1)

        let client = try AmplifyS3Client.test(dependencies: .test(registry: registry))
        XCTAssertEqual(registry.entryCount, 1)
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
        XCTAssertEqual(registry.entryCount, 2_000)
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
