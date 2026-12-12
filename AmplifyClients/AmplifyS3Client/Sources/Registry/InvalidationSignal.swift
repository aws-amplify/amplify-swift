//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Resolved once a draining coordinator has closed its store and its session. Its successor waits for it before opening
/// either, and resolves its own signal only after it, so the signals chain from the oldest coordinator on.
///
/// - Note: `@unchecked Sendable`: `resolved` and `waiters` are only touched while holding `lock`.
final class InvalidationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Resolves the signal, resuming every waiter outside the lock. Calling it again does nothing.
    func resolve() {
        lock.lock()
        resolved = true
        let resumed = waiters
        waiters = []
        lock.unlock()
        for waiter in resumed {
            waiter.resume()
        }
    }

    /// The tasks waiting for the signal; tests check that one is.
    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// Returns once the signal is resolved.
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if resolved {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}
