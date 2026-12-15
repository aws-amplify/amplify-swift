//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The per-process registry of each scope's client contexts. A context is held weakly, so registering never keeps a
/// client alive.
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

    // `@unchecked Sendable`: `contexts` is only touched while holding `lock`.
    private let lock = NSLock()
    private var contexts: [TransferScope: [WeakContext]] = [:]
    private let didLoadEntry: (@Sendable () -> Void)?

    /// - Parameter didLoadEntry: Runs under the lock after `register` loads a live entry; tests drop a last reference
    ///   there.
    init(didLoadEntry: (@Sendable () -> Void)? = nil) {
        self.didLoadEntry = didLoadEntry
    }

    /// Registers `context` weakly for each scope, and forgets released ones.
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

    /// The number of entries, released ones included; tests check that `register` forgets them.
    var entryCount: Int {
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
}
