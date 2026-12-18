//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

// The drain as the plan first drew it, which probe C1 broke; only C1's negative control runs it. The client yields its
// submit under its own lock, as the real client does (C1's `planLock` variant), but:
// - the last release schedules the drain as a direct actor call, not as an inbox input;
// - the drain checks for transfers, awaits the writer's flush, and only then marks the coordinator invalidating;
// - effects aren't counted, and a session can still open after the mark.
// Its gates force C1's interleaving. The pump starts only once `pump` opens, the drain's flush ends only once `flush`
// opens, and the start effect opens the session only once `effect` opens.

/// The gates of one legacy coordinator; `nil` is open.
struct LegacyGates: Sendable {
    var pump: Gate?
    var flush: Gate?
    var effect: Gate?
}

/// Where a legacy coordinator has got to, readable from any thread.
///
/// - Note: `@unchecked Sendable`: `flushWaits` and `submits` are only touched while holding `lock`.
final class LegacyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var flushWaits = false
    private var submits = 0

    /// Whether the drain found no transfer and is awaiting its flush.
    var waitsForFlush: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flushWaits
    }

    var appliedSubmits: Int {
        lock.lock()
        defer { lock.unlock() }
        return submits
    }

    func markWaitingForFlush() {
        lock.lock()
        flushWaits = true
        lock.unlock()
    }

    func markSubmitApplied() {
        lock.lock()
        submits += 1
        lock.unlock()
    }
}

actor LegacyCoordinator {
    enum Input: Sendable {
        case submit(TransferHandle<S3UploadResult>)
        case started(TransferID, (any TransferTask)?)
        case session(SessionEvent)
    }

    nonisolated let scope: TransferScope
    nonisolated let inbox: AsyncStream<Input>.Continuation
    nonisolated let probe = LegacyProbe()
    private let transport: FakeTransport
    private weak var registry: LegacyRegistry?
    private let gates: LegacyGates
    private var transfers: [TransferID: TransferHandle<S3UploadResult>] = [:]
    private var session: (any TransferSession)?

    init(scope: TransferScope, transport: FakeTransport, registry: LegacyRegistry, gates: LegacyGates) {
        let (inputs, inbox) = AsyncStream.makeStream(of: Input.self, bufferingPolicy: .unbounded)
        self.scope = scope
        self.inbox = inbox
        self.transport = transport
        self.registry = registry
        self.gates = gates
        Task {
            await self.pump(inputs)
        }
    }

    private func pump(_ inputs: AsyncStream<Input>) async {
        await gates.pump?.wait()
        for await input in inputs {
            apply(input)
        }
    }

    private func apply(_ input: Input) {
        switch input {
        case .submit(let handle):
            transfers[handle.id] = handle
            probe.markSubmitApplied()
            // The start effect, which nothing tracks.
            Task {
                await self.start(handle.id)
            }
        case .started(let id, let task):
            guard transfers[id] != nil else {
                task?.cancel()
                return
            }
            task?.resume()
        case .session(.completed(let tag, _, _)):
            let done = S3UploadResult(item: S3Item(path: "public/test.txt"))
            transfers.removeValue(forKey: tag.transfer)?.finish(.success(done), final: .completed)
        case .session:
            break
        }
    }

    private func start(_ id: TransferID) async {
        await gates.effect?.wait()
        let tag = TaskTag(transfer: id, part: 0, attempt: 1)
        let request = TransportRequest.upload(URLRequest(url: URL(string: "https://example.com")!), file: URL(fileURLWithPath: "/dev/null"))
        let task = try? await openSession()?.makeTask(for: request, tag: tag)
        inbox.yield(.started(id, task))
    }

    /// Opens the session on first use, even after the mark.
    private func openSession() async -> (any TransferSession)? {
        if let session {
            return session
        }
        let events = inbox
        let staging = StagingDirectory(scope: scope, baseDirectory: FileManager.default.temporaryDirectory)
        let opened = try? await transport.openSession(for: scope, staging: staging) { events.yield(.session($0)) }
        session = session ?? opened
        return session
    }

    /// The old drain: check, await, mark, invalidate.
    func beginDrain(generation: UInt64) async {
        guard transfers.isEmpty else {
            return
        }
        probe.markWaitingForFlush()
        await gates.flush?.wait()
        guard let signal = registry?.markInvalidating(scope, generation: generation, coordinator: self) else {
            return
        }
        session?.invalidateAndCancel()
        session = nil
        signal.resolve()
        registry?.didFinishInvalidating(scope, coordinator: self)
        inbox.finish()
    }
}

/// The registry of the old shape: as the real one, but its last release schedules the drain as an actor call.
///
/// - Note: `@unchecked Sendable`: `entries`, `lastLeaseID` and `built` are only touched while holding `lock`.
final class LegacyRegistry: @unchecked Sendable {
    private struct Entry {
        let coordinator: LegacyCoordinator
        var leases: Set<UInt64>
        var generation: UInt64
        var invalidation: InvalidationSignal?
    }

    private let lock = NSLock()
    private var entries: [TransferScope: Entry] = [:]
    private var lastLeaseID: UInt64 = 0
    private let transport: FakeTransport
    /// The gates of the coordinator built `n`-th, from 0.
    private let gates: @Sendable (Int) -> LegacyGates
    private var built = 0

    init(transport: FakeTransport, gates: @escaping @Sendable (Int) -> LegacyGates) {
        self.transport = transport
        self.gates = gates
    }

    func lease(_ scope: TransferScope) -> (id: UInt64, coordinator: LegacyCoordinator) {
        lock.lock()
        defer { lock.unlock() }
        lastLeaseID += 1
        if var entry = entries[scope], entry.invalidation == nil {
            entry.leases.insert(lastLeaseID)
            entry.generation += 1
            entries[scope] = entry
            return (lastLeaseID, entry.coordinator)
        }
        let coordinator = LegacyCoordinator(scope: scope, transport: transport, registry: self, gates: gates(built))
        built += 1
        entries[scope] = Entry(coordinator: coordinator, leases: [lastLeaseID], generation: 0)
        return (lastLeaseID, coordinator)
    }

    func release(_ scope: TransferScope, leaseID id: UInt64) {
        lock.lock()
        guard var entry = entries[scope], entry.leases.remove(id) != nil else {
            lock.unlock()
            return
        }
        let isLast = entry.leases.isEmpty
        if isLast {
            entry.generation += 1
        }
        entries[scope] = entry
        lock.unlock()
        if isLast {
            let generation = entry.generation
            Task {
                await entry.coordinator.beginDrain(generation: generation)
            }
        }
    }

    func markInvalidating(_ scope: TransferScope, generation: UInt64, coordinator: LegacyCoordinator) -> InvalidationSignal? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[scope], entry.coordinator === coordinator, entry.invalidation == nil,
              entry.leases.isEmpty, entry.generation == generation else {
            return nil
        }
        let signal = InvalidationSignal()
        entry.invalidation = signal
        entries[scope] = entry
        return signal
    }

    func didFinishInvalidating(_ scope: TransferScope, coordinator: LegacyCoordinator) {
        lock.lock()
        if entries[scope]?.coordinator === coordinator {
            entries[scope] = nil
        }
        lock.unlock()
    }

    var coordinatorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}

/// A client of the old shape: it leases on first use and yields its submit under its lock.
///
/// - Note: `@unchecked Sendable`: `lease` is only touched while holding `lock`.
final class LegacyClient: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: (id: UInt64, coordinator: LegacyCoordinator)?
    private let registry: LegacyRegistry

    init(registry: LegacyRegistry) {
        self.registry = registry
    }

    /// Submits a transfer and returns its handle and coordinator.
    func upload() -> (handle: TransferHandle<S3UploadResult>, coordinator: LegacyCoordinator) {
        lock.lock()
        defer { lock.unlock() }
        let current = lease ?? registry.lease(.test)
        lease = current
        let handle = TransferHandle<S3UploadResult>(id: .new(), initial: .waiting, control: NoOpTransferControl())
        current.coordinator.inbox.yield(.submit(handle))
        return (handle, current.coordinator)
    }

    func close() {
        lock.lock()
        let released = lease
        lease = nil
        lock.unlock()
        if let released {
            registry.release(.test, leaseID: released.id)
        }
    }
}
