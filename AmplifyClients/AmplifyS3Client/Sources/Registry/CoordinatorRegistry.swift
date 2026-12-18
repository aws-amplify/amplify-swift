//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The per-process registry of each scope's transfer coordinator and client contexts.
///
/// - A scope has at most one live coordinator, built on its first lease. Its last release sends it `.drain`, and the
///   coordinator drains only if `markInvalidating` agrees that no lease came since. A lease of an invalidating
///   coordinator builds a successor, which waits for it.
/// - A context is held weakly, so registering never keeps a client alive.
/// - A background session's report of the end of its events that no call waits for is kept by scope, for the next
///   call, so it outlives a coordinator that drains before the call comes (§5.10).
///
/// No user code runs under its lock. The lock order is a client's lifecycle lock, then this one.
final class CoordinatorRegistry: @unchecked Sendable {
    // Lock-guarded rather than an actor: its callers are synchronous, such as the client's throwing `init`.

    /// The registry every client uses outside tests.
    static let shared = CoordinatorRegistry()

    private struct WeakContext: Sendable {
        weak var context: ServiceContext?

        init(_ context: ServiceContext) {
            self.context = context
        }
    }

    /// A scope's coordinator and its leases.
    private struct Entry {
        let coordinator: TransferCoordinator
        var leases: Set<UInt64>
        /// Bumped by every lease and by the last release, so a drain sent before a later lease is stale.
        var generation: UInt64
        /// Set once the coordinator drains: the signal it resolves when its store and session are closed.
        var invalidation: InvalidationSignal?
    }

    /// What a scope's entry holds, for tests.
    struct EntryState {
        let coordinator: TransferCoordinator
        let leaseCount: Int
        let generation: UInt64
        let isInvalidating: Bool
    }

    // `@unchecked Sendable`: `contexts`, `finishedBackgroundEvents`, `entries` and `lastLeaseID` are only touched while
    // holding `lock`.
    private let lock = NSLock()
    private var contexts: [TransferScope: [WeakContext]] = [:]
    /// When each scope's session reported the end of its background events with no call waiting, on its clock's
    /// continuous reading.
    private var finishedBackgroundEvents: [TransferScope: UInt64] = [:]
    private var entries: [TransferScope: Entry] = [:]
    private var lastLeaseID: UInt64 = 0
    private let didLoadEntry: (@Sendable () -> Void)?

    /// - Parameter didLoadEntry: Runs under the lock after `register`, or `scope(withHash16:)`, loads a live entry; tests
    ///   drop a last reference there.
    init(didLoadEntry: (@Sendable () -> Void)? = nil) {
        self.didLoadEntry = didLoadEntry
    }

    // MARK: - Coordinators

    /// Leases `scope`'s coordinator. With no coordinator, `make` builds one; with an invalidating one, `make` builds its
    /// successor, given the predecessor's signal. A lease of a live coordinator bumps its generation, which revives it if
    /// its drain is pending.
    ///
    /// `make` runs under the lock, so it must only build the coordinator, which does no I/O.
    func lease(_ scope: TransferScope, make: (_ predecessor: InvalidationSignal?) -> TransferCoordinator) -> CoordinatorLease {
        lock.lock()
        defer { lock.unlock() }
        lastLeaseID &+= 1
        if var entry = entries[scope], entry.invalidation == nil {
            entry.leases.insert(lastLeaseID)
            entry.generation &+= 1
            entries[scope] = entry
            return CoordinatorLease(scope: scope, id: lastLeaseID, coordinator: entry.coordinator, registry: self)
        }
        // The predecessor, if any, is draining, and its drain holds it, so replacing its entry can't deinit it here.
        let coordinator = make(entries[scope]?.invalidation)
        entries[scope] = Entry(coordinator: coordinator, leases: [lastLeaseID], generation: 0)
        return CoordinatorLease(scope: scope, id: lastLeaseID, coordinator: coordinator, registry: self)
    }

    /// Ends lease `id` of `scope`; ending it again does nothing. After the last lease the coordinator gets `.drain`,
    /// with the generation this release moved to.
    ///
    /// The drain is yielded under the lock, which a yield never blocks, so two releases' drains reach the inbox in
    /// generation order.
    func release(_ scope: TransferScope, leaseID id: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[scope], entry.leases.remove(id) != nil else {
            return
        }
        if entry.leases.isEmpty {
            entry.generation &+= 1
            entry.coordinator.inbox.yield(.drain(generation: entry.generation))
        }
        entries[scope] = entry
    }

    /// Marks `scope`'s coordinator invalidating, the drain's one decision against a reviving lease. It succeeds only if
    /// the entry is still `coordinator`'s, is live, has no lease, and is still at `generation`.
    ///
    /// - Returns: The signal the coordinator resolves when its store and session are closed, or `nil` to keep it live.
    func markInvalidating(_ scope: TransferScope, generation: UInt64, coordinator: TransferCoordinator) -> InvalidationSignal? {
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

    /// Forgets `coordinator`'s entry once it has drained, unless a successor has replaced it.
    func didFinishInvalidating(_ scope: TransferScope, coordinator: TransferCoordinator) {
        lock.lock()
        var removed: Entry?
        if entries[scope]?.coordinator === coordinator {
            removed = entries.removeValue(forKey: scope)
        }
        lock.unlock()
        withExtendedLifetime(removed) {}
    }

    /// The scopes with a coordinator, live or invalidating.
    var coordinatorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// What `scope`'s entry holds, or `nil` if it has no coordinator.
    func state(of scope: TransferScope) -> EntryState? {
        lock.lock()
        defer { lock.unlock() }
        return entries[scope].map { entry in
            EntryState(
                coordinator: entry.coordinator,
                leaseCount: entry.leases.count,
                generation: entry.generation,
                isInvalidating: entry.invalidation != nil
            )
        }
    }

    // MARK: - Contexts

    /// Registers `context` weakly for each scope, and forgets released ones. A scope's live coordinator binds it at
    /// once, for the transfers it found in its store (§5.10).
    ///
    /// The contexts it loads stay alive until the lock is released, so one whose last owner lets go meanwhile
    /// deinitializes, with the app objects it owns, outside the lock.
    func register(_ context: ServiceContext, for scopes: Set<TransferScope>) {
        var loaded: [ServiceContext] = []
        lock.lock()
        // Prunes every scope on purpose: nothing else sweeps released contexts, and a process has only a few clients.
        contexts = contexts.compactMapValues { entries in
            let live = entries.filter { entry in
                guard let liveContext = entry.context else {
                    return false
                }
                loaded.append(liveContext)
                didLoadEntry?()
                return true
            }
            return live.isEmpty ? nil : live
        }
        for scope in scopes {
            contexts[scope, default: []].append(WeakContext(context))
            if let entry = entries[scope], entry.invalidation == nil {
                entry.coordinator.inbox.yield(.bind(context))
            }
        }
        lock.unlock()
        withExtendedLifetime(loaded) {}
    }

    /// The live contexts registered for `scope`, oldest first.
    func contexts(for scope: TransferScope) -> [ServiceContext] {
        lock.lock()
        defer { lock.unlock() }
        return contexts[scope]?.compactMap(\.context) ?? []
    }

    /// The scope whose `hash16` is `hash16`, if it has a coordinator, live or invalidating, or a live context registered
    /// for it; `nil` otherwise. A background session's identifier names its scope only by that hash.
    ///
    /// The context it loads stays alive until the lock is released, as in `register`.
    func scope(withHash16 hash16: String) -> TransferScope? {
        var loaded: ServiceContext?
        lock.lock()
        var found = entries.keys.first { $0.hash16 == hash16 }
        if found == nil, let registered = contexts.first(where: { $0.key.hash16 == hash16 }) {
            // One load per weak entry: `lazy.compactMap(\.context).first` loads its result twice, and the second can be nil.
            for entry in registered.value {
                guard let context = entry.context else {
                    continue
                }
                loaded = context
                didLoadEntry?()
                found = registered.key
                break
            }
        }
        lock.unlock()
        withExtendedLifetime(loaded) {}
        return found
    }

    /// The number of context registrations, released ones included; tests check that `register` forgets them.
    var contextEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return contexts.values.reduce(0) { $0 + $1.count }
    }

    /// Whether a thread holds the lock; tests check where a context deinitializes.
    var isLocked: Bool {
        guard lock.try() else {
            return true
        }
        lock.unlock()
        return false
    }

    // MARK: - Background events

    /// Keeps the end of `scope`'s background events, which its session reported at `time`, the clock's continuous
    /// reading, with no call waiting, for the next call, in place of an earlier one.
    func keepFinishedBackgroundEvents(of scope: TransferScope, at time: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        finishedBackgroundEvents[scope] = time
    }

    /// Takes the end of `scope`'s background events kept for the next call: when it was reported, or `nil` if none is.
    func takeFinishedBackgroundEvents(of scope: TransferScope) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return finishedBackgroundEvents.removeValue(forKey: scope)
    }

    /// When the end of `scope`'s background events kept for the next call was reported, without taking it; tests check
    /// that a call took it.
    func keptFinishedBackgroundEvents(of scope: TransferScope) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return finishedBackgroundEvents[scope]
    }
}
