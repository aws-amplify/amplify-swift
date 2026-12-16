//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A transport of fake sessions and tasks, whose events the test scripts. It counts the sessions live on each session
/// identifier, so a test sees two at once, and records every task it makes, with its request, resumes and cancels.
///
/// Like URLSession, a cancelled task reports its completion with `NSURLErrorCancelled`, and a session reports
/// `.invalidated` after the completions of the tasks `invalidateAndCancel()` cancelled. Where URLSession would raise,
/// for a task made on a session being invalidated, the fake throws and counts it (probe C2).
///
/// - Note: `@unchecked Sendable`: every `var` is only touched while holding `lock`.
final class FakeTransport: TransferTransport, @unchecked Sendable {
    /// Holds every `openSession` until it opens.
    private let openGate: Gate?
    /// Holds every session's `.invalidated` until it opens.
    private let invalidationGate: Gate?
    /// Holds every `makeTask` until it opens.
    fileprivate let taskGate: Gate?
    /// The events a task reports as soon as it is resumed.
    private let onResume: @Sendable (TaskTag) -> [SessionEvent]

    private let lock = NSLock()
    private var live: [String: Int] = [:]
    private var opened = 0
    private var violations = 0
    private var allSessions: [FakeSession] = []
    private var made: [TaskTag] = []
    private var requests: [TransportRequest] = []
    private var resumed: [TaskTag] = []
    private var cancelled: [TaskTag] = []
    private var waiting = 0
    private var madeOnInvalid = 0

    init(
        openGate: Gate? = nil,
        invalidationGate: Gate? = nil,
        taskGate: Gate? = nil,
        onResume: @escaping @Sendable (TaskTag) -> [SessionEvent] = { _ in [] }
    ) {
        self.openGate = openGate
        self.invalidationGate = invalidationGate
        self.taskGate = taskGate
        self.onResume = onResume
    }

    /// A transport whose every task succeeds with HTTP 200 once it is resumed, as an upload does: with an ETag, and no
    /// body or file. A test that needs a download's response scripts one with `response(_:body:file:)`.
    static func completingEveryTask(openGate: Gate? = nil, invalidationGate: Gate? = nil) -> FakeTransport {
        FakeTransport(openGate: openGate, invalidationGate: invalidationGate) { tag in
            [.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag\""])))]
        }
    }

    func openSession(
        for scope: TransferScope,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        await openGate?.wait()
        let session = FakeSession(identifier: scope.sessionIdentifier, events: events, transport: self)
        locked {
            opened += 1
            live[session.identifier, default: 0] += 1
            if live[session.identifier, default: 0] > 1 {
                violations += 1
            }
            allSessions.append(session)
        }
        return session
    }

    /// Reports `event` from the newest session, as its delegate would.
    func emit(_ event: SessionEvent) {
        sessions.last?.emit(event)
    }

    /// The sessions opened, oldest first.
    var sessions: [FakeSession] {
        locked { allSessions }
    }

    var openCount: Int {
        locked { opened }
    }

    /// The sessions opened and not invalid yet, on every identifier.
    var liveSessionCount: Int {
        locked { live.values.reduce(0, +) }
    }

    /// How many times a session opened while another on its identifier was live.
    var twoLiveViolations: Int {
        locked { violations }
    }

    var madeTags: [TaskTag] {
        locked { made }
    }

    /// The requests of the tasks made, in the order they were made.
    var madeRequests: [TransportRequest] {
        locked { requests }
    }

    var resumedTags: [TaskTag] {
        locked { resumed }
    }

    var cancelledTags: [TaskTag] {
        locked { cancelled }
    }

    /// The `makeTask` calls the task gate holds.
    var waitingTaskCount: Int {
        locked { waiting }
    }

    /// The tasks asked of a session that was being invalidated, which URLSession would raise for.
    var tasksMadeOnInvalidSessions: Int {
        locked { madeOnInvalid }
    }

    fileprivate func recordMade(_ task: FakeTask) {
        locked {
            made.append(task.tag)
            requests.append(task.request)
        }
    }

    fileprivate func recordWaiting(_ change: Int) {
        locked { waiting += change }
    }

    fileprivate func recordMadeOnInvalidSession() {
        locked { madeOnInvalid += 1 }
    }

    fileprivate func recordResumed(_ tag: TaskTag) -> [SessionEvent] {
        locked { resumed.append(tag) }
        return onResume(tag)
    }

    fileprivate func recordCancelled(_ tag: TaskTag) {
        locked { cancelled.append(tag) }
    }

    /// Reports the session's `.invalidated` once the invalidation gate opens, and stops counting it as live then.
    fileprivate func invalidate(_ session: FakeSession) {
        let gate = invalidationGate
        let finish: @Sendable () -> Void = { [self] in
            locked { live[session.identifier, default: 0] -= 1 }
            session.emitInvalidated()
        }
        guard let gate else {
            return finish()
        }
        Task {
            await gate.wait()
            finish()
        }
    }

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// A fake session; see `FakeTransport`. Once it has reported `.invalidated` it reports nothing more.
///
/// - Note: `@unchecked Sendable`: `tasks`, `isCancelling` and `hasReportedInvalidation` are only touched while holding
///   `lock`.
final class FakeSession: TransferSession, @unchecked Sendable {
    let identifier: String
    private let events: @Sendable (SessionEvent) -> Void
    private weak var transport: FakeTransport?
    private let lock = NSLock()
    private var tasks: [TaskTag: FakeTask] = [:]
    private var isCancelling = false
    private var hasReportedInvalidation = false

    init(identifier: String, events: @escaping @Sendable (SessionEvent) -> Void, transport: FakeTransport) {
        self.identifier = identifier
        self.events = events
        self.transport = transport
    }

    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask {
        if let gate = transport?.taskGate {
            transport?.recordWaiting(1)
            await gate.wait()
            transport?.recordWaiting(-1)
        }
        let task = FakeTask(tag: tag, request: request, session: self)
        guard add(task) else {
            transport?.recordMadeOnInvalidSession()
            throw URLError(.unknown)
        }
        transport?.recordMade(task)
        return task
    }

    func invalidateAndCancel() {
        lock.lock()
        let unfinished = isCancelling ? [] : Array(tasks.values)
        isCancelling = true
        lock.unlock()
        for task in unfinished {
            task.cancel()
        }
        transport?.invalidate(self)
    }

    /// Reports `event`, as the session's delegate would. A completion finishes its task, so cancelling it later
    /// reports nothing.
    func emit(_ event: SessionEvent) {
        lock.lock()
        let isOver = hasReportedInvalidation
        if case .completed(let tag, _) = event {
            tasks[tag]?.markFinished()
        }
        lock.unlock()
        if !isOver {
            events(event)
        }
    }

    /// Keeps `task`, unless the session is being invalidated.
    private func add(_ task: FakeTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelling else {
            return false
        }
        tasks[task.tag] = task
        return true
    }

    fileprivate func emitInvalidated() {
        emit(.invalidated)
        lock.lock()
        hasReportedInvalidation = true
        lock.unlock()
    }

    fileprivate func resumed(_ task: FakeTask) {
        for event in transport?.recordResumed(task.tag) ?? [] {
            emit(event)
        }
    }

    fileprivate func cancelled(_ task: FakeTask) {
        transport?.recordCancelled(task.tag)
        emit(.completed(task.tag, .failure(URLError(.cancelled))))
    }
}

/// A fake task: resuming it reports the transport's scripted events, and cancelling an unfinished one reports its
/// completion with `NSURLErrorCancelled`.
///
/// - Note: `@unchecked Sendable`: `isFinished` is only touched while holding `lock`.
final class FakeTask: TransferTask, @unchecked Sendable {
    let tag: TaskTag
    let request: TransportRequest
    private weak var session: FakeSession?
    private let lock = NSLock()
    private var isFinished = false

    init(tag: TaskTag, request: TransportRequest, session: FakeSession) {
        self.tag = tag
        self.request = request
        self.session = session
    }

    func resume() {
        session?.resumed(self)
    }

    func cancel() {
        if markFinished() {
            session?.cancelled(self)
        }
    }

    /// Marks the task finished; `false` if it already was.
    @discardableResult
    fileprivate func markFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasFinished = isFinished
        isFinished = true
        return !wasFinished
    }
}
