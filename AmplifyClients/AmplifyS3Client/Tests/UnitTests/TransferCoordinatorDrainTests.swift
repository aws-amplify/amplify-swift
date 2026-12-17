//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferCoordinatorDrainTests: XCTestCase {

    /// C1's negative control: with the drain the plan first drew, a client release racing a submit whose effect is in
    /// flight leaves two live sessions on one identifier and a handle that never finishes.
    ///
    /// - Given: the old shape (`LegacyDrainModel.swift`): the last release schedules the drain as an actor call that
    ///   checks for transfers, awaits a flush and then marks; effects aren't counted, and a session can open after the
    ///   mark. The first coordinator's pump, flush and start effect are each held by a gate
    /// - When:
    ///    - client A submits a transfer and is closed, so the drain runs before the queued submit, finds no transfer,
    ///      and waits for its flush
    ///    - the pump applies the submit, whose start effect waits; the flush ends, and the drain marks the coordinator
    ///      and finishes its inbox
    ///    - client B submits, to a fresh coordinator, which opens a session and finishes the transfer
    ///    - client A's start effect goes on
    /// - Then:
    ///    - it opens a second session on the identifier while B's is live and makes A's task there, whose start the
    ///      finished inbox drops, so A's handle never finishes
    ///
    func testC1TheOldDrainShapeLeavesTwoLiveSessionsAndAHungHandle() async throws {
        let transport = FakeTransport.completingEveryTask()
        let pump = Gate()
        let flush = Gate()
        let effect = Gate()
        let registry = LegacyRegistry(transport: transport) { index in
            index == 0 ? LegacyGates(pump: pump, flush: flush, effect: effect) : LegacyGates()
        }
        let clientA = LegacyClient(registry: registry)
        let (first, firstCoordinator) = clientA.upload()
        clientA.close()
        let atFlush = await waitUntil { firstCoordinator.probe.waitsForFlush }
        XCTAssertTrue(atFlush, "The drain should have found no transfer")

        await pump.open()
        let applied = await waitUntil { firstCoordinator.probe.appliedSubmits == 1 }
        XCTAssertTrue(applied)
        await flush.open()
        let marked = await waitUntil { registry.coordinatorCount == 0 }
        XCTAssertTrue(marked, "The drain should have marked the coordinator with the transfer in it")

        let clientB = LegacyClient(registry: registry)
        let (second, secondCoordinator) = clientB.upload()
        XCTAssertFalse(secondCoordinator === firstCoordinator)
        _ = try await second.value
        await effect.open()
        let madeLate = await waitUntil { transport.madeTags.count == 2 }
        XCTAssertTrue(madeLate, "A's start effect should make its task on a second session")

        XCTAssertEqual(transport.openCount, 2)
        XCTAssertEqual(transport.twoLiveViolations, 1)
        XCTAssertEqual(transport.liveSessionCount, 2)
        XCTAssertEqual(first.snapshot.state, .waiting)
        clientB.close()
    }

    /// C1's positive control: with the drain as an inbox input that in-flight effects refuse, the same race leaves one
    /// session, no hung handle and no leaked entry.
    ///
    /// - Given: a transport whose first session open is held by a gate and that completes every task
    /// - When:
    ///    - client A submits a transfer, whose start effect waits for the session, and is released, sending `.drain`
    ///      after the submit
    ///    - client B submits while that drain is pending; then the session opens
    ///    - both transfers finish, and client B is released
    /// - Then:
    ///    - the first drain was refused, B leased the same coordinator, both transfers completed, each handle with a
    ///      completed final snapshot, and the coordinator drained once, leaving no entry and no live session; one
    ///      session ever opened
    ///
    func testC1TheInboxDrainKeepsOneSessionAndFinishesEveryHandle() async throws {
        let openGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(openGate: openGate))
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(clientA).submit(harness.machine())
        clientA = nil
        await first.coordinator.barrier()
        let pending = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertFalse(pending.isInvalidating, "The drain should be refused while the start effect is in flight")
        XCTAssertEqual(pending.leaseCount, 0)

        var clientB: AmplifyS3Client? = try harness.makeClient()
        let second = try XCTUnwrap(clientB).submit(harness.machine())
        XCTAssertTrue(second.coordinator === first.coordinator)
        await openGate.open()
        _ = try await first.handle.value
        _ = try await second.handle.value
        XCTAssertEqual(first.handle.snapshot, .completed)
        XCTAssertEqual(second.handle.snapshot, .completed)
        await first.coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)

        clientB = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.openCount, 1)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(clientB) {}
    }

    /// C8: a successor that drains before its predecessor's session is invalid keeps the next coordinator waiting.
    ///
    /// - Given: a coordinator, C1, that opened a session and is draining, with its session's invalidation held
    /// - When:
    ///    - a client leases the scope, building successor C2, and is released, so C2 drains with no session of its own
    ///    - another client submits a transfer, building C3
    /// - Then:
    ///    - the entry stays C2's, invalidating, while C1's session is live, and C3 waits to open its session
    ///    - once C1's session is invalid, C2 resolves after it, C3 opens its session and its transfer completes; there
    ///      were never two live sessions, and once C1 and C2 have finished invalidating the entry is still C3's
    ///
    func testC8ASuccessorThatDrainsFirstKeepsTheNextCoordinatorWaiting() async throws {
        let invalidationGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate))
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(clientA).submit(harness.machine())
        _ = try await first.handle.value
        clientA = nil
        let firstDraining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(firstDraining)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)

        var clientB: AmplifyS3Client? = try harness.makeClient()
        let successor = try XCTUnwrap(clientB).coordinator()
        XCTAssertFalse(successor === first.coordinator)
        clientB = nil
        let successorDraining = await waitUntil {
            let state = harness.registry.state(of: .test)
            return state?.coordinator === successor && state?.isInvalidating == true
        }
        XCTAssertTrue(successorDraining)
        await successor.quiesce()
        XCTAssertEqual(harness.registry.coordinatorCount, 1)
        XCTAssertTrue(harness.registry.state(of: .test)?.coordinator === successor)

        let clientC = try harness.makeClient()
        let third = clientC.submit(harness.machine())
        XCTAssertFalse(third.coordinator === successor)
        let waiting = await waitFor { await third.coordinator.isOpeningSession }
        XCTAssertTrue(waiting)
        XCTAssertEqual(harness.transport.openCount, 1)

        await invalidationGate.open()
        _ = try await third.handle.value
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.transport.twoLiveViolations, 0)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)
        let finished = await waitFor {
            let firstPhase = await first.coordinator.phase
            let successorPhase = await successor.phase
            return firstPhase == .invalidated && successorPhase == .invalidated
        }
        XCTAssertTrue(finished, "C1 and C2 should finish invalidating")
        XCTAssertTrue(harness.registry.state(of: .test)?.coordinator === third.coordinator)
        XCTAssertEqual(harness.registry.coordinatorCount, 1)
        withExtendedLifetime((clientB, clientC)) {}
    }

    /// An effect in flight keeps the coordinator even when no transfer does (C1's interleaving C).
    ///
    /// - Given: a transport that holds every task it is asked to make, and a transfer whose start effect has opened the
    ///   session and waits for its task
    /// - When:
    ///    - the transfer is cancelled, so nothing else keeps the coordinator, and the client is released
    ///    - then the task is made
    /// - Then:
    ///    - the drain waited for the effect: the session stayed live until the task was made, the coordinator
    ///      cancelled the unwanted task, and then it drained; no task was made on a session being invalidated
    ///
    func testAnEffectInFlightKeepsTheCoordinatorWhenNoTransferDoes() async throws {
        let taskGate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(taskGate: taskGate))
        var client: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(client).submit(harness.machine())
        let waiting = await waitUntil { harness.transport.waitingTaskCount == 1 }
        XCTAssertTrue(waiting)
        transfer.handle.send(.cancel)
        client = nil
        await transfer.coordinator.barrier()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false, "The effect should keep the coordinator")
        XCTAssertEqual(harness.transport.liveSessionCount, 1)
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected the cancellation")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "cancelled")
        }

        await taskGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.madeTags, [transfer.tag()])
        XCTAssertEqual(harness.transport.cancelledTags, [transfer.tag()])
        XCTAssertEqual(harness.transport.resumedTags, [])
        XCTAssertEqual(harness.transport.tasksMadeOnInvalidSessions, 0)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(client) {}
    }

    /// A lease while a drain is pending revives the coordinator.
    ///
    /// - Given: a client whose transfer's start effect waits for the session, and which is then released, so its drain
    ///   is refused and pending
    /// - When:
    ///    - another client leases the scope, the session opens and the transfer completes
    /// - Then:
    ///    - the new client got the same coordinator, and once nothing keeps it, the stale drain leaves it live
    ///
    func testALeaseDuringTheDrainRevivesTheCoordinator() async throws {
        let openGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(openGate: openGate))
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(clientA).submit(harness.machine())
        clientA = nil
        await transfer.coordinator.barrier()
        let generation = try XCTUnwrap(harness.registry.state(of: .test)?.generation)

        let clientB = try harness.makeClient()
        XCTAssertTrue(clientB.coordinator() === transfer.coordinator)
        XCTAssertEqual(harness.registry.state(of: .test)?.generation, generation + 1)
        await openGate.open()
        _ = try await transfer.handle.value
        await transfer.coordinator.quiesce()

        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertFalse(state.isInvalidating)
        XCTAssertEqual(state.leaseCount, 1)
        let phase = await transfer.coordinator.phase
        XCTAssertEqual(phase, .live)
        withExtendedLifetime(clientB) {}
    }

    /// A drain that a lease and its release made stale is refused by its generation alone, with no lease left.
    ///
    /// - Given: a client whose running transfer refused its drain, at generation 1
    /// - When:
    ///    - in one step on the coordinator the transfer's task completes, and a second client leases the scope, submits
    ///      a transfer and is released, so the completion, the bind, the submit and a drain at generation 3 reach the
    ///      inbox in that order
    /// - Then:
    ///    - the completion's drain decision found no lease, and the stale generation alone kept the coordinator live:
    ///      the second transfer runs and completes, and then the coordinator drains
    ///
    func testAStaleDrainIsRefusedByItsGenerationWithNoLeaseLeft() async throws {
        let harness = CoordinatorHarness()
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(clientA).submit(harness.machine())
        let coordinator = first.coordinator
        await coordinator.quiesce()
        clientA = nil
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.generation, 1)

        let clientB = try Locked<AmplifyS3Client?>(harness.makeClient())
        let second = Locked<SubmittedTransfer?>(nil)
        let machine = harness.machine()
        coordinator.inbox.yield(.barrier {
            harness.transport.emit(.completed(first.tag(), response(200)))
            second.update { $0 = clientB.value?.submit(machine) }
            clientB.update { $0 = nil }
        })
        _ = try await first.handle.value
        let started = await waitUntil { harness.log.lines(for: machine.id).last == "created 1" }
        XCTAssertTrue(started, "\(harness.log.lines(for: machine.id))")
        await coordinator.quiesce()
        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertEqual(state.generation, 3)
        XCTAssertEqual(state.leaseCount, 0)
        XCTAssertFalse(state.isInvalidating)

        let transfer = try XCTUnwrap(second.value)
        harness.transport.emit(.completed(transfer.tag(), response(200)))
        _ = try await transfer.handle.value
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(clientA) {}
    }

    /// A drain refused for a running transfer is decided again when the transfer ends.
    ///
    /// - Given: a client with a running transfer, which is then released
    /// - When:
    ///    - the transfer's task completes
    /// - Then:
    ///    - the coordinator stayed live while the transfer ran, then drained: its session is invalid and its entry gone
    ///
    func testARefusedDrainIsDecidedAgainWhenTheTransferEnds() async throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(client).submit(harness.machine())
        await transfer.coordinator.quiesce()
        client = nil
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)

        harness.transport.emit(.completed(transfer.tag(), response(200)))
        _ = try await transfer.handle.value
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(client) {}
    }

    /// A coordinator holds its registry, so it still drains after the test, the registry's last other owner, lets go of
    /// it.
    ///
    /// - Given: a client on a registry only the test holds, with a running transfer
    /// - When:
    ///    - the client is released, so the drain is refused while the transfer runs
    ///    - the test lets go of the registry, and then the transfer's task completes
    /// - Then:
    ///    - the coordinator drains: it is invalidated, and no session is live
    ///
    func testACoordinatorDrainsAfterItsRegistryIsLetGo() async throws {
        let harness = CoordinatorHarness()
        var registry: CoordinatorRegistry? = CoordinatorRegistry()
        var client: AmplifyS3Client? = try { () throws -> AmplifyS3Client in
            var dependencies = harness.dependencies
            dependencies.registry = try XCTUnwrap(registry)
            return try AmplifyS3Client.test(dependencies: dependencies)
        }()
        let transfer = try XCTUnwrap(client).submit(harness.machine())
        let coordinator = transfer.coordinator
        await coordinator.quiesce()
        client = nil
        await coordinator.quiesce()
        XCTAssertEqual(registry?.state(of: .test)?.isInvalidating, false)
        XCTAssertEqual(registry?.state(of: .test)?.leaseCount, 0)

        registry = nil
        harness.transport.emit(.completed(transfer.tag(), response(200)))
        _ = try await transfer.handle.value
        let drained = await waitFor { await coordinator.phase == .invalidated }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime((client, registry)) {}
    }

    /// A cancel that a paused transfer's handle sends as it goes is applied, and its record saved, before the drain.
    ///
    /// - Given: a client's persisted transfer, paused, whose handle only a box holds
    /// - When:
    ///    - in one step on the coordinator the client is released, the handle sends a cancel, and the box lets go of
    ///      the handle, so the drain, the cancel and the handle's release reach the inbox in that order
    /// - Then:
    ///    - the machine heard the cancel, its record was saved before the store closed, and the coordinator drained
    ///
    func testACancelSentAsAPausedTransfersHandleGoesIsSavedBeforeTheDrain() async throws {
        let store = ScriptedTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let (coordinator, id, client, handle) = try await submitPausedTransfer(harness)
        coordinator.inbox.yield(.barrier {
            client.update { $0 = nil }
            handle.value?.send(.cancel)
            handle.update { $0 = nil }
        })

        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.log.lines(for: id), ["start", "created 1", "pause", "cancel"])
        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert \(id.stringValue) 1", "upsert \(id.stringValue) 2", "close"])
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
    }

    /// A resume that a paused transfer's handle sends as it goes runs the transfer before the coordinator drains.
    ///
    /// - Given: a client's persisted transfer, paused, whose handle only a box holds
    /// - When:
    ///    - in one step on the coordinator the client is released, the handle sends a resume, and the box lets go of
    ///      the handle
    ///    - later the resumed attempt's task completes
    /// - Then:
    ///    - the resume started a new attempt, which kept the coordinator live until it completed; the coordinator then
    ///      drained, after the completed record was saved
    ///
    func testAResumeSentAsAPausedTransfersHandleGoesRunsBeforeTheDrain() async throws {
        let store = ScriptedTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let (coordinator, id, client, handle) = try await submitPausedTransfer(harness)
        coordinator.inbox.yield(.barrier {
            client.update { $0 = nil }
            handle.value?.send(.resume)
            handle.update { $0 = nil }
        })

        let resumed = await waitUntil { harness.log.lines(for: id).last == "created 2" }
        XCTAssertTrue(resumed, "\(harness.log.lines(for: id))")
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        harness.transport.emit(.completed(TaskTag(transfer: id, part: 0, attempt: 2), response(200)))
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.log.lines(for: id), ["start", "created 1", "pause", "resume", "created 2", "completed 2 200"])
        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert \(id.stringValue) 1", "upsert \(id.stringValue) 2", "close"])
    }

    /// A drain refused for a paused transfer is decided again when its handle goes.
    ///
    /// - Given: a client with a paused persisted transfer whose handle is alive, which is then released
    /// - When:
    ///    - the handle is released
    /// - Then:
    ///    - the coordinator stayed live while the handle could resume the transfer, then drained
    ///
    func testARefusedDrainIsDecidedAgainWhenAPausedTransfersHandleGoes() async throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        // Persisted, so it waits in the store: one that isn't is cancelled once its handle is gone.
        var transfer: SubmittedTransfer? = try XCTUnwrap(client).submit(harness.machine(), persisted: true)
        let coordinator = try XCTUnwrap(transfer).coordinator
        await coordinator.quiesce()
        try XCTUnwrap(transfer).handle.send(.pause)
        client = nil
        await coordinator.quiesce()
        XCTAssertEqual(transfer?.handle.snapshot.state, .paused)
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)

        transfer = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(client) {}
    }

    /// A paused download whose task's completion is still to come keeps the coordinator, so a task that had finished
    /// still gives the download its result (T7), and the drain comes after.
    ///
    /// - Given: a client with a running download to a local file, whose task has finished without URLSession having
    ///   reported it, a store that records its writes, and a transport that holds the session's invalidation, which
    ///   URLSession reports after every completion
    /// - When:
    ///    - the download is paused, which keeps no resume data, its operation and the client are released, and then
    ///      the task's completion comes with the object
    /// - Then:
    ///    - the coordinator doesn't drain while the completion is to come; then the file is at its local URL, the store
    ///      keeps the completed record, undelivered, and the coordinator drains, leaving no staged file
    ///
    func testAPausedTaskWhoseCompletionIsToComeKeepsTheCoordinator() async throws {
        let invalidationGate = Gate()
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness(transport: FakeTransport(invalidationGate: invalidationGate)) { _, _ in store }
        var client: AmplifyS3Client? = try harness.makeClient()
        let files = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = try XCTUnwrap(client).coordinator()
        var operation: S3Operation<S3DownloadResult>? = try XCTUnwrap(client).downloadFile(path: .fromString("public/video.mp4"), local: local)
        let tag = try XCTUnwrap(operation).tag()
        await coordinator.quiesce()
        harness.transport.finishWithoutReporting(tag)
        operation?.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation?.state, .paused)

        operation = nil
        client = nil
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        harness.transport.emit(.completed(tag, downloaded(headers: ["Content-Length": "10"], file: try files.stage(objectBytes(10)))))
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }

        XCTAssertTrue(draining)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(10))
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 paused", "upsert 3 paused", "upsert 4 completed"])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.state), [.completed])
        XCTAssertEqual(saved.map(\.record.delivered), [false])
        await invalidationGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        await coordinator.blockingIO.flush()
        XCTAssertEqual(files.remaining, [])
        withExtendedLifetime(client) {}
    }

    /// A paused download whose task gave its resume data lets the coordinator drain once its operation and client are
    /// released: the task's cancelled completion takes it out of the tasks paused for their resume data, which would
    /// otherwise keep the coordinator.
    ///
    /// - Given: a client with a running download to a local file, and a transport whose tasks keep resume data
    /// - When:
    ///    - the download is paused, and its operation and the client are released
    /// - Then:
    ///    - the download was paused, and the coordinator drains
    ///
    func testAPausedDownloadWithResumeDataLetsTheCoordinatorDrain() async throws {
        let harness = CoordinatorHarness(transport: FakeTransport(resumeData: { resumeData("attempt \($0.attempt)") }))
        var client: AmplifyS3Client? = try harness.makeClient()
        let local = try LocalFiles(for: self).url("video.mp4")
        let coordinator = try XCTUnwrap(client).coordinator()
        var operation: S3Operation<S3DownloadResult>? = try XCTUnwrap(client).downloadFile(path: .fromString("public/video.mp4"), local: local)
        await coordinator.quiesce()
        operation?.pause()
        await coordinator.quiesce()
        XCTAssertEqual(operation?.state, .paused)

        operation = nil
        client = nil

        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime(client) {}
    }

    /// A running transfer keeps the coordinator after the app has let go of its handle.
    ///
    /// - Given: a client with a running persisted transfer whose handle nothing holds
    /// - When:
    ///    - the client is released, and later the transfer's task completes
    /// - Then:
    ///    - the coordinator stayed live with its session open while the transfer ran, and drained once it completed
    ///
    func testARunningTransferKeepsTheCoordinatorWithoutItsHandle() async throws {
        let harness = CoordinatorHarness()
        var client: AmplifyS3Client? = try harness.makeClient()
        weak var handle: TransferHandle<S3UploadResult>?
        // Built in a closure, so only the weak reference to the handle outlives it.
        let (coordinator, tag) = try { () throws -> (TransferCoordinator, TaskTag) in
            // Persisted: one that isn't is cancelled once its handle is gone.
            let transfer = try XCTUnwrap(client).submit(harness.machine(), persisted: true)
            handle = transfer.handle
            return (transfer.coordinator, transfer.tag())
        }()
        await coordinator.quiesce()
        XCTAssertNil(handle)
        client = nil
        await coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)

        harness.transport.emit(.completed(tag, response(200)))
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.log.lines(for: tag.transfer), ["start", "created 1", "completed 1 200"])
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime(client) {}
    }

    /// A stale drain that arrives after a newer one doesn't replace it, so the coordinator still drains.
    ///
    /// - Given: a running transfer whose client was released, so its drain was refused, and a second client that leased
    ///   the scope and was released, so a newer drain is pending
    /// - When:
    ///    - the first release's drain arrives again, late, as a release on another thread could once deliver it, and
    ///      then the transfer completes
    /// - Then:
    ///    - the coordinator drains, leaving no entry and no live session
    ///
    func testAStaleDrainThatArrivesLateDoesNotReplaceANewerOne() async throws {
        let harness = CoordinatorHarness()
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(clientA).submit(harness.machine())
        await transfer.coordinator.quiesce()
        clientA = nil
        await transfer.coordinator.quiesce()
        let stale = try XCTUnwrap(harness.registry.state(of: .test)?.generation)

        var clientB: AmplifyS3Client? = try harness.makeClient()
        XCTAssertTrue(try XCTUnwrap(clientB).coordinator() === transfer.coordinator)
        clientB = nil
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.registry.state(of: .test)?.generation, stale + 2)
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, false)

        transfer.coordinator.inbox.yield(.drain(generation: stale))
        harness.transport.emit(.completed(transfer.tag(), response(200)))
        _ = try await transfer.handle.value
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
        withExtendedLifetime((clientA, clientB)) {}
    }

    /// A draining coordinator closes its store before its successor builds one, so one store file never has two
    /// connections.
    ///
    /// - Given: a client that ran a persisted transfer, and a transport that holds every session's invalidation
    /// - When:
    ///    - the client is released, so its coordinator drains, and another client submits a persisted transfer, which
    ///      builds a successor
    ///    - then the first session's invalidation goes through
    /// - Then:
    ///    - while the first coordinator waits for its session, its store is closed already, and the successor's writer
    ///      and its session's opening both wait for the first coordinator's signal, with no store built
    ///    - once the signal resolves the successor builds its store, and its transfer completes
    ///
    func testADrainingCoordinatorClosesItsStoreBeforeItsSuccessorBuildsOne() async throws {
        let invalidationGate = Gate()
        let builds = Counter()
        let closes = Counter()
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate)) { _, _ in
            builds.increment()
            return ScriptedTransferStore(onClose: { closes.increment() })
        }
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let first = try XCTUnwrap(clientA).submit(harness.machine(persists: true), persisted: true)
        _ = try await first.handle.value
        clientA = nil
        let closed = await waitUntil { closes.value == 1 }
        XCTAssertTrue(closed, "The draining coordinator should close its store before its session is invalid")
        XCTAssertEqual(harness.registry.state(of: .test)?.isInvalidating, true)
        XCTAssertEqual(harness.transport.liveSessionCount, 1)

        let clientB = try harness.makeClient()
        let second = clientB.submit(harness.machine(persists: true), persisted: true)
        XCTAssertFalse(second.coordinator === first.coordinator)
        let predecessor = await second.coordinator.predecessor
        let signal = try XCTUnwrap(predecessor)
        let waiting = await waitUntil { signal.waiterCount == 2 }
        XCTAssertTrue(waiting, "The successor's writer and its session's opening should wait for the first coordinator")
        XCTAssertEqual(builds.value, 1)

        await invalidationGate.open()
        _ = try await second.handle.value
        XCTAssertEqual(builds.value, 2)
        XCTAssertEqual(closes.value, 1)
        withExtendedLifetime(clientB) {}
    }

    /// A submit that reaches a draining coordinator fails its handle, and its machine hears nothing.
    ///
    /// - Given: a coordinator that is draining, waiting for its session's invalidation
    /// - When:
    ///    - a transfer is submitted to it
    /// - Then:
    ///    - its handle fails with the stopped-transfers error and a failed snapshot, and its machine was never started;
    ///      the coordinator then drains
    ///
    func testASubmitToADrainingCoordinatorFailsItsHandle() async throws {
        let invalidationGate = Gate()
        let harness = CoordinatorHarness(transport: .completingEveryTask(invalidationGate: invalidationGate))
        var client: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(client).submit(harness.machine())
        _ = try await transfer.handle.value
        let context = try XCTUnwrap(client).core.context
        client = nil
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)

        let machine = harness.machine()
        let late = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: transfer.coordinator.control)
        transfer.coordinator.submit(machine, handle: late, context: context)
        do {
            _ = try await late.value
            XCTFail("Expected the submit to be refused")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer could not start because this bucket's transfers were stopping.",
                suggestion: "Start the transfer again."
            ))
        }
        XCTAssertEqual(late.snapshot.state, .failed)
        XCTAssertEqual(harness.log.lines(for: machine.id), [])

        await invalidationGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime(client) {}
    }

    /// Submits a persisted transfer from a client in a box, keeps its handle only in another box, and pauses it.
    private func submitPausedTransfer(
        _ harness: CoordinatorHarness
    ) async throws -> (TransferCoordinator, TransferID, Locked<AmplifyS3Client?>, Locked<TransferHandle<S3UploadResult>?>) {
        let client = try Locked<AmplifyS3Client?>(harness.makeClient())
        let handle = Locked<TransferHandle<S3UploadResult>?>(nil)
        // Built in a closure, so only the box holds the handle.
        let (coordinator, id) = try { () throws -> (TransferCoordinator, TransferID) in
            let transfer = try XCTUnwrap(client.value).submit(harness.machine(persists: true), persisted: true)
            handle.update { $0 = transfer.handle }
            return (transfer.coordinator, transfer.id)
        }()
        await coordinator.quiesce()
        handle.value?.send(.pause)
        await coordinator.quiesce()
        XCTAssertEqual(handle.value?.snapshot.state, .paused)
        return (coordinator, id, client, handle)
    }

    /// A drained coordinator is released: neither its effects, its wake task, its writer nor its handles keep it.
    ///
    /// - Given: a client that ran a transfer with a stall watchdog and a write, and kept its handle
    /// - When:
    ///    - the client is released and the coordinator drains
    /// - Then:
    ///    - the coordinator deinitializes, and its store was closed
    ///
    func testADrainedCoordinatorIsReleased() async throws {
        let store = InMemoryTransferStore(mode: .persistent)
        let harness = CoordinatorHarness(transport: .completingEveryTask()) { _, _ in store }
        var client: AmplifyS3Client? = try harness.makeClient()
        weak var coordinator: TransferCoordinator?
        // Built in a closure, so only the weak reference and the handle outlive it.
        let handle = try { () throws -> TransferHandle<S3UploadResult> in
            let transfer = try XCTUnwrap(client).submit(harness.machine(stallTimeout: 60, persists: true), persisted: true)
            coordinator = transfer.coordinator
            return transfer.handle
        }()
        _ = try await handle.value
        client = nil

        let released = await waitUntil { coordinator == nil }
        XCTAssertTrue(released)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        do {
            _ = try await store.load()
            XCTFail("Expected the store to be closed")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "transfer",
                description: "The transfer store is closed.",
                suggestion: "The transfer continues, but is not saved, so it won't resume after the app restarts."
            ))
        }
        withExtendedLifetime(handle) {}
    }
}
