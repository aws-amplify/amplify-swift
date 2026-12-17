//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// How a coordinator uses its transport: it opens its session with its scope's staging directory, in the stores' base
/// directory, never in an app extension, and on the URLSession transport in production; it keeps no session that was
/// invalid as it opened, and deletes the staged file of a download whose completion is stale.
final class TransferCoordinatorTransportTests: XCTestCase {

    /// The coordinator opens its session with its scope's staging directory, in the client's base directory, held by
    /// the coordinator's staging lock, which the session's delegate takes through it as it stages a download or a
    /// response body.
    ///
    /// - Given: a client whose base directory is a temporary one
    /// - When:
    ///    - it submits a transfer, which opens the session
    /// - Then:
    ///    - the transport was asked once, with `<base>/<hash16>/` for the default bucket and region, which nothing has
    ///      created, held by the coordinator's staging lock
    ///
    func testTheSessionOpensWithTheScopesStagingDirectory() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let harness = CoordinatorHarness()
        var dependencies = harness.dependencies
        dependencies.baseDirectory = base
        let client = try AmplifyS3Client.test(dependencies: dependencies)

        let transfer = client.submit(harness.machine())
        await transfer.coordinator.quiesce()

        let staging = StagingDirectory(scope: .test, baseDirectory: base)
        XCTAssertEqual(harness.transport.stagingDirectories, [staging])
        XCTAssertTrue(harness.transport.stagingDirectories.first?.lock === transfer.coordinator.stagingLock)
        XCTAssertEqual(staging.url, base.appendingPathComponent("2fb793783d5b04bc", isDirectory: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.url.path))
    }

    /// A client given no base directory stages in the stores' default one, so staging moves with the store: under
    /// Caches on tvOS, which keeps only purgeable data, and under Application Support elsewhere.
    ///
    /// - Given: dependencies with no base directory, as the live ones have
    /// - When:
    ///    - a coordinator environment is built from them, and gives a scope's staging directory
    /// - Then:
    ///    - it is `<default base directory>/<hash16>/`, in the directory of the scope's store, which on tvOS is
    ///      `<Caches>/amplify-s3/`; and finding it creates nothing
    ///
    func testTheLiveStagingDirectoryIsInTheStoresBaseDirectory() throws {
        var dependencies = CoordinatorHarness().dependencies
        dependencies.baseDirectory = nil
        let base = TransferStoreLocation.defaultBaseDirectory
        let expected = base.appendingPathComponent(TransferScope.photos.hash16, isDirectory: true)
        let existed = FileManager.default.fileExists(atPath: expected.path)

        let staging = CoordinatorEnvironment(dependencies).stagingDirectory(.photos)

        XCTAssertEqual(staging.url, expected)
        XCTAssertEqual(staging.url.deletingLastPathComponent().path, TransferStoreLocation(scope: .photos, baseDirectory: base).directory.path)
        #if os(tvOS)
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        XCTAssertEqual(staging.url.path, caches.appendingPathComponent("amplify-s3/\(TransferScope.photos.hash16)").path)
        #endif
        XCTAssertEqual(FileManager.default.fileExists(atPath: expected.path), existed)
    }

    /// In an app extension, a transfer fails with `.configuration` and no session opens.
    ///
    /// - Given: a client whose process's main bundle is an `.appex`
    /// - When:
    ///    - it submits a transfer
    /// - Then:
    ///    - the transfer fails with `.configuration`, naming the limitation, and a failed final snapshot; its machine
    ///      never started; the transport opened no session and made no task
    ///
    func testATransferInAnAppExtensionFailsWithoutASession() async throws {
        let harness = CoordinatorHarness()
        var dependencies = harness.dependencies
        dependencies.bundle = .shareExtension
        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let machine = harness.machine()

        let transfer = client.submit(machine)

        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the transfer to fail")
        } catch {
            assertAppExtensionRefusal(error)
        }
        XCTAssertEqual(transfer.handle.snapshot.state, .failed)
        XCTAssertEqual(harness.log.lines(for: machine.id), [])
        XCTAssertEqual(harness.transport.openCount, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    /// An app extension's transfer is refused before it starts, so the limitation is what it reports, whatever its
    /// credentials.
    ///
    /// - Given: a client in an app extension whose credentials provider fails, and a persisted transfer that presigns
    /// - When:
    ///    - it submits the transfer
    /// - Then:
    ///    - the transfer fails with `.configuration`, not `.credentials`; its machine never started, so nothing was
    ///      presigned or written, and no store was built
    ///
    func testAnAppExtensionsTransferIsRefusedBeforeItStarts() async throws {
        let storesMade = Locked(0)
        let harness = CoordinatorHarness { _, _ in
            storesMade.update { $0 += 1 }
            return InMemoryTransferStore(mode: .persistent)
        }
        var dependencies = harness.dependencies
        dependencies.bundle = .shareExtension
        let client = try AmplifyS3Client.test(
            dependencies: dependencies,
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        let machine = harness.machine(persists: true, presigns: true)

        let transfer = client.submit(machine, persisted: true)

        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the transfer to fail")
        } catch {
            assertAppExtensionRefusal(error)
        }
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.log.lines(for: machine.id), [])
        XCTAssertEqual(storesMade.value, 0)
        XCTAssertEqual(harness.transport.openCount, 0)
    }

    /// A watch app built with a WatchKit extension runs its transfers: that extension is the watch app's own process.
    ///
    /// - Given: a client whose process's main bundle is a WatchKit extension's `.appex`
    /// - When:
    ///    - it submits a transfer
    /// - Then:
    ///    - the session opens, and the transfer succeeds
    ///
    func testAWatchKitExtensionRunsTransfers() async throws {
        let harness = CoordinatorHarness(transport: .completingEveryTask())
        var dependencies = harness.dependencies
        dependencies.bundle = .watchKitExtension
        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let machine = harness.machine()

        _ = try await client.submit(machine).handle.value

        XCTAssertEqual(harness.transport.openCount, 1)
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1", "completed 1 200"])
    }

    /// A process is an app extension when its main bundle is an `.appex`, unless it is a WatchKit extension.
    ///
    /// - Given: the bundles of an iOS app and its share extension, a Mac app and its extension, a watch app's WatchKit
    ///   extension and its widget extension, and a command-line tool
    /// - When:
    ///    - each is checked, with its extension point when it has one
    /// - Then:
    ///    - the `.appex` bundles are app extensions, in any case and with no extension point read, but for the
    ///      WatchKit extension
    ///
    func testAnAppExtensionsBundleIsAnAppex() {
        let watchApp = "/private/var/containers/Bundle/Application/6F9619FF/Photos WatchKit App.app"
        let bundles: [(path: String, extensionPoint: String?, isAppExtension: Bool)] = [
            ("/private/var/containers/Bundle/Application/6F9619FF/Photos.app", nil, false),
            ("/private/var/containers/Bundle/Application/6F9619FF/Photos.app/PlugIns/Share.appex", "com.apple.share-services", true),
            ("/Applications/Photos.app", nil, false),
            ("/Applications/Photos.app/Contents/PlugIns/Share.APPEX", nil, true),
            (BundleFacts.watchKitExtension.bundleURL.path, "com.apple.watchkit", false),
            ("\(watchApp)/PlugIns/Widgets.appex", "com.apple.widgetkit-extension", true),
            ("/usr/local/bin", nil, false)
        ]
        for bundle in bundles {
            let facts = BundleFacts(bundleURL: URL(fileURLWithPath: bundle.path, isDirectory: true), extensionPoint: bundle.extensionPoint)
            XCTAssertEqual(facts.isAppExtension, bundle.isAppExtension, bundle.path)
        }
    }

    /// A bundle's extension point is read from its Info.plist's `NSExtension` dictionary, which holds dictionaries of
    /// its own, so a watch app's WatchKit extension is told from a share extension.
    ///
    /// - Given: the Info.plist of a WatchKit extension and of a share extension, each with `NSExtensionAttributes`, of
    ///   an app, and none
    /// - When:
    ///    - each is read, with an `.appex` bundle for the extensions
    /// - Then:
    ///    - the extension points are `com.apple.watchkit`, `com.apple.share-services`, none and none; only the share
    ///      extension is an app extension
    ///
    func testTheExtensionPointIsReadFromTheInfoPlist() {
        let appex = URL(fileURLWithPath: "/Applications/Photos.app/PlugIns/Extension.appex", isDirectory: true)
        let app = URL(fileURLWithPath: "/Applications/Photos.app", isDirectory: true)
        let watchKit: [String: Any] = [
            "CFBundleIdentifier": "com.example.photos.watchkitapp.watchkitextension",
            "NSExtension": [
                "NSExtensionAttributes": ["WKAppBundleIdentifier": "com.example.photos.watchkitapp"],
                "NSExtensionPointIdentifier": "com.apple.watchkit"
            ] as [String: Any]
        ]
        let share: [String: Any] = [
            "NSExtension": [
                "NSExtensionAttributes": ["NSExtensionActivationRule": "TRUEPREDICATE"],
                "NSExtensionMainStoryboard": "MainInterface",
                "NSExtensionPointIdentifier": "com.apple.share-services"
            ] as [String: Any]
        ]
        let cases: [(BundleFacts, String?, Bool)] = [
            (BundleFacts(bundleURL: appex, info: watchKit), "com.apple.watchkit", false),
            (BundleFacts(bundleURL: appex, info: share), "com.apple.share-services", true),
            (BundleFacts(bundleURL: app, info: ["CFBundleIdentifier": "com.example.photos"]), nil, false),
            (BundleFacts(bundleURL: app, info: nil), nil, false)
        ]
        for (facts, extensionPoint, isAppExtension) in cases {
            XCTAssertEqual(facts.extensionPoint, extensionPoint, facts.bundleURL.path)
            XCTAssertEqual(facts.isAppExtension, isAppExtension, facts.bundleURL.path)
        }
    }

    /// The live dependencies run transfers on URLSession, and check the process's own bundle.
    ///
    /// - Given: the live dependencies
    /// - When:
    ///    - their transport and bundle are read
    /// - Then:
    ///    - the transport is `LiveTransport`, and the bundle is the main bundle's
    ///
    func testTheLiveDependenciesUseURLSessionAndTheMainBundle() {
        XCTAssertTrue(ClientDependencies.live.transport is LiveTransport)
        XCTAssertEqual(ClientDependencies.live.bundle, BundleFacts(bundleURL: Bundle.main.bundleURL))
    }

    /// A coordinator runs a transfer on the URLSession transport: it resumes the task the transport made, and the
    /// task's completion reaches the machine.
    ///
    /// - Given: a client whose transport is `LiveTransport` on the stub, which answers the test machine's PUT with 200
    /// - When:
    ///    - the client submits a transfer, and once it completes is released
    /// - Then:
    ///    - the transfer succeeds after its machine saw the task made and completed with 200; the stub got one request,
    ///      with the transfer user agent; nothing is left in the staging directory; and the coordinator drains, which
    ///      invalidates the session
    ///
    func testACoordinatorRunsATransferOnTheLiveTransport() async throws {
        try skipIfURLProtocolStubsCantAnswer()
        let base = try makeTemporaryDirectory(for: self)
        let harness = CoordinatorHarness()
        var dependencies = harness.dependencies
        dependencies.baseDirectory = base
        dependencies.transport = LiveTransport(makeConfiguration: StubURLProtocol.configuration(for:))
        var client: AmplifyS3Client? = try AmplifyS3Client.test(dependencies: dependencies)
        let machine = harness.machine()
        let url = try XCTUnwrap(URL(string: "https://my-app-bucket.s3.amazonaws.com/public/test.txt?attempt=1"))
        StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag\""]))

        let transfer = try XCTUnwrap(client).submit(machine)
        let result = try await transfer.handle.value

        XCTAssertEqual(result.item.path, "public/test.txt")
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1", "completed 1 200"])
        let received = StubURLProtocol.received(at: url)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.request.value(forHTTPHeaderField: "User-Agent"), TransferUserAgent.value)
        let staging = StagingDirectory(scope: .test, baseDirectory: base).url.path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? [], [])

        client = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime(client) {}
    }

    /// A session the system invalidates as it opens is not kept, so the next transfer opens a new one.
    ///
    /// - Given: a transport whose first session reports `.invalidated` before it is returned, as one the system
    ///   invalidates at once would, and a coordinator that applies the report while the session is still opening
    /// - When:
    ///    - a transfer is submitted, which opens that session, and then another
    /// - Then:
    ///    - the first transfer fails with the closing session's error and makes no task; the second opens a second
    ///      session, the only one live, and succeeds
    ///
    func testASessionInvalidAsItOpensIsNotKept() async throws {
        let fake = FakeTransport.completingEveryTask()
        let returned = Gate()
        let harness = CoordinatorHarness(transport: fake)
        var dependencies = harness.dependencies
        dependencies.transport = InvalidatedAtOpenTransport(fake: fake, returned: returned)
        let client = try AmplifyS3Client.test(dependencies: dependencies)

        let first = client.submit(harness.machine())
        let reported = await waitUntil { fake.openCount == 1 && fake.liveSessionCount == 0 }
        XCTAssertTrue(reported)
        await first.coordinator.barrier()
        let isOpening = await first.coordinator.isOpeningSession
        XCTAssertTrue(isOpening)
        await returned.open()

        do {
            _ = try await first.handle.value
            XCTFail("Expected the first transfer to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer stopped because this bucket's transfer session closed.",
                suggestion: "Start the transfer again."
            ))
        }
        let second = client.submit(harness.machine())
        _ = try await second.handle.value

        XCTAssertEqual(harness.log.lines(for: first.id), ["start", "failed 1"])
        XCTAssertEqual(fake.openCount, 2)
        XCTAssertEqual(fake.madeTags, [second.tag()])
        XCTAssertEqual(fake.liveSessionCount, 1)
        XCTAssertEqual(fake.twoLiveViolations, 0)
    }

    /// A task that the system's invalidation of the session left running ends as a disconnection, so its transfer
    /// retries on a new session: URLSession reports every task's end before the invalidation, so such a task was made
    /// as the session invalidated, and never ends.
    ///
    /// - Given: two running transfers, one of whose tasks ended, with a jitter of one half
    /// - When:
    ///    - the system invalidates the session
    /// - Then:
    ///    - the other transfer's attempt fails with `NSURLErrorBackgroundSessionWasDisconnected`; after its backoff its
    ///      next attempt runs on a second session, the only one live, and the transfer completes
    ///
    func testATaskASystemInvalidationLeftRunningIsRetried() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let finished = client.submit(harness.machine())
        let running = client.submit(harness.machine())
        await running.coordinator.quiesce()
        harness.transport.emit(.completed(finished.tag(), response(200)))
        _ = try await finished.handle.value

        harness.transport.emit(.invalidated)
        await running.coordinator.barrier()

        XCTAssertEqual(harness.log.lines(for: running.id), ["start", "created 1", "completed 1 error -997"])
        harness.clock.advance(by: seconds(0.25))
        let retried = await waitUntil { harness.log.lines(for: running.id).last == "created 2" }
        guard retried else {
            return XCTFail("The second attempt didn't start: \(harness.log.lines(for: running.id))")
        }
        harness.transport.emit(.completed(running.tag(2), response(200)))
        _ = try await running.handle.value
        XCTAssertEqual(harness.log.lines(for: finished.id), ["start", "created 1", "completed 1 200"])
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
    }

    /// A task asked of the session before the system's invalidation of it was applied, and made after, ends as a
    /// disconnection too, and is cancelled: it may be on the invalidated session, where it never ends.
    ///
    /// - Given: a transfer whose task the session makes, then holds, as the system invalidates the session
    /// - When:
    ///    - the invalidation is applied, and only then the task's creation
    /// - Then:
    ///    - the attempt fails with `NSURLErrorBackgroundSessionWasDisconnected`, and its task is cancelled; after its
    ///      backoff the next attempt runs on a second session, and the transfer completes
    ///
    func testATaskMadeAsTheSessionInvalidatedIsRetried() async throws {
        let fake = FakeTransport()
        let made = Gate()
        let harness = CoordinatorHarness(transport: fake)
        var dependencies = harness.dependencies
        dependencies.transport = HeldFirstTaskTransport(fake: fake, made: made)
        let client = try AmplifyS3Client.test(dependencies: dependencies)
        let transfer = client.submit(harness.machine())
        let isMade = await waitUntil { fake.madeTags == [transfer.tag()] }
        XCTAssertTrue(isMade)

        fake.emit(.invalidated)
        await transfer.coordinator.barrier()
        await made.open()
        _ = await waitUntil { harness.log.lines(for: transfer.id).count == 3 }

        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "completed 1 error -997"])
        XCTAssertEqual(fake.cancelledTags, [transfer.tag()])
        harness.clock.advance(by: seconds(0.25))
        let retried = await waitUntil { harness.log.lines(for: transfer.id).last == "created 2" }
        guard retried else {
            return XCTFail("The second attempt didn't start: \(harness.log.lines(for: transfer.id))")
        }
        fake.emit(.completed(transfer.tag(2), response(200)))
        _ = try await transfer.handle.value
        XCTAssertEqual(fake.openCount, 2)
        XCTAssertEqual(fake.twoLiveViolations, 0)
    }

    /// A download's staged file is deleted when its completion is stale, and when its machine doesn't take the file.
    ///
    /// - Given: a transfer whose first attempt's task is live, and two staged files
    /// - When:
    ///    - a completion of an attempt that isn't live arrives, carrying the first file, and then the live attempt's,
    ///      carrying the second, which the test machine, shaped like an upload, doesn't take
    /// - Then:
    ///    - the machine sees only the live completion; once the coordinator's blocking-I/O queue has run, both files
    ///      are deleted
    ///
    func testAStaleOrUntakenStagedFileIsDeleted() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        await transfer.coordinator.quiesce()
        let directory = try makeTemporaryDirectory(for: self)
        let stale = directory.appendingPathComponent("stale.download", isDirectory: false)
        let live = directory.appendingPathComponent("live.download", isDirectory: false)
        try Data("stale".utf8).write(to: stale)
        try Data("live".utf8).write(to: live)

        harness.transport.emit(.completed(transfer.tag(2), response(200, file: stale)))
        harness.transport.emit(.completed(transfer.tag(), response(200, file: live)))
        _ = try await transfer.handle.value
        await transfer.coordinator.blockingIO.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "completed 1 200"])
    }

    /// A caller of a shared opening that succeeded, but whose session is gone or replaced by the time it resumes,
    /// throws the closing session's error on a live coordinator, not the error of one that is stopping.
    ///
    /// - Given: two callers of one opening, the second resuming on an executor that holds it, and either a session
    ///   that reports `.invalidated` as it opens or one the system invalidates once the first caller has it
    /// - When:
    ///    - the opening ends, the first caller is done, another call begins a newer opening, and only then does the
    ///      second caller resume
    /// - Then:
    ///    - in both orders the second caller throws `.unknown`, saying the transfer session closed
    ///
    func testALateCallerOfAnOpeningWhoseSessionWentThrowsTheClosingError() async throws {
        guard #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *) else {
            throw XCTSkip("Holding a task's resumption needs a task executor.")
        }
        for invalidatesAsItOpens in [true, false] {
            let fake = FakeTransport.completingEveryTask()
            let transport = HeldOpeningsTransport(fake: fake, invalidatesAsItOpens: invalidatesAsItOpens)
            var dependencies = CoordinatorHarness(transport: fake).dependencies
            dependencies.transport = transport
            let coordinator = TransferCoordinator(
                scope: .test,
                environment: CoordinatorEnvironment(dependencies),
                predecessor: nil,
                registry: CoordinatorRegistry()
            )
            addTeardownBlock { coordinator.inbox.finish() }
            let resumption = HeldTaskExecutor()

            let first = Task { try await coordinator.ensureSession() }
            _ = await waitFor { await coordinator.isOpeningSession }
            let late = Task(executorPreference: resumption) { try await coordinator.ensureSession() }
            // Its start, then the opening's result, which it now awaits; the next job is its resumption.
            _ = await waitUntil { resumption.ranCount == 2 }
            resumption.hold()
            if invalidatesAsItOpens {
                _ = await waitUntil { fake.openCount == 1 && fake.liveSessionCount == 0 }
                await coordinator.barrier()
            }
            await transport.first.open()
            let firstResult = await first.result
            if invalidatesAsItOpens {
                XCTAssertNil(try? firstResult.get())
            } else {
                XCTAssertNotNil(try? firstResult.get())
                fake.emit(.invalidated)
                await coordinator.barrier()
            }
            let isHeld = await waitUntil { resumption.heldCount == 1 }
            guard isHeld else {
                throw XCTSkip("This runtime resumes an awaited task's caller on its actor, so the order can't be held.")
            }
            let newer = Task { try await coordinator.ensureSession() }
            _ = await waitFor { await coordinator.isOpeningSession }
            resumption.release()

            do {
                _ = try await late.value
                XCTFail("Expected the late caller to throw")
            } catch {
                assertS3Error(error, ExpectedS3Error(
                    caseName: "unknown",
                    description: "The transfer stopped because this bucket's transfer session closed.",
                    suggestion: "Start the transfer again."
                ))
            }
            await transport.second.open()
            _ = try await newer.value
        }
    }

    private func assertAppExtensionRefusal(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        assertS3Error(error, ExpectedS3Error(
            caseName: "configuration",
            description: "This process is an app extension, and AmplifyS3Client does not support transfers from app "
                + "extensions.",
            suggestion: "Start the transfer from the containing app."
        ), file: file, line: line)
    }
}

/// A transport whose first session reports `.invalidated` before `openSession` returns it, as a session the system
/// invalidates at once would, and is then held until `returned` opens.
private struct InvalidatedAtOpenTransport: TransferTransport {
    let fake: FakeTransport
    let returned: Gate

    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        let session = try await fake.openSession(for: scope, staging: staging, events: events)
        if fake.openCount == 1 {
            fake.emit(.invalidated)
            await returned.wait()
        }
        return session
    }
}

/// A transport whose first session holds each task it makes until `made` opens.
private struct HeldFirstTaskTransport: TransferTransport {
    let fake: FakeTransport
    let made: Gate

    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        let session = try await fake.openSession(for: scope, staging: staging, events: events)
        return fake.openCount == 1 ? HeldTaskSession(base: session, made: made) : session
    }
}

/// A session that holds each task it makes until `made` opens.
private struct HeldTaskSession: TransferSession {
    let base: any TransferSession
    let made: Gate

    var keepsEarlierLaunchesTasks: Bool {
        base.keepsEarlierLaunchesTasks
    }

    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask {
        let task = try await base.makeTask(for: request, tag: tag)
        await made.wait()
        return task
    }

    func allTasks() async -> [SessionTask] {
        await base.allTasks()
    }

    func invalidateAndCancel() {
        base.invalidateAndCancel()
    }
}

/// A transport whose first session waits for `first` before it is returned, reporting `.invalidated` before that if
/// `invalidatesAsItOpens`, and whose later sessions wait for `second`.
private struct HeldOpeningsTransport: TransferTransport {
    let fake: FakeTransport
    let invalidatesAsItOpens: Bool
    let first = Gate()
    let second = Gate()

    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        let session = try await fake.openSession(for: scope, staging: staging, events: events)
        guard fake.openCount == 1 else {
            await second.wait()
            return session
        }
        if invalidatesAsItOpens {
            fake.emit(.invalidated)
        }
        await first.wait()
        return session
    }
}

/// A task executor that runs each job on a serial queue of its own, and holds the jobs it is given between `hold()`
/// and `release()`, so a test can resume a task that awaits something only once others have run.
///
/// - Note: `@unchecked Sendable`: `isHolding`, `held` and `ran` are only touched while holding `lock`.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
private final class HeldTaskExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "HeldTaskExecutor")
    private var isHolding = false
    private var held: [UnownedJob] = []
    private var ran = 0

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        lock.lock()
        guard !isHolding else {
            held.append(job)
            lock.unlock()
            return
        }
        lock.unlock()
        run(job)
    }

    func hold() {
        lock.lock()
        isHolding = true
        lock.unlock()
    }

    /// Runs the held jobs, and every later one.
    func release() {
        lock.lock()
        isHolding = false
        let jobs = held
        held = []
        lock.unlock()
        jobs.forEach(run)
    }

    /// The jobs that ran to their end.
    var ranCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return ran
    }

    var heldCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return held.count
    }

    private func run(_ job: UnownedJob) {
        queue.async {
            job.runSynchronously(on: self.asUnownedTaskExecutor())
            self.lock.lock()
            self.ran += 1
            self.lock.unlock()
        }
    }
}
