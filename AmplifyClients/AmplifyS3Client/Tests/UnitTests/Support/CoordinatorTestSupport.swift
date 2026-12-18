//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

extension TransferScope {
    /// The default bucket and region of `AmplifyS3ClientConfiguration.test`.
    static let test = TransferScope(bucket: "my-app-bucket", region: "us-east-1")
}

/// A registry, a fake transport, a manual clock and a machine log, and the clients, coordinators and test transfers a
/// coordinator test builds on them.
final class CoordinatorHarness: Sendable {
    let registry = CoordinatorRegistry()
    let transport: FakeTransport
    let clock = ManualTransferClock()
    let log = MachineLog()
    private let fileProtection: DownloadDestination.ProtectionClasses
    private let makeStore: @Sendable (TransferScope, URL) -> any TransferStore
    /// The coordinators `makeCoordinator` built, whose inboxes it finishes when it goes.
    private let unregistered = Locked<[TransferCoordinator]>([])

    init(
        transport: FakeTransport = FakeTransport(),
        fileProtection: DownloadDestination.ProtectionClasses = .system,
        makeStore: @escaping @Sendable (TransferScope, URL) -> any TransferStore = { _, _ in InMemoryTransferStore() }
    ) {
        self.transport = transport
        self.fileProtection = fileProtection
        self.makeStore = makeStore
    }

    deinit {
        for coordinator in unregistered.value {
            coordinator.inbox.finish()
        }
    }

    var dependencies: ClientDependencies {
        .test(registry: registry, transport: transport, clock: clock, makeStore: makeStore, fileProtection: fileProtection)
    }

    var environment: CoordinatorEnvironment {
        CoordinatorEnvironment(dependencies)
    }

    func makeClient() throws -> AmplifyS3Client {
        try AmplifyS3Client.test(dependencies: dependencies)
    }

    /// A coordinator for `.test` on the harness's registry, which has no entry for it, so it never drains by itself:
    /// tests of one coordinator's inputs. The harness finishes its inbox when it goes, so its pump ends with the test.
    func makeCoordinator(predecessor: InvalidationSignal? = nil) -> TransferCoordinator {
        let coordinator = TransferCoordinator(scope: .test, environment: environment, predecessor: predecessor, registry: registry)
        unregistered.update { $0.append(coordinator) }
        return coordinator
    }

    func machine(
        stallTimeout: TimeInterval? = nil,
        persists: Bool = false,
        presigns: Bool = false,
        startsTask: Bool = true,
        cancelsItsTasks: Bool = true,
        ignoresDue: Bool = false
    ) -> TestTransferMachine {
        TestTransferMachine(
            stallTimeout: stallTimeout,
            persists: persists,
            presigns: presigns,
            startsTask: startsTask,
            cancelsItsTasks: cancelsItsTasks,
            ignoresDue: ignoresDue,
            log: log
        )
    }
}

/// A test transfer that was submitted: its handle and the coordinator it went to.
struct SubmittedTransfer {
    let handle: TransferHandle<S3UploadResult>
    let coordinator: TransferCoordinator

    var id: TransferID {
        handle.id
    }

    func tag(_ attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: handle.id, part: 0, attempt: attempt)
    }
}

extension AmplifyS3Client {
    /// Submits `machine`'s transfer to `scope` as the transfer APIs do: under the client's lifecycle lock, through the
    /// lease it takes on first use. The client must be open.
    func submit(_ machine: TestTransferMachine, to scope: TransferScope = .test, persisted: Bool = false) -> SubmittedTransfer {
        let submitted = core.withCoordinator(for: scope) { coordinator in
            let transfer = SubmittedTransfer(
                handle: TransferHandle(id: machine.id, initial: machine.progress, control: coordinator.control),
                coordinator: coordinator
            )
            coordinator.submit(machine, handle: transfer.handle, context: core.context, persisted: persisted)
            return transfer
        }
        guard let submitted else {
            preconditionFailure("A closed client submits nothing; take what the test needs before close().")
        }
        return submitted
    }

    /// The coordinator of `scope`, leased as a transfer would lease it. The client must be open.
    func coordinator(for scope: TransferScope = .test) -> TransferCoordinator {
        guard let coordinator = core.withCoordinator(for: scope, { $0 }) else {
            preconditionFailure("A closed client leases nothing; take the coordinator before close().")
        }
        return coordinator
    }
}

extension TransferCoordinator {
    /// Yields a `.submit` of `machine`'s transfer with `handle`.
    nonisolated func submit(
        _ machine: TestTransferMachine,
        handle: TransferHandle<S3UploadResult>,
        context: ServiceContext,
        persisted: Bool = false
    ) {
        let request = TransferRequest(
            id: machine.id,
            machine: machine,
            handle: handle,
            // As the `S3Operation`: tests read `value` from the handle, so its result counts as delivered while held.
            operation: handle,
            context: context,
            isPersisted: persisted
        )
        inbox.yield(.submit(request))
    }

    /// Whether transfer `id`'s result went to a handle; `nil` before it is delivered, and once the transfer is gone.
    func delivery(of id: TransferID) -> Bool? {
        transfers[id]?.deliveredToHandle
    }

    var isOpeningSession: Bool {
        if case .opening = session {
            return true
        }
        return false
    }

    /// Marks the coordinator draining, as `drainIfIdle` does once nothing keeps it, without closing its store or its
    /// session: tests of what a draining coordinator refuses, which its drains no longer reach.
    func markDraining() {
        phase = .draining
    }
}

/// A response with `status`; a download's carries the `file` its body was staged in.
func response(_ status: Int, body: Data? = nil, file: URL? = nil) -> Result<TaskResponse, any Error> {
    .success(TaskResponse(statusCode: status, body: body, file: file))
}

/// A value tests read and change from any thread.
///
/// - Note: `@unchecked Sendable`: `stored` is only touched while holding `lock`.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        self.stored = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func update(_ change: (inout Value) -> Void) {
        lock.lock()
        change(&stored)
        lock.unlock()
    }
}

/// Checks `condition` every millisecond until it holds, for at most `timeout` seconds; `waitUntil` for conditions that
/// read an actor.
func waitFor(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return await condition()
}
