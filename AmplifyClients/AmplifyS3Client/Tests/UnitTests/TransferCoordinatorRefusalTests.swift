//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferCoordinatorRefusalTests: XCTestCase {

    /// A draining coordinator refuses the presigns and tasks its transfers ask for, so it makes nothing: each transfer
    /// hears that its effect failed, as it would have from the effect.
    ///
    /// - Given: two persisted transfers that ran and were paused, the first presigning each attempt, whose handles and
    ///   client were then released, so their coordinator drains and waits for its session's invalidation
    /// - When:
    ///    - each transfer is resumed through the inbox
    /// - Then:
    ///    - the first's machine heard that its new attempt's presign failed, and the second's that its task failed; no
    ///      effect is in flight, no task or session was made for them, and both are forgotten
    ///    - once the session is invalid, the coordinator drains
    ///
    func testADrainingCoordinatorRefusesTheEffectsItsTransfersAskFor() async throws {
        let invalidationGate = Gate()
        let harness = CoordinatorHarness(transport: FakeTransport(invalidationGate: invalidationGate))
        var client: AmplifyS3Client? = try harness.makeClient()
        var handles: [TransferHandle<S3UploadResult>] = []
        // Built in a closure, so once `handles` lets go, only the coordinator holds the handles, weakly. Persisted, so
        // they wait in the store: one that isn't is cancelled once its handle is gone.
        let (coordinator, ids) = try { () throws -> (TransferCoordinator, [TransferID]) in
            let transfers = try [harness.machine(presigns: true), harness.machine()].map { try XCTUnwrap(client).submit($0, persisted: true) }
            handles = transfers.map(\.handle)
            return (transfers[0].coordinator, transfers.map(\.id))
        }()
        await coordinator.quiesce()
        handles.forEach { $0.send(.pause) }
        await coordinator.quiesce()
        handles = []
        client = nil
        let draining = await waitUntil { harness.registry.state(of: .test)?.isInvalidating == true }
        XCTAssertTrue(draining)

        for id in ids {
            coordinator.inbox.yield(.command(id, .resume, sender: CommandSender()))
        }
        let refused = await waitUntil {
            harness.log.lines(for: ids[0]).last == "presign failed 2" && harness.log.lines(for: ids[1]).last == "failed 2"
        }
        XCTAssertTrue(refused, "\(harness.log.lines(for: ids[0])) \(harness.log.lines(for: ids[1]))")
        await coordinator.barrier()
        XCTAssertEqual(harness.log.lines(for: ids[0]), ["start", "presigned 1", "created 1", "pause", "resume", "presign failed 2"])
        XCTAssertEqual(harness.log.lines(for: ids[1]), ["start", "created 1", "pause", "resume", "failed 2"])
        XCTAssertEqual(Set(harness.transport.madeTags), Set(ids.map { TaskTag(transfer: $0, part: 0, attempt: 1) }))
        XCTAssertEqual(harness.transport.openCount, 1)
        let effects = await coordinator.effectCount
        let transfers = await coordinator.transferCount
        let phase = await coordinator.phase
        XCTAssertEqual(effects, 0)
        XCTAssertEqual(transfers, 0)
        XCTAssertEqual(phase, .draining)

        await invalidationGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        withExtendedLifetime((client, handles)) {}
    }

    /// A drained coordinator opens nothing and answers at once: asking it for its session throws the stopped-transfers
    /// error without opening one, and its barrier returns at once.
    ///
    /// - Given: a client that ran a transfer to its end and was then released, so its coordinator drained
    /// - When:
    ///    - the coordinator's barrier is awaited, and its session asked for
    /// - Then:
    ///    - the barrier returns, the session throws the stopped-transfers error, and the transport opened no session
    ///      beyond the transfer's
    ///
    func testADrainedCoordinatorOpensNoSessionAndItsBarrierReturnsAtOnce() async throws {
        let harness = CoordinatorHarness(transport: .completingEveryTask())
        var client: AmplifyS3Client? = try harness.makeClient()
        let transfer = try XCTUnwrap(client).submit(harness.machine())
        _ = try await transfer.handle.value
        client = nil
        let coordinator = transfer.coordinator
        let drained = await waitFor { await coordinator.phase == .invalidated }
        XCTAssertTrue(drained)

        try await bounded(timeout: 5) { await coordinator.barrier() }
        do {
            _ = try await coordinator.ensureSession()
            XCTFail("Expected the stopped-transfers error")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer could not start because this bucket's transfers were stopping.",
                suggestion: "Start the transfer again."
            ))
        }
        XCTAssertEqual(harness.transport.openCount, 1)
        withExtendedLifetime(client) {}
    }

    /// A transfer that isn't persisted, as a `downloadData` transfer isn't, writes no record, so its result reaches its
    /// handle at once. The session it opens reads the store once, for the transfers of earlier launches.
    ///
    /// - Given: a transfer whose machine asks to write its record on start and on finishing, submitted as not persisted
    /// - When:
    ///    - it runs, and its task completes
    /// - Then:
    ///    - the handle has its result; no write was enqueued, and the store was built once, for its records
    ///
    func testATransferThatIsNotPersistedWritesNoRecord() async throws {
        let builds = Counter()
        let harness = CoordinatorHarness(transport: .completingEveryTask()) { _, _ in
            builds.increment()
            return InMemoryTransferStore(mode: .persistent)
        }
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(persists: true), persisted: false)

        let result = try await transfer.handle.value
        await transfer.coordinator.quiesce()

        XCTAssertEqual(result.item, S3Item(path: "public/test.txt", size: 100))
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "completed 1 200"])
        let writes = await transfer.coordinator.lastWrite
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(builds.value, 1)
    }

    /// What a machine asks for after its finish, breaking its contract, is dropped: a second finish doesn't replace the
    /// first, and a transfer that is gone gets no presign and no record write.
    ///
    /// - Given: a persisted transfer whose machine, on start, writes its record, finishes and finishes again with a
    ///   cancellation; and a transfer that isn't persisted, whose machine finishes and then asks for a presign and a
    ///   record write
    /// - When:
    ///    - both are submitted
    /// - Then:
    ///    - each handle has its machine's first result; no effect was started, and only the first transfer's record was
    ///      written, and it stays, since no `S3Operation` took the result
    ///
    func testWhatAMachineAsksForAfterItsFinishIsDropped() async throws {
        let store = ScriptedTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let upload = S3UploadResult(item: S3Item(path: "public/test.txt", size: 100))
        let cancelled = S3Error.cancelled("The transfer was cancelled.", "Start it again to transfer the file.")
        let finishedTwice = OverrunningMachine { id in
            [.persist(.make(id.stringValue)), .finish(.success(.upload(upload))), .finish(.failure(cancelled))]
        }
        let workAfterFinish = OverrunningMachine { id in
            [
                .finish(.success(.upload(upload))),
                .presign(TaskTag(transfer: id, part: 0, attempt: 1), TestTransferMachine.presignRequest),
                .persist(.make(id.stringValue))
            ]
        }
        let handles = [(finishedTwice, true), (workAfterFinish, false)].map { machine, persisted in
            let handle = TransferHandle<S3UploadResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
            coordinator.inbox.yield(.submit(TransferRequest(
                id: machine.id,
                machine: machine,
                handle: handle,
                operation: nil,
                context: client.core.context,
                isPersisted: persisted
            )))
            return handle
        }

        for handle in handles {
            let value = try await handle.value
            XCTAssertEqual(value, upload)
        }
        await coordinator.quiesce()
        let effects = await coordinator.lastEffectID
        XCTAssertEqual(effects, 0)
        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert \(finishedTwice.id.stringValue) 1"])
        let transfers = await coordinator.transferCount
        XCTAssertEqual(transfers, 0)
    }
}

/// The sender of a command a test yields into a coordinator's inbox.
private final class CommandSender: Sendable {}

/// A machine that answers its start with the actions it was given for its ID, and every later event with none.
private struct OverrunningMachine: TransferMachine {
    let id = TransferID.new()
    let onStart: @Sendable (TransferID) -> [TransferAction]
    private(set) var progress = S3TransferProgress.waiting

    var deadline: UInt64? {
        nil
    }

    init(onStart: @escaping @Sendable (TransferID) -> [TransferAction]) {
        self.onStart = onStart
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        guard case .start = event else {
            return []
        }
        progress = .completed
        return onStart(id)
    }
}
