//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

/// Records what handles send it, in order.
///
/// - Note: `@unchecked Sendable`: `log` is only touched while holding `lock`.
final class RecordingTransferControl: TransferControl, @unchecked Sendable {
    enum Event: Equatable {
        case command(TransferCommand, TransferID)
        case released(TransferID)
    }

    private let lock = NSLock()
    private var log: [Event] = []

    /// Everything received, in order.
    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    /// The commands received, in order.
    var commands: [TransferCommand] {
        events.compactMap { event in
            guard case .command(let command, _) = event else {
                return nil
            }
            return command
        }
    }

    /// Records `command`, and doesn't keep `handle`, so a handle's release comes when the test lets go of it.
    func send(_ command: TransferCommand, for id: TransferID, from handle: any AnyObject & Sendable) {
        lock.lock()
        log.append(.command(command, id))
        lock.unlock()
    }

    func handleReleased(_ id: TransferID) {
        lock.lock()
        log.append(.released(id))
        lock.unlock()
    }
}

/// Holds each command until the test lets it go, then records it; the test records when its `finish` returns, so the
/// log shows which came first. Unlike a real control, `send` blocks.
///
/// - Note: `@unchecked Sendable`: `log` is only touched while holding `lock`.
final class HoldingTransferControl: TransferControl, @unchecked Sendable {
    enum Event: Equatable {
        case command(TransferCommand)
        case finishReturned
    }

    /// Signalled as each command arrives, before it is held.
    let arrived = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var log: [Event] = []

    /// Everything recorded, in order.
    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    /// Lets the held command go on.
    func letGo() {
        release.signal()
    }

    func record(_ event: Event) {
        lock.lock()
        log.append(event)
        lock.unlock()
    }

    /// Holds the command for at most 10 seconds, so a failing test can't hang. It doesn't keep `handle`.
    func send(_ command: TransferCommand, for id: TransferID, from handle: any AnyObject & Sendable) {
        arrived.signal()
        _ = release.wait(timeout: .now() + 10)
        record(.command(command))
    }

    func handleReleased(_ id: TransferID) {}
}

/// A handle's `willDeliver` hook that holds the delivering thread at the start of its next passes, each until the test
/// lets it go.
///
/// - Note: `@unchecked Sendable`: `armed` and `held` are only touched while holding `lock`.
final class DeliveryHold: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var armed = 0
    private var held = 0

    /// The passes held so far.
    var heldCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    /// Holds the next `passes` passes.
    func arm(passes: Int) {
        lock.lock()
        armed = passes
        lock.unlock()
    }

    /// Lets the held pass go on.
    func letGo() {
        release.signal()
    }

    /// Holds this pass if armed, for at most 10 seconds, so a failing test can't hang.
    func run() {
        lock.lock()
        guard armed > 0 else {
            lock.unlock()
            return
        }
        armed -= 1
        held += 1
        lock.unlock()
        _ = release.wait(timeout: .now() + 10)
    }
}

/// Records the snapshots of the progress stream it consumes, so a test can wait for them.
///
/// - Note: `@unchecked Sendable`: `received` and `ended` are only touched while holding `lock`.
final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [S3TransferProgress] = []
    private var ended = false

    /// Every snapshot so far, in order.
    var snapshots: [S3TransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    /// Whether `consume` has returned: the stream ended, or its task was cancelled.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }

    /// Iterates `stream` to its end, or until the task is cancelled.
    func consume(_ stream: AsyncStream<S3TransferProgress>) async {
        for await snapshot in stream {
            append(snapshot)
        }
        markEnded()
    }

    private func append(_ snapshot: S3TransferProgress) {
        lock.lock()
        received.append(snapshot)
        lock.unlock()
    }

    /// Waits for the stream to end, for at most `timeout` seconds, and then for `consumer`, which is cancelled if the
    /// stream is still open by then; so a stream that never ends fails the test instead of hanging it.
    ///
    /// - Returns: Whether the stream ended within the timeout.
    func waitForEnd(of consumer: Task<Void, Never>, timeout: TimeInterval = 10) async -> Bool {
        await waitForAllToEnd([(self, consumer)], timeout: timeout)
    }

    private func markEnded() {
        lock.lock()
        ended = true
        lock.unlock()
    }
}

/// Starts a task that records `stream` into a new recorder. It is given the stream, not its operation, so the task
/// holds only the stream.
func startRecording(_ stream: AsyncStream<S3TransferProgress>) -> (ProgressRecorder, Task<Void, Never>) {
    let recorder = ProgressRecorder()
    return (recorder, Task { await recorder.consume(stream) })
}

/// Waits for every stream to end, for at most `timeout` seconds in all, and then for their consumers, cancelling those
/// whose stream is still open by then; so a stream that never ends fails the test instead of hanging it.
///
/// - Returns: Whether every stream ended within the timeout.
func waitForAllToEnd(_ streams: [(ProgressRecorder, Task<Void, Never>)], timeout: TimeInterval = 10) async -> Bool {
    let ended = await waitUntil(timeout: timeout) { streams.allSatisfy { recorder, _ in recorder.isFinished } }
    for (recorder, consumer) in streams where !recorder.isFinished {
        consumer.cancel()
    }
    for (_, consumer) in streams {
        await consumer.value
    }
    return ended
}

/// What `body` returns, from a task of its own, or a test failure once `timeout` seconds pass first; the task is then
/// cancelled, which ends a stream it iterates, and left behind. `swift test` has no per-test timeout, so a waiter that
/// is never resumed, or a stream that never ends, then fails the test instead of stalling the run. Once `body` returns,
/// this waits for its task to end, so whatever `body` captured is released by the time this returns.
func bounded<Value: Sendable>(
    timeout: TimeInterval = 10,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let outcome = Outcome<Value>()
    let task = Task {
        do {
            let value = try await body()
            outcome.set(.success(value))
        } catch {
            outcome.set(.failure(error))
        }
    }
    let returned = await waitUntil(timeout: timeout) { outcome.result != nil }
    guard returned, let result = outcome.result else {
        task.cancel()
        XCTFail("Still waiting after \(timeout) s", file: file, line: line)
        throw TimedOut()
    }
    await task.value
    return try result.get()
}

/// What `bounded` throws when its body is still running at the timeout.
struct TimedOut: Error {}

/// The result of one task, for another to read.
///
/// - Note: `@unchecked Sendable`: `stored` is only touched while holding `lock`.
final class Outcome<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<Value, Error>?

    var result: Result<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ result: Result<Value, Error>) {
        lock.lock()
        stored = result
        lock.unlock()
    }
}

/// Runs the action it was armed with once, from whichever thread calls `run` first.
///
/// - Note: `@unchecked Sendable`: `action` is only touched while holding `lock`.
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    func arm(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        self.action = action
        lock.unlock()
    }

    func run() {
        lock.lock()
        let armed = action
        action = nil
        lock.unlock()
        armed?()
    }
}

/// Snapshots of a 100-byte transfer.
extension S3TransferProgress {
    static let waiting = S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting)
    static let completed = S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed)

    static func inProgress(_ bytes: Int64) -> S3TransferProgress {
        S3TransferProgress(transferredBytes: bytes, totalBytes: 100, state: .inProgress)
    }

    static func paused(_ bytes: Int64) -> S3TransferProgress {
        S3TransferProgress(transferredBytes: bytes, totalBytes: 100, state: .paused)
    }

    static func cancelled(_ bytes: Int64) -> S3TransferProgress {
        S3TransferProgress(transferredBytes: bytes, totalBytes: 100, state: .cancelled)
    }
}
