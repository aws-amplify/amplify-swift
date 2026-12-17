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
/// `.invalidated` after the completions of the tasks `invalidateAndCancel()` cancelled. A session refuses a task as
/// `LiveSession` does, with its errors: once it is being invalidated, which URLSession would raise for and the fake
/// counts (probe C2), or has reported `.invalidated`; and for the resume data and upload files `LiveSession` refuses.
///
/// - Note: `@unchecked Sendable`: every `var` is only touched while holding `lock`.
final class FakeTransport: TransferTransport, @unchecked Sendable {
    /// Holds every `openSession` until it opens.
    private let openGate: Gate?
    /// Holds every session's `.invalidated` until it opens.
    private let invalidationGate: Gate?
    /// Holds every `makeTask` until it opens.
    fileprivate let taskGate: Gate?
    /// Holds every `cancelProducingResumeData` until it opens.
    fileprivate let pauseGate: Gate?
    /// The events a task reports as soon as it is resumed.
    private let onResume: @Sendable (TaskTag) -> [SessionEvent]
    /// The resume data an unfinished download gives when it is cancelled for it; none by default.
    fileprivate let resumeData: @Sendable (TaskTag) -> Data?
    /// The `ETag` of the response a task got; none by default.
    fileprivate let responseETag: @Sendable (TaskTag) -> String?

    private let lock = NSLock()
    private var live: [String: Int] = [:]
    private var opened = 0
    private var stagings: [StagingDirectory] = []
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
        pauseGate: Gate? = nil,
        onResume: @escaping @Sendable (TaskTag) -> [SessionEvent] = { _ in [] },
        resumeData: @escaping @Sendable (TaskTag) -> Data? = { _ in nil },
        responseETag: @escaping @Sendable (TaskTag) -> String? = { _ in nil }
    ) {
        self.openGate = openGate
        self.invalidationGate = invalidationGate
        self.taskGate = taskGate
        self.pauseGate = pauseGate
        self.onResume = onResume
        self.resumeData = resumeData
        self.responseETag = responseETag
    }

    /// A transport whose every task succeeds with HTTP 200 once it is resumed, as an upload does: with an ETag, and no
    /// body or file. A test that needs a download's response scripts one with `response(_:body:file:)`.
    static func completingEveryTask(openGate: Gate? = nil, invalidationGate: Gate? = nil) -> FakeTransport {
        FakeTransport(openGate: openGate, invalidationGate: invalidationGate, onResume: { tag in
            [.completed(tag, .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag\""])))]
        })
    }

    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        await openGate?.wait()
        let session = FakeSession(identifier: scope.sessionIdentifier, events: events, transport: self)
        locked {
            opened += 1
            stagings.append(staging)
            live[session.identifier, default: 0] += 1
            if live[session.identifier, default: 0] > 1 {
                violations += 1
            }
            allSessions.append(session)
        }
        return session
    }

    /// Reports `event` from the newest session, as its delegate would; `.invalidated` there is a system invalidation.
    func emit(_ event: SessionEvent) {
        sessions.last?.emit(event)
    }

    /// Finishes `tag`'s task in the newest session without reporting it, as URLSession has a task it hasn't reported
    /// the completion of yet: cancelling it then gives no resume data, and reports nothing.
    func finishWithoutReporting(_ tag: TaskTag) {
        sessions.last?.finishWithoutReporting(tag)
    }

    /// The sessions opened, oldest first.
    var sessions: [FakeSession] {
        locked { allSessions }
    }

    var openCount: Int {
        locked { opened }
    }

    /// The staging directory each session was opened with, oldest first.
    var stagingDirectories: [StagingDirectory] {
        locked { stagings }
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

    /// Reports the session's `.invalidated` once the invalidation gate opens.
    fileprivate func invalidate(_ session: FakeSession) {
        guard let gate = invalidationGate else {
            return session.emit(.invalidated)
        }
        Task {
            await gate.wait()
            session.emit(.invalidated)
        }
    }

    /// Stops counting `session` as live, as it reports `.invalidated`.
    fileprivate func recordInvalidated(_ session: FakeSession) {
        locked { live[session.identifier, default: 0] -= 1 }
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
        if let refusal = LiveSession.refusal(of: request) {
            throw refusal
        }
        let task = FakeTask(tag: tag, request: request, session: self)
        guard add(task) else {
            transport?.recordMadeOnInvalidSession()
            throw LiveSession.closing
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
    /// reports nothing. `.invalidated` ends the session: it stops being live and makes no more tasks.
    func emit(_ event: SessionEvent) {
        lock.lock()
        let isOver = hasReportedInvalidation
        switch event {
        case .completed(let tag, _):
            tasks[tag]?.markFinished()
        case .invalidated:
            hasReportedInvalidation = true
        case .progress:
            break
        }
        lock.unlock()
        guard !isOver else {
            return
        }
        if case .invalidated = event {
            transport?.recordInvalidated(self)
        }
        events(event)
    }

    fileprivate func finishWithoutReporting(_ tag: TaskTag) {
        lock.lock()
        tasks[tag]?.markFinished()
        lock.unlock()
    }

    /// Keeps `task`, unless the session is being invalidated or is invalid.
    private func add(_ task: FakeTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelling, !hasReportedInvalidation else {
            return false
        }
        tasks[task.tag] = task
        return true
    }

    fileprivate func resumeData(for tag: TaskTag) -> Data? {
        transport?.resumeData(tag)
    }

    fileprivate func waitForPauseGate() async {
        await transport?.pauseGate?.wait()
    }

    fileprivate func responseETag(for tag: TaskTag) -> String? {
        transport?.responseETag(tag)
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
/// completion with `NSURLErrorCancelled`; an unfinished download cancelled for its resume data gives the transport's.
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

    func cancelProducingResumeData() async -> Data? {
        await session?.waitForPauseGate()
        guard markFinished() else {
            return nil
        }
        let data: Data? = if case .upload = request { nil } else { session?.resumeData(for: tag) }
        session?.cancelled(self)
        return data
    }

    var responseETag: String? {
        session?.responseETag(for: tag)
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
