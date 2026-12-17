//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// Drives one scope's transfers: every upload and download of one bucket in one region, from every client in the
/// process. A registry lease builds it, and it builds its store and session only when a transfer needs them.
///
/// - **One inbox.** Every input arrives through `inbox`, and one pump applies each in the order it was yielded. `apply`
///   never awaits, so submits, commands, session events, effect results, store acknowledgements, ticks and drains
///   change the transfers only in inbox order.
/// - **Effects.** A transfer's work that suspends runs off the actor in a task of its own, through a static `perform`
///   that reaches the coordinator only through its async methods, and yields its one result back. The effects map
///   tracks each effect until then. `ensureSession()` is one of those methods: it updates `session` on the actor
///   across its await. A part's copy asks `wantsCopy(for:)` before each of its steps, and `uploadData`'s staging
///   `wantsStaging(for:)`.
/// - **Writes.** `apply` enqueues each store write on the `StoreWriter`, which applies them in order. A record goes once
///   the app has its transfer's result, through a live `S3Operation`, and a failed or cancelled multipart upload's once
///   its abort clears too; one it didn't get stays for `listTransfers`, also when a progress stream held the handle.
/// - **Files.** `uploadData`'s bytes are staged and multipart uploads' parts are copied, a step at a time, uploads'
///   local files are inspected, and staged files are read, moved and deleted, on `blockingIO`, off the cooperative
///   pool. A transfer's own staged file goes once its result is delivered.
/// - **Part slots.** Its multipart uploads run at most `partSlotLimit` parts at once between them; see
///   `TransferCoordinator+Multipart.swift`.
/// - **Time.** One wake task sleeps until the earliest deadline of any transfer, or of a
///   `handleBackgroundEvents(identifier:)` call's wait. Each step arms it for an earlier one, and a tick scans every
///   deadline once for the next.
/// - **Drain.** Once its scope has no lease and nothing else keeps it, the coordinator closes its store and session
///   and leaves the registry. That tail runs on the actor in a task of its own, outside the effects map, and
///   `quiesce()` doesn't wait for it; see `TransferCoordinator+Drain.swift`.
/// - **Background events.** After a relaunch, `handleBackgroundEvents(identifier:)` leases it, with or without a
///   client, and waits, bounded, while it reattaches and opens its session, in a task of their own, then for the end of
///   the session's events and the work they started; see `TransferCoordinator+BackgroundEvents.swift`.
/// - **Reattach.** Before its session first opens, or `listTransfers` first lists, it reads its store's records, then
///   links their tasks as the session opens, so transfers from earlier launches and earlier coordinators go on; see
///   `TransferCoordinator+Reattach.swift`. `listTransfers` hands them out, with this coordinator's own; see
///   `TransferCoordinator+List.swift`. Then, once, it cleans up what they left; see `TransferCoordinator+Cleanup.swift`.
///
/// Its tasks run at `taskPriority`, whatever the priority of the call that built it.
actor TransferCoordinator {
    /// Where the coordinator is in its life.
    enum Phase: Sendable, Equatable {
        case live
        /// Marked invalidating, and closing its store and session. It opens nothing and makes no task.
        case draining
        /// Closed; its inbox is finished.
        case invalidated
    }

    enum SessionState {
        case closed
        case opening(Task<any TransferSession, Error>)
        case open(any TransferSession)
    }

    /// A context a client bound, held weakly, as the registry holds them.
    struct BoundContext {
        weak var context: ServiceContext?
    }

    nonisolated let scope: TransferScope
    /// The only way in. Yielding never blocks and runs nothing, so it is safe under a lock.
    nonisolated let inbox: AsyncStream<CoordinatorInput>.Continuation
    /// The control the coordinator's handles send through.
    nonisolated let control: CoordinatorControl
    /// Where the coordinator stages `uploadData`'s bytes, inspects uploads' local files, copies multipart uploads'
    /// parts, and reads, moves and deletes staged files, off the cooperative pool.
    nonisolated let blockingIO: BlockingIO
    /// Its hold on the scope's staging directory, from the first file it stages until it drains.
    nonisolated let stagingLock: StagingLock

    let environment: CoordinatorEnvironment
    /// The signal of the coordinator this one succeeds, which it waits for before it opens a session or its store.
    let predecessor: InvalidationSignal?
    /// Held strongly, so a refused mark only ever means a lease came since. Its entry holds the coordinator in turn,
    /// until `didFinishInvalidating` at the end of the drain. No lease outlives it: `CoordinatorLease` and
    /// `ClientLifecycle` hold it too.
    let registry: CoordinatorRegistry
    let writer: StoreWriter

    var phase = Phase.live
    var transfers: [TransferID: TransferEntry] = [:]
    var effects: [EffectID: Task<Void, Never>] = [:]
    var lastEffectID: UInt64 = 0
    var session = SessionState.closed
    var isSessionInvalid = false
    /// The effects in flight when the system invalidated the session, which may make their tasks on it.
    var effectsOnInvalidatedSession: Set<EffectID> = []
    var invalidationWaiter: CheckedContinuation<Void, Never>?
    var boundContexts: [BoundContext] = []
    /// The newest generation a drain has come with, until it is decided.
    var pendingDrain: UInt64?
    var wake: Wake?
    var lastWakeGeneration: UInt64 = 0
    /// The ticks applied, how many of them were stale, and the scans for the earliest deadline; tests check them.
    var tickCount = 0
    var staleTickCount = 0
    var wakeScanCount = 0
    /// The copy steps `wantsCopy(for:)` let run; tests wait on it for copies to reach the blocking-I/O queue.
    var wantedCopySteps = 0
    /// The transfers that may want or hold a part slot: `step` adds one whose machine does, and the slot pass drops one
    /// that is gone or finished, so the pass after every input visits only these.
    var partSlotUsers: Set<TransferID> = []
    /// The transfers the slot pass visited; tests check it.
    var partSlotVisits = 0
    var lastWrite: UInt64 = 0
    /// Writes enqueued and not acknowledged yet.
    var pendingWrites = 0
    var lastSequence: UInt64 = 0
    /// The upload IDs whose abort is in flight, at most one each (T4).
    var abortsInFlight: Set<String> = []
    /// The files of the upload tasks being made, by tag: a removal of a staged one, a part's copy or `uploadData`'s
    /// bytes, waits for its tasks, since a background session raises for an upload of a missing file.
    var startingUploadFiles: [TaskTag: URL] = [:]
    /// Staged files to remove once every task being made from them is made or refused.
    var deferredRemovals: Set<URL> = []
    /// How far reattaching to the store's transfers has come (§5.9).
    var reattach: Reattach
    /// Whether the last read of the store gave reattach no records, not even an empty store's: the store keeps its
    /// records in memory, since another holder has its file, or it couldn't be opened or read. A later read that gives
    /// the records clears it.
    var isStoreOutOfReach = false
    var loadWaiters: [CheckedContinuation<Void, Never>] = []
    /// The transfers taken in before the store's records were applied, whose records the load may have read: never
    /// reattached, though one may have finished meanwhile.
    var takenInBeforeLoad: Set<TransferID> = []
    /// The listing of the session's tasks that links the loaded transfers when the session opened before the store was
    /// read, while it runs.
    var relinking: Task<Void, Never>?
    /// The transfers loaded from the store whose earlier launch's tasks aren't linked yet; their session events wait in
    /// `heldEvents`, in order.
    var awaitingLink: Set<TransferID> = []
    var heldEvents: [SessionEvent] = []
    /// The `handleBackgroundEvents(identifier:)` calls waiting for the reattach and session opening they started, for
    /// the end of the session's background events, or for the work they started (§5.10); the calls whose reattach and
    /// opening still run, waited for or not; the ID of the latest call to reach the coordinator; and how many times the
    /// session reported that end.
    var backgroundEventsWaiters: [BackgroundEventsWaiter] = []
    var backgroundEventsOpenings: Set<UInt64> = []
    var lastBackgroundEventsCall: UInt64 = 0
    var backgroundEventsReports: UInt64 = 0
    /// Finished transfers no handle got, which `listTransfers` returns once, by ID. A write of such a record must update
    /// or remove its entry, which the list's write follows.
    var undelivered: [TransferID: UndeliveredTransfer] = [:]
    /// The effects of transfers loaded from the store that wait for a client's context, in the order they were asked
    /// for.
    var awaitingContext: [ContextWait] = []
    /// How far startup cleanup has come (§5.9).
    var cleanup = Cleanup.idle
    /// The finished records startup cleanup aborts the multipart uploads of, by upload ID, until each abort ends.
    var cleanupAborts: [String: [FinishedAbort]] = [:]
    /// Startup cleanup's aborts that wait their turn, in order, and the upload IDs of those it has in flight.
    var queuedCleanupAborts: ArraySlice<QueuedAbort> = []
    var cleanupAbortsInFlight: Set<String> = []
    private var settledWaiters: [CheckedContinuation<Void, Never>] = []

    /// Builds the coordinator and starts its pump. It does no I/O and builds no store or session.
    init(scope: TransferScope, environment: CoordinatorEnvironment, predecessor: InvalidationSignal?, registry: CoordinatorRegistry) {
        let (inputs, inbox) = AsyncStream.makeStream(of: CoordinatorInput.self, bufferingPolicy: .unbounded)
        self.scope = scope
        self.inbox = inbox
        self.control = CoordinatorControl(inbox: inbox)
        self.blockingIO = BlockingIO(label: "\(scope.sessionIdentifier).io", protection: environment.fileProtection)
        self.stagingLock = StagingLock(file: environment.stagingDirectory(scope).lockFile)
        self.environment = environment
        self.predecessor = predecessor
        self.registry = registry
        self.writer = StoreWriter(
            predecessor: predecessor,
            makeStore: { environment.makeStore(scope) },
            acknowledge: { inbox.yield(.persisted($0)) }
        )
        // An app extension runs no transfer, so it has none to reattach to.
        self.reattach = environment.bundle.isAppExtension ? .done : .idle
        // Detached, so the first caller's priority and task-locals don't last the coordinator's life.
        Task.detached(priority: Self.taskPriority) {
            await self.pump(inputs)
        }
    }

    /// Applies every input until the inbox finishes, at the end of the drain.
    private func pump(_ inputs: AsyncStream<CoordinatorInput>) async {
        for await input in inputs {
            apply(input)
        }
    }

    /// Applies one input. It never awaits, so nothing else runs on the coordinator until it returns.
    private func apply(_ input: CoordinatorInput) {
        switch input {
        case .submit(let request):
            submit(request)
        case .bind, .loaded, .listed, .list:
            applyReattach(input)
        case .command(let id, let command, _):
            apply(command, for: id)
        case .session(let event):
            apply(event)
        case .effect(let result):
            apply(result)
        case .persisted(let token):
            acknowledge(token)
        case .tick(let generation, let now):
            applyTick(generation: generation, now: now)
        case .handleReleased(let id):
            // The weak slots already show whether a handle is alive, and a command's input holds its handle until it is
            // applied, so this never clears a slot, which a newer handle may fill. It cancels a transfer nothing could
            // get the result of, and lets `settle` decide a pending drain again.
            cancelIfUnobserved(id)
        case .drain(let generation):
            // `release` yields drains in generation order; keeping the newest also stops one that comes late from
            // replacing a newer one, since only the newest generation can still be current.
            pendingDrain = max(pendingDrain ?? generation, generation)
        case .barrier(let body):
            body()
        }
        settle()
    }

    /// After every input: grants the free part slots, lets the background-events calls waiting for the work their
    /// events started return once it is done, decides a pending drain again, and lets `quiesce` return once nothing is
    /// in flight. It scans no deadline: each step arms the wake.
    private func settle() {
        grantPartSlots()
        endSettlingWaits()
        drainIfIdle()
        guard isSettled, !settledWaiters.isEmpty else {
            return
        }
        let waiters = settledWaiters
        settledWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Gives transfer `id`'s machine `command`. After a cancel, an effect of it that still waits for a client's context
    /// and whose result the cancel waits for is never sent: see `cancelEffectsWaitingForContext(of:)`.
    private func apply(_ command: TransferCommand, for id: TransferID) {
        step(.command(command), for: id, now: environment.clock.now())
        if case .cancel = command {
            cancelEffectsWaitingForContext(of: id)
        }
    }

    private func submit(_ request: TransferRequest) {
        // Before the transfer writes, presigns or resolves credentials, so the limitation is what it reports.
        guard !environment.bundle.isAppExtension else {
            refuse(request, with: Self.appExtensionTransfers, because: "this process is an app extension")
            return
        }
        guard phase == .live, transfers[request.id] == nil else {
            // Neither happens: a client submits under the lock its release takes, and an ID is a new UUID. The handle
            // fails rather than waits forever.
            let error = phase == .live ? Self.duplicateTransfer : Self.stoppedTransfers
            refuse(request, with: error, because: phase == .live ? "its ID is in use" : "it is draining")
            return
        }
        lastSequence += 1
        transfers[request.id] = TransferEntry(request, createdAt: environment.clock.date(), sequence: lastSequence)
        if reattach == .idle || reattach == .loading {
            takenInBeforeLoad.insert(request.id)
        }
        step(.start, for: request.id, now: environment.clock.now())
    }

    /// Fails `request`'s handle with `error` and a failed final snapshot; its transfer never starts.
    private func refuse(_ request: TransferRequest, with error: S3Error, because reason: String) {
        let progress = request.machine.progress
        let failed = S3TransferProgress(transferredBytes: progress.transferredBytes, totalBytes: progress.totalBytes, state: .failed)
        request.handle.deliver(.failure(error), final: failed)
        log("refused transfer \(request.id.stringValue): \(reason).")
    }

    // MARK: - Quiescence

    /// Whether no effect is in flight, the writer has acknowledged every write, and the store's records are loaded.
    var isSettled: Bool {
        effects.isEmpty && pendingWrites == 0 && reattach != .loading
    }

    /// Returns once every input yielded before the call has been applied, or at once after the coordinator closed.
    nonisolated func barrier() async {
        await withCheckedContinuation { continuation in
            if case .terminated = inbox.yield(.barrier { continuation.resume() }) {
                continuation.resume()
            }
        }
    }

    /// Returns once every input yielded before the call has been applied, no effect is in flight and the writer has
    /// acknowledged every write. Tests call it instead of sleeping.
    func quiesce() async {
        while true {
            await barrier()
            if isSettled {
                return
            }
            await withCheckedContinuation { settledWaiters.append($0) }
        }
    }

    // MARK: - For tests

    var transferCount: Int {
        transfers.count
    }

    var effectCount: Int {
        effects.count
    }

    /// The contexts bound and still alive, oldest first.
    var liveBoundContexts: [ServiceContext] {
        boundContexts.compactMap(\.context)
    }

    /// How many effects wait for a client's context.
    var effectsWaitingForContext: Int {
        awaitingContext.count
    }

    /// The deadline the wake task is armed for.
    var wakeDeadline: UInt64? {
        wake?.deadline
    }

    /// The `quiesce` calls waiting for the coordinator to settle.
    var settledWaiterCount: Int {
        settledWaiters.count
    }

    // MARK: - Constants, errors and logs

    /// The priority of the coordinator's pump, and so of every task it starts, and of its store writer: the default,
    /// so a background caller's throttled priority doesn't last the coordinator's life, and its work doesn't compete
    /// with the app's UI.
    static let taskPriority = TaskPriority.medium

    /// How long a transfer's presigned URL is valid: 50 minutes. An attempt that starts after it expires is presigned
    /// again (`RetryPolicy`), uncounted when its task waited past it.
    static let presignedURLLifetime: TimeInterval = 3_000

    /// How many parts the coordinator's multipart uploads run at once, together: from a part's copy until its task
    /// ends. A starting value, to be measured (Q21).
    static let partSlotLimit = 4

    static let stoppedTransfers = S3Error.unknown(
        "The transfer could not start because this bucket's transfers were stopping.",
        "Start the transfer again."
    )

    static let duplicateTransfer = S3Error.unknown(
        "The transfer could not start because another transfer has its ID.",
        "Start the transfer again."
    )

    static let appExtensionTransfers = S3Error.configuration(
        "This process is an app extension, and AmplifyS3Client does not support transfers from app extensions.",
        "Start the transfer from the containing app."
    )

    /// The scope's staging directory, whose `create()` takes the coordinator's hold on it.
    var staging: StagingDirectory {
        environment.stagingDirectory(scope).held(by: stagingLock)
    }

    /// Logs `message` after "Transfer coordinator <hash16>"; it names no key and no path.
    func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug("Transfer coordinator \(scope.hash16) \(message)")
    }

    /// Logs `message` as `log(_:)` does, as a warning: for what leaves something behind, such as stored parts.
    func warn(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").warn("Transfer coordinator \(scope.hash16) \(message)")
    }
}
