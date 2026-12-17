//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The state behind an `S3Operation`: the transfer's one result, the tasks awaiting it, its progress streams and its
/// command sink. The transfer coordinator drives it through `update` and `finish`.
///
/// - The first `finish` wins; after it, updates and commands change nothing.
/// - Waiters are resumed and streams yielded to only after the lock is released. Each stream has at most one snapshot
///   pending, the newest, and one thread at a time delivers them, so each stream gets its snapshots in the order the
///   handle stored them. A caller that stores a snapshot while another thread delivers only queues it. That hand-off is
///   a flag, not a lock, so the scheduler can't raise the delivering thread's priority: a starved low-priority one,
///   such as an app task in `progress()`, holds up every stream, the final snapshot included, after `finish` has
///   returned and `value` has resolved. Nothing may assume a stream has the final snapshot when `finish` returns.
/// - Only `send` calls out under the lock, so commands keep their call order and none follows the terminal state. The
///   control may hold the handle until a command is applied, so a handle outlives the commands it sent.
/// - A progress stream holds the handle until it ends or its consumer goes away, so the consumer outlives a dropped
///   `S3Operation`. Such a stream can't read `value`, so a live handle doesn't mean anything can; only a live
///   `S3Operation` does. Before iOS 15.4, macOS 12.3 and tvOS 15.4, a stream that is dropped or broken out of stays
///   until the terminal state, and so does the handle, with its `handleReleased`; only cancelling the task that
///   iterates it removes it sooner, once its loop is waiting in `next()`.
///
/// - Note: `@unchecked Sendable`: every `var` is only touched while holding `lock`. It is a lock-guarded class rather
///   than an actor because `S3Operation`'s `state`, `progress`, `pause()`, `resume()` and `cancel()`, and the release
///   in `deinit`, are synchronous.
final class TransferHandle<Value: Sendable>: @unchecked Sendable {
    let id: TransferID
    private let control: any TransferControl
    private let willDeliver: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var latest: S3TransferProgress
    private var result: Result<Value, S3Error>?
    private var waiters: [UInt64: CheckedContinuation<Value, Error>] = [:]
    private var subscribers: [UInt64: AsyncStream<S3TransferProgress>.Continuation] = [:]
    private var lastToken: UInt64 = 0
    private var pending: [UInt64: Delivery] = [:]
    private var isDelivering = false

    /// The snapshot a stream gets next.
    private struct Delivery {
        let stream: AsyncStream<S3TransferProgress>.Continuation
        let snapshot: S3TransferProgress
        /// Whether the stream ends after it.
        let isFinal: Bool
    }

    /// - Parameter willDeliver: Runs before each pass over the pending snapshots, outside the lock; tests store another
    ///   snapshot there, or hold the delivering thread.
    init(
        id: TransferID,
        initial: S3TransferProgress,
        control: any TransferControl,
        willDeliver: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.latest = initial
        self.control = control
        self.willDeliver = willDeliver
    }

    deinit {
        control.handleReleased(id)
    }

    /// The latest snapshot; once finished, the final one.
    var snapshot: S3TransferProgress {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// The stored result at once, or the one `finish` stores. Every read goes through `addWaiter`, which looks for a
    /// stored result first, so a read that races `finish` takes the path a later read takes.
    ///
    /// A task that is cancelled before the result arrives throws `CancellationError`, and the transfer runs on; but if
    /// that task held the handle's last reference, a transfer that isn't persisted is then cancelled, since nothing
    /// could get its result.
    var value: Value {
        get async throws {
            let token = reserveToken()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    addWaiter(continuation, token: token)
                }
            } onCancel: {
                removeWaiter(token)?.resume(throwing: CancellationError())
            }
        }
    }

    /// A new stream: the latest snapshot, then every later one, ending after the final one. It keeps only the newest
    /// snapshot its consumer has not read. After the terminal state it holds just the final snapshot, already finished.
    func progress() -> AsyncStream<S3TransferProgress> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: S3TransferProgress.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let token = reserveToken()
        // Holds the handle until the stream terminates.
        continuation.onTermination = { [self] _ in
            removeSubscriber(token)
        }
        lock.lock()
        guard result == nil else {
            let final = latest
            lock.unlock()
            continuation.yield(final)
            continuation.finish()
            return stream
        }
        subscribers[token] = continuation
        pending[token] = Delivery(stream: continuation, snapshot: latest, isFinal: false)
        let delivers = claimDelivery()
        lock.unlock()
        if delivers {
            deliver()
        }
        return stream
    }

    /// Stores `snapshot` and queues it for every stream, in place of one a stream has not been given yet. If another
    /// thread is delivering, that thread yields it, possibly after this returns. After the terminal state it does
    /// nothing.
    func update(_ snapshot: S3TransferProgress) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        latest = snapshot
        let delivers = enqueue(snapshot, isFinal: false)
        lock.unlock()
        if delivers {
            deliver()
        }
    }

    /// Stores the result and the final snapshot unless a result is stored already: the first call wins. The winner
    /// queues the final snapshot for every stream, which then ends, resumes every waiter and stops the commands. If no
    /// other thread is delivering, it yields the final snapshots before it resumes the waiters, so a task that `value`
    /// resumes finds the final snapshot in every stream. As with `update`, a thread already delivering may yield the
    /// final snapshot after this returns, and after the waiters have resumed.
    ///
    /// - Returns: Whether this call stored its result; a later call changes nothing.
    @discardableResult
    func finish(_ result: Result<Value, S3Error>, final: S3TransferProgress) -> Bool {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return false
        }
        self.result = result
        latest = final
        let resumed = waiters.values
        waiters = [:]
        let delivers = enqueue(final, isFinal: true)
        subscribers = [:]
        lock.unlock()
        if delivers {
            deliver()
        }
        for waiter in resumed {
            waiter.resume(with: result)
        }
        return true
    }

    /// Forwards `command` to the control, with the handle as its sender, under the lock, so commands keep their call
    /// order and none can follow the terminal state. After the terminal state it does nothing.
    func send(_ command: TransferCommand) {
        lock.lock()
        defer { lock.unlock() }
        guard result == nil else {
            return
        }
        control.send(command, for: id, from: self)
    }

    /// The tasks awaiting `value`; tests check that a cancelled one is removed.
    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// The streams later snapshots go to; `finish` clears it. Tests check that one whose consumer went away is removed.
    var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.count
    }

    /// A key for a waiter or a stream.
    private func reserveToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        lastToken &+= 1
        return lastToken
    }

    /// Resumes `continuation` at once with the stored result, or with `CancellationError` if its task is cancelled;
    /// otherwise keeps it for `finish`. A cancel either shows in the check, made under the lock, or comes after the
    /// waiter is kept, where `onCancel` finds it.
    private func addWaiter(_ continuation: CheckedContinuation<Value, Error>, token: UInt64) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        } else {
            waiters[token] = continuation
            lock.unlock()
        }
    }

    private func removeWaiter(_ token: UInt64) -> CheckedContinuation<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return waiters.removeValue(forKey: token)
    }

    private func removeSubscriber(_ token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        subscribers[token] = nil
        pending[token] = nil
    }

    /// Makes `snapshot` every stream's pending one, in place of any it has not been given yet, so nothing piles up
    /// however fast snapshots arrive. Call it holding `lock`; it returns whether the caller must `deliver` after
    /// unlocking.
    private func enqueue(_ snapshot: S3TransferProgress, isFinal: Bool) -> Bool {
        guard !subscribers.isEmpty else {
            return false
        }
        for (token, stream) in subscribers {
            pending[token] = Delivery(stream: stream, snapshot: snapshot, isFinal: isFinal)
        }
        return claimDelivery()
    }

    /// Whether the caller becomes the delivering thread, because no other thread is. Call it holding `lock`.
    private func claimDelivery() -> Bool {
        guard !isDelivering else {
            return false
        }
        isDelivering = true
        return true
    }

    /// Delivers the pending snapshots until there are none, outside the lock. One thread delivers at a time and a pass
    /// gives a stream at most one snapshot, so each stream gets its snapshots in the order they were stored.
    private func deliver() {
        while let batch = takePending() {
            willDeliver?()
            for delivery in batch {
                delivery.stream.yield(delivery.snapshot)
                if delivery.isFinal {
                    delivery.stream.finish()
                }
            }
        }
    }

    /// The pending deliveries, or `nil` when there are none; then this thread stops delivering.
    private func takePending() -> [Delivery]? {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else {
            isDelivering = false
            return nil
        }
        let batch = Array(pending.values)
        pending.removeAll(keepingCapacity: true)
        return batch
    }
}
