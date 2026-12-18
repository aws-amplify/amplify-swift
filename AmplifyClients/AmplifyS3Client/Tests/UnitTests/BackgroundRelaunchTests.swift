//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
@preconcurrency import SQLite
import XCTest

/// `handleBackgroundEvents(identifier:)` as an app relaunched in the background calls it (§5.10, D18), through its
/// internal entry, with the store lookup injected but where a test needs its registry-first answer, on the fake
/// transport and the manual clock: which identifiers it handles, the lease it holds on the bucket's coordinator, which
/// it builds with no client or joins, and how that coordinator's transfers take a client's credentials once one is
/// created.
final class BackgroundRelaunchTests: XCTestCase {

    // MARK: - Identifiers

    /// An identifier without this client's prefix is another's: the call returns `.unrecognized` at once.
    ///
    /// - Given: a lookup that would find the default bucket, and counts its calls
    /// - When:
    ///    - a call handles the events of `com.example.photos.uploads`
    /// - Then:
    ///    - it returns `.unrecognized`; the lookup was never asked, no coordinator was built and no session opened
    ///
    func testAnotherSDKsIdentifierIsUnrecognized() async throws {
        let harness = CoordinatorHarness()
        let asked = Locked(0)

        let handled = await BackgroundEventsCall(identifier: "com.example.photos.uploads", with: harness.dependencies) { _, _ in
            asked.update { $0 += 1 }
            return .test
        }.value()

        XCTAssertEqual(handled, .unrecognized)
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    /// An identifier with this client's prefix but not 16 lowercase hex characters after it names no bucket: the call
    /// returns `.unrecognized` without asking the lookup, so a malformed identifier never reaches the store's path.
    ///
    /// - Given: a lookup that would find the default bucket, and counts its calls
    /// - When:
    ///    - calls handle the events of the prefix followed by 15 or 17 hex characters, by 16 uppercase ones, and by 16
    ///      characters with a "/" or ".."
    /// - Then:
    ///    - each returns `.unrecognized`; the lookup was never asked, no coordinator was built and no session opened
    ///
    func testAPrefixedButMalformedIdentifierIsUnrecognized() async throws {
        let harness = CoordinatorHarness()
        let asked = Locked(0)
        let prefix = AmplifyS3Client.backgroundSessionIdentifierPrefix
        let malformed = [
            prefix + "0123456789abcde",
            prefix + "0123456789abcdef0",
            prefix + "0123456789ABCDEF",
            prefix + "0123456/89abcdef",
            prefix + "0123456..9abcdef"
        ]

        for identifier in malformed {
            let handled = await BackgroundEventsCall(identifier: identifier, with: harness.dependencies) { _, _ in
                asked.update { $0 += 1 }
                return .test
            }.value()
            XCTAssertEqual(handled, .unrecognized, identifier)
        }

        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    /// An identifier with this client's prefix that the lookup finds no bucket for, as one whose bucket no client or
    /// transfer in the process has and whose store is missing or can't be read, is deferred: it is the client's, but
    /// its events wait for a later call.
    ///
    /// - Given: dependencies with a base directory of their own, and a lookup that finds no bucket
    /// - When:
    ///    - a call handles the events of the default bucket's identifier
    /// - Then:
    ///    - it returns `.deferred`; the lookup was asked once, with that identifier and those dependencies' base
    ///      directory; no coordinator was built and no session opened
    ///
    func testAnIdentifierTheLookupFindsNoBucketForIsDeferred() async throws {
        let harness = try ReattachHarness(for: self)
        let asked = Locked<[String]>([])
        let ours = TransferScope.test.sessionIdentifier

        let handled = await BackgroundEventsCall(identifier: ours, with: harness.dependencies) { identifier, dependencies in
            asked.update { $0.append("\(identifier) \(dependencies.baseDirectory?.lastPathComponent ?? "-")") }
            return nil
        }.value()

        XCTAssertEqual(handled, .deferred)
        XCTAssertEqual(asked.value, ["\(ours) \(harness.baseDirectory.lastPathComponent)"])
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    /// The store lookup answers from the registry first: a bucket that a client in the process was created for is
    /// handled though it has no store yet. Its coordinator creates the store as it opens it, finds nothing to reattach
    /// to, and opens the session. With no such client, the lookup finds no store, and the call returns `.deferred` at
    /// once.
    ///
    /// - Given: SQLite stores in a base directory of their own, which holds none yet, and the internal entry's store
    ///   lookup
    /// - When:
    ///    - a call handles the bucket's events before any client is created; then a client of the bucket is created,
    ///      and a second call handles them; once it waits, the session reports their end
    /// - Then:
    ///    - the first call returns `.deferred`, with no coordinator built, no session opened and no store created; the
    ///      second builds the bucket's coordinator, which creates the store and opens the session, and returns
    ///      `.handled` on the report
    ///
    func testABucketAClientWasCreatedForIsHandledBeforeItHasAStore() async throws {
        let harness = CoordinatorHarness { scope, base in SQLiteTransferStore(scope: scope, baseDirectory: base) }
        let base = try makeTemporaryDirectory(for: self)
        var dependencies = harness.dependencies
        dependencies.baseDirectory = base
        let store = TransferStoreLocation(scope: .test, baseDirectory: base).storeFile
        let ours = TransferScope.test.sessionIdentifier

        let before = await BackgroundEventsCall(identifier: ours, with: dependencies).value()
        XCTAssertEqual(before, .deferred)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path))

        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let call = BackgroundEventsCall(identifier: ours, with: dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertNotNil(waiting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path))
        XCTAssertEqual(harness.transport.openCount, 1)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        withExtendedLifetime(client) {}
    }

    /// Where transfers run on a default session, on macOS and visionOS, the system delivers no background events, so
    /// no identifier is the client's: the call returns `.unrecognized` before it asks the lookup.
    ///
    /// - Given: a lookup that would find the default bucket, and counts its calls
    /// - When:
    ///    - a call handles the default bucket's events as on a platform of default sessions
    /// - Then:
    ///    - it returns `.unrecognized`; the lookup was never asked, no coordinator was built and no session opened
    ///
    func testThePlatformsOfDefaultSessionsHandleNoEvents() async throws {
        let harness = CoordinatorHarness()
        let asked = Locked(0)

        let handled = await BackgroundEventsCall(
            identifier: TransferScope.test.sessionIdentifier,
            with: harness.dependencies,
            usesBackgroundSession: false
        ) { _, _ in
            asked.update { $0 += 1 }
            return .test
        }.value()

        XCTAssertEqual(handled, .unrecognized)
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    /// The internal entry, which the public API calls with the live dependencies, takes the platform's kind of session
    /// by default: it asks the lookup only where transfers run on a background session.
    ///
    /// - Given: a lookup that finds no bucket, and counts its calls
    /// - When:
    ///    - a call handles the default bucket's events through the internal entry, with its default kind of session, in
    ///      a task of its own
    /// - Then:
    ///    - within 10 s, it returns `.deferred` after asking the lookup once where transfers run on a background
    ///      session, and `.unrecognized` without asking it on macOS and visionOS, where they run on a default one
    ///
    func testTheInternalEntryTakesThePlatformsKindOfSession() async {
        let harness = CoordinatorHarness()
        let asked = Locked(0)
        let returned = Locked<S3BackgroundEventsResult?>(nil)

        Task {
            let handled = await AmplifyS3Client.handleBackgroundEvents(
                identifier: TransferScope.test.sessionIdentifier,
                dependencies: harness.dependencies
            ) { _, _ in
                asked.update { $0 += 1 }
                return nil
            }
            returned.update { $0 = handled }
        }
        let ended = await waitUntil { returned.value != nil }

        XCTAssertTrue(ended)
        #if os(macOS) || os(visionOS)
        XCTAssertFalse(TransferSessionConfiguration.usesBackgroundSession)
        XCTAssertEqual(returned.value, .unrecognized)
        XCTAssertEqual(asked.value, 0)
        #else
        XCTAssertTrue(TransferSessionConfiguration.usesBackgroundSession)
        XCTAssertEqual(returned.value, .deferred)
        XCTAssertEqual(asked.value, 1)
        #endif
    }

    /// The public API forwards to the internal entry with the live dependencies and the platform's kind of session.
    ///
    /// - Given: another SDK's identifier, and one with this client's prefix and the hash of a bucket that no client or
    ///   transfer of the process has, and whose store is missing
    /// - When:
    ///    - the public API handles each
    /// - Then:
    ///    - the first gives `.unrecognized`; the second `.deferred` where transfers run on a background session, once
    ///      the live lookup finds no store, and `.unrecognized` on macOS and visionOS
    ///
    func testThePublicAPIForwardsWithTheLiveDependencies() async {
        let unknown = TransferScope(bucket: "bucket-\(UUID().uuidString.lowercased())", region: "us-east-1").sessionIdentifier

        let foreign = await AmplifyS3Client.handleBackgroundEvents(identifier: "com.example.photos.uploads")
        let result = await AmplifyS3Client.handleBackgroundEvents(identifier: unknown)

        XCTAssertEqual(foreign, .unrecognized)
        #if os(macOS) || os(visionOS)
        XCTAssertEqual(result, .unrecognized)
        #else
        XCTAssertEqual(result, .deferred)
        #endif
    }

    /// The internal entry's default lookup is the store lookup the public API uses: it finds the bucket of a client of
    /// the process in the registry.
    ///
    /// - Given: a client of the bucket, registered in the test's registry, and no store
    /// - When:
    ///    - a call handles the bucket's events through the internal entry with its default lookup, as on a platform of
    ///      background sessions; once it waits, the session reports the end of the events
    /// - Then:
    ///    - the call waits on a coordinator of the bucket, and returns `.handled`
    ///
    func testTheInternalEntrysDefaultLookupIsTheStoreLookup() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        let dependencies = harness.dependencies
        let returned = Locked<S3BackgroundEventsResult?>(nil)

        Task {
            let result = await AmplifyS3Client.handleBackgroundEvents(
                identifier: TransferScope.test.sessionIdentifier,
                dependencies: dependencies,
                usesBackgroundSession: true
            )
            returned.update { $0 = result }
        }
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertNotNil(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let ended = await waitUntil { returned.value != nil }

        XCTAssertTrue(ended)
        XCTAssertEqual(returned.value, .handled)
        withExtendedLifetime(client) {}
    }

    /// The internal entry's default lookup, which the public API uses, waits out another connection's lock on the
    /// bucket's store for longer than `bucketInfo(forBackgroundSessionIdentifier:)` does, so a store that a connection
    /// rebuilding its WAL's index holds past a tenth of a second still gives the call its bucket.
    ///
    /// - Given: no client or transfer of the bucket, whose store is in WAL mode with its `-wal` and `-shm`, as an app
    ///   killed while the store was open leaves it; a connection in exclusive locking mode, on a thread of its own,
    ///   reads the store, so that it keeps every other connection out, and closes 0.3 s later
    /// - When:
    ///    - a call handles the bucket's events through the internal entry with its default lookup, as on a platform of
    ///      background sessions; once it waits, the session reports their end
    /// - Then:
    ///    - the call waits on a coordinator of the bucket, and returns `.handled`
    ///
    func testTheDefaultLookupWaitsOutALockOnTheBucketsStore() async throws {
        let scope = TransferScope(bucket: "bucket-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let base = try makeTemporaryDirectory(for: self)
        let open = SQLiteTransferStore(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self), homeDirectory: testHome)
        try await open.upsert(.make("upload"))
        let path = TransferStoreLocation(scope: scope, baseDirectory: base).storeFile.path
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(atPath: open.location.storeFile.path + suffix, toPath: path + suffix)
        }
        await open.close()
        let held = Locked(false)
        // A thread, not a task: under the test plan's strict pool, tasks would run one after another.
        Thread {
            guard let holder = try? Connection(path), (try? holder.execute("PRAGMA locking_mode = EXCLUSIVE")) != nil,
                  (try? holder.scalar("SELECT count(*) FROM meta")) != nil else {
                return
            }
            held.update { $0 = true }
            Thread.sleep(forTimeInterval: 0.3)
            withExtendedLifetime(holder) {}
        }.start()
        let holding = await waitUntil { held.value }
        XCTAssertTrue(holding)
        let transport = FakeTransport()
        let registry = CoordinatorRegistry()
        let dependencies = ClientDependencies.test(
            registry: registry,
            baseDirectory: base,
            transport: transport,
            makeStore: { _, _ in InMemoryTransferStore(mode: .persistent) }
        )
        let returned = Locked<S3BackgroundEventsResult?>(nil)

        Task {
            let result = await AmplifyS3Client.handleBackgroundEvents(
                identifier: scope.sessionIdentifier,
                dependencies: dependencies,
                usesBackgroundSession: true
            )
            returned.update { $0 = result }
        }
        let waiting = await registry.coordinator(of: scope, onceWaiting: 1)
        XCTAssertNotNil(waiting)
        transport.emit(.finishedBackgroundEvents)
        let ended = await waitUntil { returned.value != nil }

        XCTAssertTrue(ended)
        XCTAssertEqual(returned.value, .handled)
    }

    // MARK: - The session

    /// A call whose store's records are out of reach opens no session: the session's tasks would have no transfer to go
    /// to, so their ends would be dropped, and the drain after the call would cancel the rest. It returns `.deferred`,
    /// and they wait until a session opens, as a later launch that can read the store opens one.
    ///
    /// - Given: no client, and in turn a store whose file another process holds, which keeps its records in memory, and
    ///   one whose records can't be read
    /// - When:
    ///    - a call handles the bucket's events
    /// - Then:
    ///    - it returns `.deferred`, with no session opened and nothing armed on the clock, and its coordinator then
    ///      drains
    ///
    func testACallWhoseStoreIsOutOfReachOpensNoSession() async throws {
        let stores: [(name: String, make: @Sendable () -> any TransferStore)] = [
            ("in memory", { InMemoryTransferStore(mode: .memoryOnly) }),
            ("unreadable", { UnreadableTransferStore() })
        ]
        for store in stores {
            let harness = CoordinatorHarness { _, _ in store.make() }

            let handled = await BackgroundEventsCall(with: harness.dependencies).value()

            XCTAssertEqual(handled, .deferred, store.name)
            XCTAssertEqual(harness.transport.openCount, 0, store.name)
            let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
            XCTAssertTrue(drained, store.name)
            // The wait for the opening armed the wake; the drain cancels it.
            XCTAssertEqual(harness.clock.deadlines, [], store.name)
        }
    }

    /// A call whose store's records are out of reach still handles the events of a session this launch's transfers
    /// opened.
    ///
    /// - Given: a client whose store keeps its records in memory, as one whose file another process holds, and whose
    ///   transfer's task runs, so the session is open
    /// - When:
    ///    - a call handles the bucket's events, and once it waits, the session reports their end
    /// - Then:
    ///    - the call waits on that coordinator and its one session, and returns `.handled`
    ///
    func testACallWhoseStoreIsOutOfReachHandlesTheEventsOfASessionOpenAlready() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [transfer.tag()])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === transfer.coordinator)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.openCount, 1)
        withExtendedLifetime(client) {}
    }

    /// A call whose store's records are out of reach still handles the events of a session this launch's transfers are
    /// opening.
    ///
    /// - Given: a client whose store keeps its records in memory, as one whose file another process holds, and whose
    ///   transfer's task waits for the session, whose opening is held
    /// - When:
    ///    - a call handles the bucket's events; then the opening goes; once the call waits, the session reports the end
    ///      of the events
    /// - Then:
    ///    - the call waits for the opening, then for the end, on that coordinator and its one session, and returns
    ///      `.handled`
    ///
    func testACallWhoseStoreIsOutOfReachHandlesTheEventsOfASessionOpening() async throws {
        let openGate = Gate()
        addTeardownBlock {
            Task { await openGate.open() }
        }
        let harness = CoordinatorHarness(transport: FakeTransport(openGate: openGate))
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        let opening = await waitFor { await transfer.coordinator.isOpeningSession }
        XCTAssertTrue(opening)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waitingForTheOpening = await waitFor { await transfer.coordinator.openingWaiterCount == 1 }
        XCTAssertTrue(waitingForTheOpening)
        await openGate.open()
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === transfer.coordinator)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.openCount, 1)
        withExtendedLifetime(client) {}
    }

    /// A store that couldn't be read when the bucket's transfers first read it is read again by a later call: once it
    /// can be read, the call opens the session, links the earlier launch's task and handles the events.
    ///
    /// - Given: a store that can't be opened yet, as before the device's first unlock, holding an upload saved in
    ///   progress whose PUT the session still runs; a client of the bucket, whose list then returns nothing
    /// - When:
    ///    - a call handles the bucket's events; the store becomes one that can be opened, and a second call handles
    ///      them; once it waits, the PUT completes and the session reports the end of the events; the transfers are
    ///      listed
    /// - Then:
    ///    - the first call returns `.deferred`, with no session opened; the second returns `.handled`, after one read
    ///      of the store, on one session, where the upload adopted its PUT, with no task made, and saved its completed
    ///      record; the list has the upload, completed
    ///
    func testACallReadsAStoreThatWasOutOfReachAgainOnceItCanBeRead() async throws {
        let locked = Locked(true)
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription])
        let harness = try ReattachHarness(for: self, store: RecordingTransferStore(locked: locked), transport: transport)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient()
        let listedWhileLocked = try await client.listTransfers()

        let first = await BackgroundEventsCall(with: harness.dependencies).value()
        let openedWhileLocked = harness.transport.openCount
        locked.update { $0 = false }
        let second = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === client.coordinator())
        harness.transport.emit(.completed(earlierTag("upload-1"), uploaded(headers: ["ETag": "\"etag-1\""])))
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await second.value()
        let saved = await harness.store.log
        let listed = try await client.listTransfers()

        XCTAssertEqual(listedWhileLocked.map(\.transferID), [])
        XCTAssertEqual(first, .deferred)
        XCTAssertEqual(openedWhileLocked, 0)
        XCTAssertEqual(handled, .handled)
        let loads = await harness.store.loadCount
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(harness.transport.openCount, 1)
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag("upload-1")])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(saved, ["upsert 4 completed"])
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
    }

    /// Once a read gives the store's records, the store is no longer out of reach: a call after the system closed the
    /// session opens it again.
    ///
    /// - Given: a store that can't be opened yet, as before the device's first unlock, and a client of the bucket,
    ///   whose list then returns nothing
    /// - When:
    ///    - the store becomes one that can be opened, and the client lists again, which reads the store and opens the
    ///      session; the system invalidates the session; a call handles the bucket's events, and once it waits, the
    ///      session reports their end
    /// - Then:
    ///    - the call waits on the client's coordinator, on a second session, never two live, and returns `.handled`
    ///
    func testACallOpensTheSessionAgainOnceTheStoreWasRead() async throws {
        let locked = Locked(true)
        let harness = try ReattachHarness(for: self, store: RecordingTransferStore(locked: locked))
        let client = try harness.makeClient()
        let listedWhileLocked = try await client.listTransfers()
        locked.update { $0 = false }
        _ = try await client.listTransfers()
        let openedByTheList = harness.transport.openCount
        harness.transport.emit(.invalidated)
        await client.coordinator().barrier()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === client.coordinator())
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(listedWhileLocked.map(\.transferID), [])
        XCTAssertEqual(openedByTheList, 1)
        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        withExtendedLifetime(client) {}
    }

    /// A call whose session can't open, as in an app extension, handles no events: it returns `.deferred` without
    /// waiting, since none could come.
    ///
    /// - Given: no client, in an app extension's process
    /// - When:
    ///    - a call handles the bucket's events
    /// - Then:
    ///    - it returns `.deferred`, with no session opened and nothing armed on the clock, and its coordinator then
    ///      drains
    ///
    func testACallWhoseSessionCantOpenHandlesNoEvents() async throws {
        let harness = CoordinatorHarness()
        var dependencies = harness.dependencies
        dependencies.bundle = .shareExtension

        let handled = await BackgroundEventsCall(with: dependencies).value()

        XCTAssertEqual(handled, .deferred)
        XCTAssertEqual(harness.transport.openCount, 0)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        // The wait for the opening armed the wake; the drain cancels it.
        XCTAssertEqual(harness.clock.deadlines, [])
    }

    // MARK: - The coordinator

    /// After a relaunch in the background, before the app creates a client, the call builds the bucket's coordinator,
    /// which rebuilds a multipart upload from the store. The upload's calls wait for credentials; once a client of the
    /// bucket is created, it binds, and the remaining parts start, signed with its credentials.
    ///
    /// - Given: no client, and a multipart upload of three parts saved in progress, with part 1 stored, of which S3 has
    ///   part 1
    /// - When:
    ///    - a call handles the bucket's events, and the session reports their end; then a client of the bucket is
    ///      created
    /// - Then:
    ///    - while the call waits, no client is bound to the coordinator and the upload's ListParts waits for
    ///      credentials, with nothing sent; the call returns `.handled`, and the coordinator stays, with no lease,
    ///      since the upload keeps it; once the client is created, ListParts of `mpu-1` is sent, and parts 2 and 3
    ///      start, their URLs signed with the client's key
    ///
    func testAfterAHeadlessRelaunchARegisteredClientBindsAndTheRemainingPartsStart() async throws {
        let partSize = MultipartFixture.partSize
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload("upload-1", of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [PartRecord(transferID: TransferID("upload-1"), number: 1, size: partSize, eTag: "\"etag-1\"")]
        )
        harness.s3.always("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: false, parts: [S3ClientTypes.Part(eTag: "\"etag-1\"", partNumber: 1, size: Int(partSize))])
        }

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        let bound = await coordinator.liveBoundContexts
        let waitingForCredentials = await coordinator.effectsWaitingForContext
        XCTAssertTrue(bound.isEmpty)
        XCTAssertEqual(waitingForCredentials, 1)
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(harness.transport.madeTags, [])
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()
        XCTAssertEqual(handled, .handled)
        await coordinator.quiesce()
        let afterCall = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertTrue(afterCall.coordinator === coordinator)
        XCTAssertEqual(afterCall.leaseCount, 0)
        XCTAssertFalse(afterCall.isInvalidating)

        let client = try harness.makeClient(accessKeyId: "AKIDLATECLIENT")
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.inputs("ListParts", as: ListPartsInput.self).map(\.uploadId), ["mpu-1"])
        let remaining: Set = [earlierTag("upload-1", part: 2), earlierTag("upload-1", part: 3)]
        XCTAssertEqual(Set(harness.transport.madeTags), remaining)
        XCTAssertEqual(Set(harness.transport.resumedTags), remaining)
        XCTAssertEqual(credentials(harness.transport), ["AKIDLATECLIENT", "AKIDLATECLIENT"])
        withExtendedLifetime(client) {}
    }

    /// A relaunch for a `cacheIdentifier`'s session waits for a client with that identifier: the saved upload's calls
    /// take no credentials of the bucket's other clients, another user's or one with no identifier, and a client with
    /// the identifier, created later, signs them.
    ///
    /// - Given: clients of the bucket with the `cacheIdentifier` "user-b" and with none, and a multipart upload of three
    ///   parts saved in progress in the store of "user-a", with part 1 stored, of which S3 has part 1
    /// - When:
    ///    - a call handles the events of user-a's session, and the session reports their end; then a client of the
    ///      bucket with "user-a" is created
    /// - Then:
    ///    - while the call waits, no client is bound to user-a's coordinator and the upload's ListParts waits for
    ///      credentials, with nothing sent; the call returns `.handled`, still with nothing sent or made; once user-a's
    ///      client is created, ListParts of `mpu-1` is sent, and parts 2 and 3 start, signed with that client's key
    ///      alone
    ///
    func testACacheIdentifiersSessionWaitsForAClientWithThatIdentifier() async throws {
        let partSize = MultipartFixture.partSize
        let userA = TransferScope(bucket: "my-app-bucket", region: "us-east-1", cacheIdentifier: "user-a")
        let harness = try ReattachHarness(for: self, storeScope: userA)
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload("upload-1", of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [PartRecord(transferID: TransferID("upload-1"), number: 1, size: partSize, eTag: "\"etag-1\"")]
        )
        harness.s3.always("ListParts") { (_: ListPartsInput) in
            ListPartsOutput(isTruncated: false, parts: [S3ClientTypes.Part(eTag: "\"etag-1\"", partNumber: 1, size: Int(partSize))])
        }
        let clientB = try harness.makeClient(accessKeyId: "AKIDCLIENTB", options: AmplifyS3ClientOptions(cacheIdentifier: "user-b"))
        let shared = try harness.makeClient(accessKeyId: "AKIDSHARED")

        let call = BackgroundEventsCall(of: userA, with: harness.dependencies, knowing: [userA])
        let waiting = await harness.registry.coordinator(of: userA, onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        let bound = await coordinator.liveBoundContexts
        let waitingForCredentials = await coordinator.effectsWaitingForContext
        XCTAssertTrue(bound.isEmpty)
        XCTAssertEqual(waitingForCredentials, 1)
        XCTAssertEqual(harness.s3.operations, [])
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()
        await coordinator.quiesce()
        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertEqual(harness.transport.madeTags, [])

        let clientA = try harness.makeClient(accessKeyId: "AKIDCLIENTA", options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"))
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.inputs("ListParts", as: ListPartsInput.self).map(\.uploadId), ["mpu-1"])
        let remaining: Set = [earlierTag("upload-1", part: 2), earlierTag("upload-1", part: 3)]
        XCTAssertEqual(Set(harness.transport.madeTags), remaining)
        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTA", "AKIDCLIENTA"])
        withExtendedLifetime((clientA, clientB, shared)) {}
    }

    /// A call that leases the bucket while its coordinator drains builds a successor, which waits for the predecessor's
    /// session to be invalid before it opens its own, so one identifier never has two live sessions.
    ///
    /// - Given: a client whose transfer finished, then released, so its coordinator drains, with its session's
    ///   invalidation held, and stores that hold their files
    /// - When:
    ///    - a call handles the bucket's events; then the predecessor's session is invalidated; then the successor's
    ///      session reports the end of the events
    /// - Then:
    ///    - the call's lease built a successor that holds the predecessor's signal and waits for it, with no second
    ///      session opened; once the predecessor's session is invalid, the successor opens its own and the call waits,
    ///      with never two sessions live; on the report it returns `.handled`
    ///
    func testACallThatBuildsASuccessorWaitsForItsPredecessorsSession() async throws {
        let invalidationGate = Gate()
        addTeardownBlock {
            Task { await invalidationGate.open() }
        }
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate)) { _, _ in
            InMemoryTransferStore(mode: .persistent)
        }
        var client: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(client).submit(harness.machine())
        _ = try await first.handle.value
        client = nil
        let invalidating = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(invalidating)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let built = await waitUntil { harness.registry.state(of: .test)?.coordinator !== first.coordinator }
        XCTAssertTrue(built)
        let successor = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let predecessor = await successor.predecessor
        let signal = try XCTUnwrap(predecessor)
        let waitsForIt = await waitUntil { signal.waiterCount > 0 }
        XCTAssertTrue(waitsForIt)
        XCTAssertEqual(harness.transport.openCount, 1)
        await invalidationGate.open()
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === successor)
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
    }

    /// The bound ends a call's wait for a successor's opening that waits for a draining predecessor's session: the call
    /// returns at 20 s, and the successor's reattach and opening go on after it, keeping the successor until they end.
    ///
    /// - Given: a client whose transfer finished, then released, so its coordinator drains, with its session's
    ///   invalidation held past 20 s, and stores that hold their files
    /// - When:
    ///    - a call handles the bucket's events, building a successor; the clock reaches 20 s; then the predecessor's
    ///      session is invalidated
    /// - Then:
    ///    - at 20 s the call returns `.handled`, with no second session opened, though the successor's store is still
    ///      to be read; once the predecessor's session is invalid, the successor opens its own, with never two live,
    ///      and then drains
    ///
    func testTheBoundEndsAWaitForADrainingPredecessorsSession() async throws {
        let invalidationGate = Gate()
        addTeardownBlock {
            Task { await invalidationGate.open() }
        }
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate)) { _, _ in
            InMemoryTransferStore(mode: .persistent)
        }
        var client: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(client).submit(harness.machine())
        _ = try await first.handle.value
        client = nil
        let invalidating = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(invalidating)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let built = await waitUntil { harness.registry.state(of: .test)?.coordinator !== first.coordinator }
        XCTAssertTrue(built)
        let successor = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let opening = await waitFor { await successor.openingWaiterCount == 1 }
        XCTAssertTrue(opening)
        harness.clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.openCount, 1)
        let loading = await successor.reattach
        XCTAssertEqual(loading, .loading)
        await invalidationGate.open()
        let opened = await waitUntil { harness.transport.openCount == 2 }
        XCTAssertTrue(opened)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    /// The call joins the coordinator a client holds, with a lease of its own, and leaves it to the client.
    ///
    /// - Given: a client that holds the bucket's coordinator, whose session isn't open yet
    /// - When:
    ///    - a call handles the bucket's events, and once it waits, the session reports their end
    /// - Then:
    ///    - while it waits, the call's lease is a second one of the client's coordinator, the one session that opened
    ///      is its, and the client is bound; after the call returns `.handled`, the client's lease is all that is left,
    ///      and the coordinator is live
    ///
    func testTheCallJoinsTheCoordinatorAClientHolds() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 2)
        XCTAssertEqual(harness.transport.openCount, 1)
        let bound = await coordinator.liveBoundContexts
        XCTAssertEqual(bound.count, 1)
        XCTAssertTrue(bound.first === client.core.context)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertTrue(state.coordinator === coordinator)
        XCTAssertEqual(state.leaseCount, 1)
        XCTAssertFalse(state.isInvalidating)
        withExtendedLifetime(client) {}
    }

    /// A coordinator the call built drains once the call's lease goes, when nothing else holds it: a paused upload
    /// with no handle waits in the store.
    ///
    /// - Given: no client, and an upload saved paused
    /// - When:
    ///    - a call handles the bucket's events, which end
    /// - Then:
    ///    - the call returns `.handled`; then the coordinator leaves the registry and its one session is invalidated,
    ///      and the paused record stays in the store, unwritten
    ///
    func testTheCoordinatorDrainsAfterTheCallWhenNothingElseHoldsIt() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: local, state: .paused)])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertNotNil(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.openCount, 1)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        let log = await harness.store.log
        XCTAssertEqual(log, [])
        let saved = try await harness.store.load()
        XCTAssertEqual(saved.map(\.record.state), [.paused])
    }

    /// A call waiting for the end of the events keeps its coordinator from draining, even with no lease, and the drain
    /// is decided again once the wait ends.
    ///
    /// - Given: no client, and a coordinator of the bucket built by a lease, whose `handleBackgroundEvents(startedAt:)`
    ///   waits
    /// - When:
    ///    - the lease goes, and then the session reports the end of the events
    /// - Then:
    ///    - with no lease left, the coordinator isn't draining while the call waits; once the end comes, the call
    ///      returns `.handled` and the coordinator drains
    ///
    func testAWaitingCallKeepsItsCoordinatorFromDraining() async throws {
        let harness = try ReattachHarness(for: self)
        let registry = harness.registry
        let environment = CoordinatorEnvironment(harness.dependencies)
        let lease = registry.lease(.test) { predecessor in
            TransferCoordinator(scope: .test, environment: environment, predecessor: predecessor, registry: registry)
        }
        let coordinator = lease.coordinator
        let returned = Locked<S3BackgroundEventsResult?>(nil)
        Task {
            let result = await coordinator.handleBackgroundEvents(startedAt: harness.coordinators.clock.now())
            returned.update { $0 = result }
        }
        let waiting = await registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)

        lease.release()
        await coordinator.barrier()
        let state = try XCTUnwrap(registry.state(of: .test))
        XCTAssertEqual(state.leaseCount, 0)
        XCTAssertFalse(state.isInvalidating)
        harness.transport.emit(.finishedBackgroundEvents)

        let ended = await waitUntil { returned.value != nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(returned.value, .handled)
        let drained = await waitUntil { registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
    }

    // MARK: - Helpers

    /// The access key ID each made task's presigned URL names, in the order the tasks were made.
    private func credentials(_ transport: FakeTransport) -> [String] {
        transport.madeRequests.map { request in
            let credential = queryItems(of: request.upload?.request.url)["X-Amz-Credential"] ?? ""
            return String(credential.prefix { $0 != "/" })
        }
    }
}
