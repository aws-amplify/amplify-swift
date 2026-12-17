//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferCoordinatorTests: XCTestCase {

    /// Submits, commands, effect results and a drain apply in the order they reached the inbox.
    ///
    /// - Given: a transport whose session open is held by a gate, and that completes every task it resumes
    /// - When:
    ///    - a client submits two transfers, pauses, resumes and cancels the first, and is released
    ///    - then the session opens
    /// - Then:
    ///    - before the session opens, the first transfer has seen start, pause, resume and cancel, in that order, and
    ///      its handle has the cancellation; the second has seen only its start; three start effects are in flight, and
    ///      the coordinator is not draining (the second transfer alone keeps it; the interleaving-C test in
    ///      `TransferCoordinatorDrainTests` shows that an effect alone does)
    ///    - afterwards, the first transfer's two late tasks are cancelled and never resumed, the second transfer
    ///      completes, and the coordinator drains
    ///
    func testInputsApplyInInboxOrderUnderInterleaving() async throws {
        let openGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(openGate: openGate))
        var client: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(client).submit(harness.machine())
        let second = try XCTUnwrap(client).submit(harness.machine())
        first.handle.send(.pause)
        first.handle.send(.resume)
        first.handle.send(.cancel)
        client = nil
        let coordinator = first.coordinator
        await coordinator.barrier()

        XCTAssertEqual(harness.log.lines(for: first.id), ["start", "pause", "resume", "cancel"])
        XCTAssertEqual(harness.log.lines(for: second.id), ["start"])
        let effects = await coordinator.effectCount
        XCTAssertEqual(effects, 3)
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        do {
            _ = try await first.handle.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }

        await openGate.open()
        _ = try await second.handle.value
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.log.lines(for: first.id), ["start", "pause", "resume", "cancel"])
        XCTAssertEqual(harness.log.lines(for: second.id), ["start", "created 1", "completed 1 200"])
        XCTAssertEqual(Set(harness.transport.madeTags), [first.tag(1), first.tag(2), second.tag(1)])
        XCTAssertEqual(harness.transport.resumedTags, [second.tag(1)])
        XCTAssertEqual(Set(harness.transport.cancelledTags), [first.tag(1), first.tag(2)])
        withExtendedLifetime(client) {}
    }

    /// Every client's first lease of a scope binds its context, which the coordinator holds weakly.
    ///
    /// - Given: two clients
    /// - When:
    ///    - each leases the default scope twice, and then the second is released
    /// - Then:
    ///    - both got one coordinator, it has two leases, and it bound each client's context once, in lease order;
    ///      after the release only the first context is bound
    ///
    func testEveryClientsFirstLeaseOfAScopeBindsItsContext() async throws {
        let harness = CoordinatorHarness()
        let first = try harness.makeClient()
        var second: AmplifyS3Client? = try harness.makeClient()
        let coordinator = first.coordinator()
        XCTAssertTrue(first.coordinator() === coordinator)
        XCTAssertTrue(try XCTUnwrap(second).coordinator() === coordinator)
        XCTAssertTrue(try XCTUnwrap(second).coordinator() === coordinator)
        await coordinator.barrier()

        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 2)
        var bound = await coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(bound, [ObjectIdentifier(first.core.context), ObjectIdentifier(try XCTUnwrap(second).core.context)])

        second = nil
        await coordinator.barrier()
        bound = await coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(bound, [ObjectIdentifier(first.core.context)])
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        withExtendedLifetime(second) {}
    }

    /// A second submit of a transfer's ID fails its own handle, and the first transfer carries on.
    ///
    /// - Given: a running transfer
    /// - When:
    ///    - another transfer with its ID is submitted
    /// - Then:
    ///    - the second handle fails with the duplicate-ID error and a failed snapshot; the first transfer is still in
    ///      progress, and its machine saw only its own events
    ///
    func testASecondSubmitOfATransfersIDFailsAndTheFirstCarriesOn() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let machine = harness.machine()
        let first = client.submit(machine)
        await first.coordinator.quiesce()
        let duplicate = client.submit(machine)
        do {
            _ = try await duplicate.handle.value
            XCTFail("Expected the duplicate to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer could not start because another transfer has its ID.",
                suggestion: "Start the transfer again."
            ))
        }
        XCTAssertEqual(duplicate.handle.snapshot.state, .failed)

        await first.coordinator.quiesce()
        XCTAssertEqual(first.handle.snapshot, .inProgress(0))
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1"])
        let count = await first.coordinator.transferCount
        XCTAssertEqual(count, 1)
    }

    /// The coordinator holds a transfer's handle and operation weakly, and a persisted transfer whose handle is gone
    /// still runs.
    ///
    /// - Given: a persisted transfer submitted with a handle and an operation that nothing else holds
    /// - When:
    ///    - the coordinator takes it in, and later its task completes
    /// - Then:
    ///    - both are released while the transfer runs, and it completes and is forgotten
    ///
    func testHandlesAndOperationsAreHeldWeakly() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let machine = harness.machine()
        weak var weakHandle: TransferHandle<S3UploadResult>?
        weak var weakOperation: S3Operation<S3UploadResult>?
        do {
            let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
            let operation = S3Operation(handle: handle)
            weakHandle = handle
            weakOperation = operation
            // Persisted: one that isn't is cancelled once its handle is gone.
            let request = TransferRequest(
                id: machine.id,
                machine: machine,
                handle: handle,
                operation: operation,
                context: client.core.context,
                isPersisted: true
            )
            coordinator.inbox.yield(.submit(request))
        }
        await coordinator.quiesce()
        XCTAssertNil(weakHandle)
        XCTAssertNil(weakOperation)
        var count = await coordinator.transferCount
        XCTAssertEqual(count, 1)

        harness.transport.emit(.completed(TaskTag(transfer: machine.id, part: 0, attempt: 1), response(200)))
        await coordinator.quiesce()
        count = await coordinator.transferCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1", "completed 1 200"])
    }

    /// A transfer that isn't persisted is cancelled once its handle is gone: `listTransfers` never returns it, so
    /// nothing could get its result.
    ///
    /// - Given: a running transfer that isn't persisted, whose handle only the test holds
    /// - When:
    ///    - the test lets go of the handle
    /// - Then:
    ///    - its machine is told to cancel, its task is cancelled, and the coordinator forgets it
    ///
    func testATransferThatIsNotPersistedIsCancelledOnceItsHandleIsGone() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let machine = harness.machine()
        var handle: TransferHandle<S3UploadResult>? = TransferHandle(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: try XCTUnwrap(handle), context: client.core.context)
        await coordinator.quiesce()
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1"])

        handle = nil
        await coordinator.quiesce()

        let count = await coordinator.transferCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "created 1", "cancel"])
        XCTAssertEqual(harness.transport.cancelledTags, [TaskTag(transfer: machine.id, part: 0, attempt: 1)])
    }

    /// A transfer's terminal result reaches its handle only after its writes are saved (T3), and a command that comes
    /// after its machine finished never reaches the machine (T2).
    ///
    /// - Given: a successor coordinator whose predecessor hasn't finished, so its store writer waits, and a persisted
    ///   transfer
    /// - When:
    ///    - the transfer is submitted, cancelled and then paused, and later the predecessor finishes
    /// - Then:
    ///    - the machine saw the start and the cancel, not the pause; until the predecessor finishes the handle has no
    ///      result and the store nothing; afterwards the handle has the cancellation, with a cancelled final snapshot;
    ///      the store saved the cancelled record at the second revision, then deleted it once the handle had it
    ///
    func testATerminalResultReachesItsHandleOnlyAfterItsRecordIsSaved() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let context = try harness.makeClient().core.context
        let predecessor = InvalidationSignal()
        let coordinator = harness.makeCoordinator(predecessor: predecessor)
        let machine = harness.machine(persists: true)
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: handle, context: context, persisted: true)
        handle.send(.cancel)
        handle.send(.pause)
        await coordinator.barrier()
        XCTAssertEqual(harness.log.lines(for: machine.id), ["start", "cancel"])
        XCTAssertEqual(handle.snapshot.state, .inProgress)
        let before = try await store.load()
        XCTAssertTrue(before.isEmpty)

        predecessor.resolve()
        do {
            _ = try await handle.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
        XCTAssertEqual(handle.snapshot, .cancelled(0))
        await coordinator.quiesce()
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 inProgress", "upsert 2 cancelled", "delete"])
        let after = try await store.load()
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(harness.transport.cancelledTags, [TaskTag(transfer: machine.id, part: 0, attempt: 1)])
    }

    /// A terminal result waits for the acknowledgement of its transfer's latest write, not of an earlier one (T3).
    ///
    /// - Given: a successor coordinator whose predecessor hasn't finished, so its store writer waits, and a persisted
    ///   transfer that is submitted and cancelled, so its two writes wait
    /// - When:
    ///    - the first write's acknowledgement arrives, and then the second's
    /// - Then:
    ///    - after the first the handle has no result and one write is unacknowledged; after the second it has the
    ///      cancellation
    ///
    func testATerminalResultWaitsForItsTransfersLatestWrite() async throws {
        let harness = CoordinatorHarness { _, _ in InMemoryTransferStore(mode: .persistent) }
        let context = try harness.makeClient().core.context
        let predecessor = InvalidationSignal()
        let coordinator = harness.makeCoordinator(predecessor: predecessor)
        let machine = harness.machine(persists: true)
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: handle, context: context, persisted: true)
        handle.send(.cancel)
        await coordinator.barrier()
        var unacknowledged = await coordinator.pendingWrites
        XCTAssertEqual(unacknowledged, 2)

        // The writer waits for the predecessor, which never finishes, so these are the only acknowledgements.
        coordinator.inbox.yield(.persisted(StoreToken(transfer: machine.id, write: 1)))
        await coordinator.barrier()
        unacknowledged = await coordinator.pendingWrites
        XCTAssertEqual(unacknowledged, 1)
        XCTAssertEqual(handle.snapshot.state, .inProgress)

        coordinator.inbox.yield(.persisted(StoreToken(transfer: machine.id, write: 2)))
        await coordinator.barrier()
        XCTAssertEqual(handle.snapshot, .cancelled(0))
        do {
            _ = try await handle.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
    }

    /// Events of a task that is no longer the transfer's are dropped (T5).
    ///
    /// - Given: a running transfer that is paused and resumed, so its first task is cancelled and a second runs
    /// - When:
    ///    - the first task reports progress and success, and the second reports progress
    /// - Then:
    ///    - the machine saw only the second task's progress, and the handle shows it
    ///
    func testEventsOfAStaleAttemptAreDropped() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        await transfer.coordinator.quiesce()
        transfer.handle.send(.pause)
        transfer.handle.send(.resume)
        await transfer.coordinator.quiesce()

        harness.transport.emit(.progress(transfer.tag(1), bytes: 90, total: 100))
        harness.transport.emit(.completed(transfer.tag(1), response(200)))
        harness.transport.emit(.progress(transfer.tag(2), bytes: 40, total: 100))
        await transfer.coordinator.quiesce()

        XCTAssertEqual(
            harness.log.lines(for: transfer.id),
            ["start", "created 1", "pause", "resume", "created 2", "progress 2 40"]
        )
        XCTAssertEqual(transfer.handle.snapshot, .inProgress(40))
        XCTAssertEqual(harness.transport.cancelledTags, [transfer.tag(1)])
    }

    /// A task the machine doesn't resume when it arrives is cancelled.
    ///
    /// - Given: a transfer whose start effect waits for the session to open
    /// - When:
    ///    - it is paused, and then the session opens and the task is made
    /// - Then:
    ///    - the paused machine didn't resume the task, so the coordinator cancelled it; the handle shows the pause
    ///
    func testATaskTheMachineDoesNotResumeIsCancelled() async throws {
        let openGate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(openGate: openGate))
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        transfer.handle.send(.pause)
        await openGate.open()
        await transfer.coordinator.quiesce()

        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "pause", "created 1"])
        XCTAssertEqual(harness.transport.madeTags, [transfer.tag(1)])
        XCTAssertEqual(harness.transport.resumedTags, [])
        XCTAssertEqual(harness.transport.cancelledTags, [transfer.tag(1)])
        XCTAssertEqual(transfer.handle.snapshot, .paused(0))
    }

    /// A transfer that finishes with a task still running has the task cancelled, even if its machine didn't ask.
    ///
    /// - Given: a running transfer whose machine leaves its task to the coordinator when it finishes
    /// - When:
    ///    - it is cancelled
    /// - Then:
    ///    - its handle has the cancellation, and the coordinator cancelled the task
    ///
    func testFinishingCancelsTheTasksATransferLeftRunning() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(cancelsItsTasks: false))
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [transfer.tag()])

        transfer.handle.send(.cancel)
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "cancel"])
        XCTAssertEqual(harness.transport.cancelledTags, [transfer.tag()])
    }

    /// An attempt's task starts with the URL the coordinator presigned for it, with the credentials of the client that
    /// submitted the transfer.
    ///
    /// - Given: two clients with static credentials of their own, the first bound to the scope first, and a transfer
    ///   whose machine presigns each attempt
    /// - When:
    ///    - the second client submits it
    /// - Then:
    ///    - the machine got the URL, then its task; the task's request is a URL for a PUT of the key on the default
    ///      bucket's host, signed with the second client's access key, not the first's, and valid for 50 minutes
    ///
    func testAnAttemptStartsWithTheURLItsTransferPresigned() async throws {
        let harness = CoordinatorHarness()
        let first = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: TestCredentialsProvider(accessKeyId: "AKIDFIRST")
        )
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies)
        let coordinator = first.coordinator()
        let transfer = client.submit(harness.machine(presigns: true))
        XCTAssertTrue(transfer.coordinator === coordinator)
        await transfer.coordinator.quiesce()
        let bound = await coordinator.liveBoundContexts.map(ObjectIdentifier.init)
        XCTAssertEqual(bound, [ObjectIdentifier(first.core.context), ObjectIdentifier(client.core.context)])

        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "presigned 1", "created 1"])
        guard case .upload(let request, _)? = harness.transport.madeRequests.first, let url = request.url else {
            return XCTFail("Expected an upload task: \(harness.transport.madeRequests)")
        }
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "my-app-bucket.s3.us-east-1.amazonaws.com")
        XCTAssertEqual(components.percentEncodedPath, "/public/test.txt")
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        // The SDK's GET presign adds the `Bucket` and `Key` items; a PUT's has neither.
        XCTAssertNil(query["Bucket"], "\(url)")
        XCTAssertNil(query["Key"], "\(url)")
        XCTAssertEqual(query["X-Amz-Expires"], "3000")
        XCTAssertEqual(query["X-Amz-Credential"]?.hasPrefix("AKIDEXAMPLE/"), true, "\(query)")
        XCTAssertNotNil(query["X-Amz-Signature"])
    }

    /// A failed presign fails the transfer with the error its call maps to, and no task is made.
    ///
    /// - Given: a client whose credentials provider throws, and a transfer whose machine presigns each attempt
    /// - When:
    ///    - it is submitted
    /// - Then:
    ///    - the machine heard that the presign failed, no task was made, and the handle fails with `.credentials`, the
    ///      provider's error underneath, and a failed final snapshot
    ///
    func testAFailedPresignFailsTheTransferWithItsMappedError() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        let transfer = client.submit(harness.machine(presigns: true))
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the presign to fail")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "credentials",
                description: "The credentials provider could not provide credentials.",
                suggestion: "Check the credentials provider passed to AmplifyS3Client, or the resolver set in configureClient; "
                    + "the underlying error is the one it threw."
            ))
            XCTAssertTrue((error as? S3Error)?.underlyingError is FixtureError, "\(error)")
        }
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "presign failed 1"])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(transfer.handle.snapshot.state, .failed)
    }

    /// An attempt whose task ends after its URL expired, as one that waited in URLSession's queue does, is presigned
    /// again at once, however often, and never counts.
    ///
    /// - Given: a transfer whose machine presigns each attempt, so the coordinator records when each URL expires
    /// - When:
    ///    - five attempts in a row end with S3's 403 "Request has expired", each 3,001 s after its URL was presigned,
    ///      and then the sixth succeeds
    /// - Then:
    ///    - each expiry is presigned again and its task made at once, with no backoff, and the transfer completes
    ///
    func testAnAttemptThatOutlivedItsURLIsPresignedAgainUncounted() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(presigns: true))
        let expired = response(403, body: S3Responses.errorXML(code: "AccessDenied", message: "Request has expired"))
        await transfer.coordinator.quiesce()
        for attempt in 1 ... 5 {
            harness.clock.advance(by: seconds(3_001))
            harness.transport.emit(.completed(transfer.tag(attempt), expired))
            await transfer.coordinator.quiesce()
            guard harness.log.lines(for: transfer.id).last == "created \(attempt + 1)" else {
                return XCTFail("Expiry \(attempt) wasn't presigned again at once: \(harness.log.lines(for: transfer.id))")
            }
        }
        harness.transport.emit(.completed(transfer.tag(6), response(200)))
        _ = try await transfer.handle.value

        let attempts = (1 ... 5).flatMap { ["presigned \($0)", "created \($0)", "completed \($0) 403"] }
        XCTAssertEqual(
            harness.log.lines(for: transfer.id),
            ["start"] + attempts + ["presigned 6", "created 6", "completed 6 200"]
        )
        let ticks = await transfer.coordinator.tickCount
        XCTAssertEqual(ticks, 0)
    }

    /// An expiry within its URL's lifetime keeps the old rule, so a device clock far behind S3's can't loop: the first
    /// is presigned again at once, and the later ones count.
    ///
    /// - Given: a transfer whose machine presigns each attempt, with a jitter of one half
    /// - When:
    ///    - each attempt ends with S3's 403 "Request has expired" a second after its URL was presigned
    /// - Then:
    ///    - the first expiry is presigned again at once; the next three are retried after 0.25 s, 0.5 s and 1 s; the
    ///      fifth attempt fails the transfer with `.accessDenied` and S3's 403
    ///
    func testAnExpiryWithinItsURLsLifetimeFailsAtTheFifthAttempt() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(presigns: true))
        let expired = response(403, body: S3Responses.errorXML(code: "AccessDenied", message: "Request has expired"))
        await transfer.coordinator.quiesce()
        harness.clock.advance(by: seconds(1))
        harness.transport.emit(.completed(transfer.tag(1), expired))
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.log.lines(for: transfer.id).last, "created 2")

        for (attempt, backoff) in zip(2 ... 4, [0.25, 0.5, 1]) {
            harness.clock.advance(by: seconds(1))
            harness.transport.emit(.completed(transfer.tag(attempt), expired))
            await transfer.coordinator.barrier()
            let wakeDeadline = await transfer.coordinator.wakeDeadline
            XCTAssertEqual(wakeDeadline, harness.clock.now() + seconds(backoff), "after attempt \(attempt)")
            XCTAssertEqual(harness.log.lines(for: transfer.id).last, "completed \(attempt) 403")
            harness.clock.advance(by: seconds(backoff))
            let retried = await waitUntil { harness.log.lines(for: transfer.id).last == "created \(attempt + 1)" }
            XCTAssertTrue(retried, "attempt \(attempt + 1)")
            await transfer.coordinator.quiesce()
        }
        harness.clock.advance(by: seconds(1))
        harness.transport.emit(.completed(transfer.tag(5), expired))
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the fifth attempt to fail the transfer")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "accessDenied", "\(error)")
            XCTAssertEqual((error as? S3Error)?.statusCode, 403)
        }
        XCTAssertEqual(harness.transport.madeTags, (1 ... 5).map { transfer.tag($0) })
    }

    /// A transfer outlasts a network drop of a minute: a lost or missing connection has its own budget of 1 + 9
    /// attempts, whose backoffs wait half to all of each bound.
    ///
    /// - Given: a running transfer, with a jitter of one half
    /// - When:
    ///    - its first attempt loses its connection, and the next eight find none, each after the backoff before it
    ///    - then the tenth attempt succeeds
    /// - Then:
    ///    - each attempt is retried after 0.375, 0.75, 1.5, 3, 6, 12, 15, 15 and 15 s, and the transfer completes
    ///
    func testATransferOutlastsANetworkDrop() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine())
        await transfer.coordinator.quiesce()
        let backoffs: [TimeInterval] = [0.375, 0.75, 1.5, 3, 6, 12, 15, 15, 15]
        for (index, backoff) in backoffs.enumerated() {
            let attempt = index + 1
            let error = URLError(attempt == 1 ? .networkConnectionLost : .notConnectedToInternet)
            harness.transport.emit(.completed(transfer.tag(attempt), .failure(error)))
            await transfer.coordinator.barrier()
            let wakeDeadline = await transfer.coordinator.wakeDeadline
            XCTAssertEqual(wakeDeadline, harness.clock.now() + seconds(backoff), "after attempt \(attempt)")
            harness.clock.advance(by: seconds(backoff))
            let retried = await waitUntil { harness.log.lines(for: transfer.id).last == "created \(attempt + 1)" }
            guard retried else {
                return XCTFail("Attempt \(attempt + 1) didn't start: \(harness.log.lines(for: transfer.id))")
            }
            await transfer.coordinator.quiesce()
        }
        harness.transport.emit(.completed(transfer.tag(10), response(200)))
        _ = try await transfer.handle.value
        XCTAssertEqual(harness.transport.madeTags, (1 ... 10).map { transfer.tag($0) })
    }

    /// The coordinator dates every record it writes: created when the transfer was submitted, updated when written.
    ///
    /// - Given: a persisted transfer submitted at 5 s on the manual clock, whose dates are as many seconds after the
    ///   reference date
    /// - When:
    ///    - it writes its record on start, and again when it is cancelled at 7 s
    /// - Then:
    ///    - the first record was created and updated at 5 s; the second was created at 5 s and updated at 7 s; then the
    ///      record was deleted, once the handle had the result
    ///
    func testEveryRecordWriteCarriesItsTransfersDates() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        harness.clock.advance(to: seconds(5))
        let transfer = client.submit(harness.machine(persists: true), persisted: true)
        await transfer.coordinator.quiesce()
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.createdAt), [Date(timeIntervalSinceReferenceDate: 5)])
        XCTAssertEqual(saved.map(\.record.updatedAt), [Date(timeIntervalSinceReferenceDate: 5)])

        harness.clock.advance(to: seconds(7))
        transfer.handle.send(.cancel)
        await transfer.coordinator.quiesce()
        // The handle had the result, so the record is deleted; the writes before it carry the dates.
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 inProgress", "upsert 2 cancelled", "delete"])
        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.state), [.inProgress, .cancelled])
        XCTAssertEqual(upserts.map(\.createdAt), [Date(timeIntervalSinceReferenceDate: 5), Date(timeIntervalSinceReferenceDate: 5)])
        XCTAssertEqual(upserts.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 5), Date(timeIntervalSinceReferenceDate: 7)])
    }

    /// A coordinator's pump and store writer run at its own priority, whatever the priority of the call that built it.
    ///
    /// - Given: a coordinator built from a background-priority task, with a persisted transfer
    /// - When:
    ///    - its pump applies a barrier, and its writer builds its store for the transfer's first write
    /// - Then:
    ///    - both ran at `TransferCoordinator.taskPriority`, not at the background priority
    ///
    func testACoordinatorRunsAtItsOwnPriorityWhoeverBuiltIt() async throws {
        let priorities = Locked<[TaskPriority]>([])
        let harness = CoordinatorHarness { _, _ in
            priorities.update { $0.append(Task.currentPriority) }
            return InMemoryTransferStore()
        }
        let context = try harness.makeClient().core.context
        let built = Locked<TransferCoordinator?>(nil)
        Task.detached(priority: .background) {
            let coordinator = harness.makeCoordinator()
            built.update { $0 = coordinator }
        }
        // Polled, not awaited, so the background task isn't escalated before it builds the coordinator.
        let ready = await waitUntil { built.value != nil }
        XCTAssertTrue(ready)
        let coordinator = try XCTUnwrap(built.value)
        coordinator.inbox.yield(.barrier { priorities.update { $0.append(Task.currentPriority) } })
        let machine = harness.machine(persists: true)
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: handle, context: context, persisted: true)

        let recorded = await waitUntil { priorities.value.count == 2 }
        XCTAssertTrue(recorded)
        XCTAssertEqual(priorities.value, [TransferCoordinator.taskPriority, TransferCoordinator.taskPriority])
        withExtendedLifetime(handle) {}
    }

    /// `quiesce` returns only once no effect is in flight.
    ///
    /// - Given: a persisted transfer whose start effect waits for the session to open
    /// - When:
    ///    - a task quiesces the coordinator, and then the session opens
    /// - Then:
    ///    - the task is seen waiting while the effect is in flight, and returns after the session opens, with no effect
    ///      left and the record saved
    ///
    func testQuiesceWaitsForAnEffectInFlight() async throws {
        let openGate = Gate()
        let store = InMemoryTransferStore(mode: .persistent)
        let harness = CoordinatorHarness(transport: FakeTransport(openGate: openGate)) { _, _ in store }
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(persists: true), persisted: true)
        let quiesced = Counter()
        let quiescing = Task {
            await transfer.coordinator.quiesce()
            quiesced.increment()
        }
        let parked = await waitFor { await transfer.coordinator.settledWaiterCount == 1 }
        XCTAssertTrue(parked, "quiesce() should wait for the effect")
        let inFlight = await transfer.coordinator.effectCount
        XCTAssertEqual(inFlight, 1)
        XCTAssertEqual(quiesced.value, 0)

        await openGate.open()
        await quiescing.value
        let left = await transfer.coordinator.effectCount
        let unacknowledged = await transfer.coordinator.pendingWrites
        XCTAssertEqual(left, 0)
        XCTAssertEqual(unacknowledged, 0)
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [transfer.id])
    }

    /// `quiesce` returns only once the writer has acknowledged every write, even with no effect in flight.
    ///
    /// - Given: a successor coordinator whose predecessor hasn't finished, so its store writer waits, and a persisted
    ///   transfer that writes its record on start and starts no task
    /// - When:
    ///    - a task quiesces the coordinator, and then the predecessor finishes
    /// - Then:
    ///    - while the write waits no effect is in flight, but the coordinator isn't settled and the task is seen
    ///      waiting; once the predecessor finishes, the task returns with the write acknowledged and the record saved
    ///
    func testQuiesceWaitsForAWriteTheWriterHasNotAcknowledged() async throws {
        let store = InMemoryTransferStore(mode: .persistent)
        let harness = CoordinatorHarness { _, _ in store }
        let context = try harness.makeClient().core.context
        let predecessor = InvalidationSignal()
        let coordinator = harness.makeCoordinator(predecessor: predecessor)
        let machine = harness.machine(persists: true, startsTask: false)
        let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
        coordinator.submit(machine, handle: handle, context: context, persisted: true)
        let quiesced = Counter()
        let quiescing = Task {
            await coordinator.quiesce()
            quiesced.increment()
        }
        let parked = await waitFor { await coordinator.settledWaiterCount == 1 }
        XCTAssertTrue(parked, "quiesce() should wait for the write")
        let inFlight = await coordinator.effectCount
        let unacknowledged = await coordinator.pendingWrites
        let settled = await coordinator.isSettled
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(unacknowledged, 1)
        XCTAssertFalse(settled)
        XCTAssertEqual(quiesced.value, 0)

        predecessor.resolve()
        await quiescing.value
        let left = await coordinator.pendingWrites
        XCTAssertEqual(left, 0)
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.id), [machine.id])
        withExtendedLifetime(handle) {}
    }
}
