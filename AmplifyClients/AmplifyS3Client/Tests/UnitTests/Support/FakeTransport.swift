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
/// As a background session after a relaunch, the first session opened can have an earlier launch's tasks, which it
/// lists with the ones it made; a test reports their events with `emit(_:)`, before or after the listing, which
/// `listGate` holds. Each task has a `taskIdentifier` of its own, counted across the transport's sessions from 1, an
/// earlier launch's tasks first, so an earlier task and a restart that repeats its tag are told apart, as URLSession
/// tells them.
///
/// - Note: `@unchecked Sendable`: every `var` is only touched while holding `lock`.
final class FakeTransport: TransferTransport, @unchecked Sendable {
    /// Holds every `openSession` until it opens.
    private let openGate: Gate?
    /// Holds every session's `.invalidated` until it opens.
    private let invalidationGate: Gate?
    /// Holds every `makeTask` until it opens.
    fileprivate let taskGate: Gate?
    /// Holds each `makeTask` that `holdsMade` picks once its task is made and kept, before it returns, until it opens.
    fileprivate let madeGate: Gate?
    fileprivate let holdsMade: @Sendable (TaskTag) -> Bool
    /// Holds every `cancelProducingResumeData` until it opens.
    fileprivate let pauseGate: Gate?
    /// Holds every `allTasks()` until it opens.
    fileprivate let listGate: Gate?
    /// The descriptions of the earlier launch's tasks the first session has.
    private let earlierTasks: [String?]
    /// The events a task reports as soon as it is resumed.
    private let onResume: @Sendable (TaskTag) -> [SessionEvent]
    /// The resume data an unfinished download gives when it is cancelled for it; none by default.
    fileprivate let resumeData: @Sendable (TaskTag) -> Data?
    /// The `ETag` of the response a task got; none by default.
    fileprivate let responseETag: @Sendable (TaskTag) -> String?
    /// The bytes of its body a task has sent, as URLSession's `countOfBytesSent` counts them; none by default.
    fileprivate let bytesSent: @Sendable (TaskTag) -> Int64
    /// Whether its sessions keep an earlier launch's tasks, as a background session does; `false` by default, as on
    /// macOS, so a test's age rule is the same on every platform.
    let keepsEarlierLaunchesTasks: Bool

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
    private var waitingMade = 0
    private var madeOnInvalid = 0
    private var earlier: [FakeTask] = []
    private var listings = 0
    private var waitingListings = 0
    private var priorities: [TaskPriority] = []
    private var lastTaskIdentifier = 0

    /// - Parameter earlierTasks: The `taskDescription`s of the tasks the first session opened has, as a background
    ///   session keeps an earlier launch's. One with no tag of `TaskTag`'s format gets a tag of its own, of no
    ///   transfer, and reports nothing, as the delegate ignores it. Each runs until it is cancelled or its completion is
    ///   emitted.
    init(
        openGate: Gate? = nil,
        invalidationGate: Gate? = nil,
        taskGate: Gate? = nil,
        madeGate: Gate? = nil,
        holdsMade: @escaping @Sendable (TaskTag) -> Bool = { _ in true },
        pauseGate: Gate? = nil,
        listGate: Gate? = nil,
        earlierTasks: [String?] = [],
        onResume: @escaping @Sendable (TaskTag) -> [SessionEvent] = { _ in [] },
        resumeData: @escaping @Sendable (TaskTag) -> Data? = { _ in nil },
        responseETag: @escaping @Sendable (TaskTag) -> String? = { _ in nil },
        bytesSent: @escaping @Sendable (TaskTag) -> Int64 = { _ in 0 },
        keepsEarlierLaunchesTasks: Bool = false
    ) {
        self.openGate = openGate
        self.invalidationGate = invalidationGate
        self.taskGate = taskGate
        self.madeGate = madeGate
        self.holdsMade = holdsMade
        self.pauseGate = pauseGate
        self.listGate = listGate
        self.earlierTasks = earlierTasks
        self.onResume = onResume
        self.resumeData = resumeData
        self.responseETag = responseETag
        self.bytesSent = bytesSent
        self.keepsEarlierLaunchesTasks = keepsEarlierLaunchesTasks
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
        let priority = Task.currentPriority
        let isFirst = locked {
            opened += 1
            priorities.append(priority)
            stagings.append(staging)
            live[session.identifier, default: 0] += 1
            if live[session.identifier, default: 0] > 1 {
                violations += 1
            }
            allSessions.append(session)
            return opened == 1
        }
        if isFirst {
            let tasks = earlierTasks.enumerated().map { index, description in
                let tag = TaskTag(taskDescription: description)
                return FakeTask(
                    tag: tag ?? TaskTag(transfer: TransferID("untagged-\(index)"), part: 0, attempt: 1),
                    request: .download(URLRequest(url: URL(string: "https://my-app-bucket.s3.amazonaws.com/earlier")!)),
                    session: session,
                    identifier: makeTaskIdentifier(),
                    taskDescription: description,
                    reportsEvents: tag != nil
                )
            }
            session.adopt(tasks)
            locked { earlier = tasks }
        }
        return session
    }

    /// The tasks of the earlier launch the first session had, in the order given.
    var earlierLaunchTasks: [FakeTask] {
        locked { earlier }
    }

    /// How many times a session listed its tasks.
    var listingCount: Int {
        locked { listings }
    }

    /// The `allTasks()` calls the list gate holds.
    var waitingListingCount: Int {
        locked { waitingListings }
    }

    fileprivate func recordListing(waiting change: Int) {
        locked {
            waitingListings += change
            if change < 0 {
                listings += 1
            }
        }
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

    /// The priority each `openSession` ran at, oldest first.
    var openPriorities: [TaskPriority] {
        locked { priorities }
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

    /// The `makeTask` calls the made gate holds, whose tasks are made.
    var waitingMadeTaskCount: Int {
        locked { waitingMade }
    }

    /// The tasks asked of a session that was being invalidated, which URLSession would raise for.
    var tasksMadeOnInvalidSessions: Int {
        locked { madeOnInvalid }
    }

    /// The next task's `taskIdentifier`.
    fileprivate func makeTaskIdentifier() -> Int {
        locked {
            lastTaskIdentifier += 1
            return lastTaskIdentifier
        }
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

    fileprivate func recordWaitingMade(_ change: Int) {
        locked { waitingMade += change }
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
    /// By `taskIdentifier`: an earlier launch's task and a restart's can share a tag.
    private var tasks: [Int: FakeTask] = [:]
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
        let task = FakeTask(
            tag: tag,
            request: request,
            session: self,
            identifier: transport?.makeTaskIdentifier() ?? 0,
            taskDescription: tag.taskDescription
        )
        guard add(task) else {
            transport?.recordMadeOnInvalidSession()
            throw LiveSession.closing
        }
        transport?.recordMade(task)
        if let transport, let gate = transport.madeGate, transport.holdsMade(tag) {
            transport.recordWaitingMade(1)
            await gate.wait()
            transport.recordWaitingMade(-1)
        }
        return task
    }

    /// Its tasks that haven't finished, by tag, once the list gate opens; a background session lists suspended ones too.
    func allTasks() async -> [SessionTask] {
        transport?.recordListing(waiting: 1)
        await transport?.listGate?.wait()
        transport?.recordListing(waiting: -1)
        return unfinishedTasks()
            .sorted { ($0.tag.transfer.stringValue, $0.tag.part, $0.tag.attempt, $0.identifier) < ($1.tag.transfer.stringValue, $1.tag.part, $1.tag.attempt, $1.identifier) }
            .map { SessionTask(taskDescription: $0.taskDescription, task: $0) }
    }

    var keepsEarlierLaunchesTasks: Bool {
        transport?.keepsEarlierLaunchesTasks ?? false
    }

    private func unfinishedTasks() -> [FakeTask] {
        lock.lock()
        defer { lock.unlock() }
        return tasks.values.filter { !$0.isFinished }
    }

    /// Keeps `earlier`, an earlier launch's tasks.
    fileprivate func adopt(_ earlier: [FakeTask]) {
        lock.lock()
        for task in earlier {
            tasks[task.identifier] = task
        }
        lock.unlock()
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

    /// Reports `event`, as the session's delegate would, with the `taskIdentifier` of the newest task of its tag if it
    /// names none. A completion finishes its task, so cancelling it later reports nothing. `.invalidated` ends the
    /// session: it stops being live and makes no more tasks.
    func emit(_ event: SessionEvent) {
        lock.lock()
        let isOver = hasReportedInvalidation
        var event = event
        if event.taskIdentifier == nil, let tag = event.tag, let newest = newestTask(tagged: tag) {
            event = event.from(newest.identifier)
        }
        switch event {
        case .completed(_, _, let identifier):
            identifier.flatMap { tasks[$0] }?.markFinished()
        case .invalidated:
            hasReportedInvalidation = true
        case .progress, .finishedBackgroundEvents:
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
        newestTask(tagged: tag)?.markFinished()
        lock.unlock()
    }

    /// The task of `tag` made last. Call it holding `lock`.
    private func newestTask(tagged tag: TaskTag) -> FakeTask? {
        tasks.values.filter { $0.tag == tag }.max { $0.identifier < $1.identifier }
    }

    /// Keeps `task`, unless the session is being invalidated or is invalid.
    private func add(_ task: FakeTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelling, !hasReportedInvalidation else {
            return false
        }
        tasks[task.identifier] = task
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

    fileprivate func bytesSent(for tag: TaskTag) -> Int64 {
        transport?.bytesSent(tag) ?? 0
    }

    /// Reports the scripted events of `task`, those of its tag with its `taskIdentifier`.
    fileprivate func resumed(_ task: FakeTask) {
        let scripted = transport?.recordResumed(task.tag) ?? []
        guard task.reportsEvents else {
            return
        }
        for event in scripted {
            emit(event.taskIdentifier == nil && event.tag == task.tag ? event.from(task.identifier) : event)
        }
    }

    fileprivate func cancelled(_ task: FakeTask) {
        transport?.recordCancelled(task.tag)
        if task.reportsEvents {
            emit(.completed(task.tag, .failure(URLError(.cancelled)), task: task.identifier))
        }
    }
}

/// A fake task: resuming it reports the transport's scripted events, and cancelling an unfinished one reports its
/// completion with `NSURLErrorCancelled`; an unfinished download cancelled for its resume data gives the transport's.
///
/// - Note: `@unchecked Sendable`: `finished` and `cancels` are only touched while holding `lock`.
final class FakeTask: TransferTask, @unchecked Sendable {
    let tag: TaskTag
    let request: TransportRequest
    /// Its `taskIdentifier`, unique among the transport's tasks.
    let identifier: Int
    /// The one it was made with: its `tag`'s, or for an earlier launch's task, whatever that launch gave, `nil`
    /// included.
    let taskDescription: String?
    /// Whether its events reach the session's delegate: not for one with no tag of the format, which it ignores.
    let reportsEvents: Bool
    private weak var session: FakeSession?
    private let lock = NSLock()
    private var finished = false
    private var cancels = 0

    init(
        tag: TaskTag,
        request: TransportRequest,
        session: FakeSession,
        identifier: Int,
        taskDescription: String?,
        reportsEvents: Bool = true
    ) {
        self.tag = tag
        self.request = request
        self.session = session
        self.identifier = identifier
        self.taskDescription = taskDescription
        self.reportsEvents = reportsEvents
    }

    /// Whether it has finished: its completion came, or it was cancelled.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Whether `cancel()` or `cancelProducingResumeData()` was called, finished or not.
    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancels > 0
    }

    func resume() {
        session?.resumed(self)
    }

    func cancel() {
        countCancel()
        if markFinished() {
            session?.cancelled(self)
        }
    }

    func cancelProducingResumeData() async -> Data? {
        await session?.waitForPauseGate()
        countCancel()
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

    var taskIdentifier: Int? {
        identifier
    }

    var bytesSent: Int64 {
        session?.bytesSent(for: tag) ?? 0
    }

    private func countCancel() {
        lock.lock()
        cancels += 1
        lock.unlock()
    }

    /// Marks the task finished; `false` if it already was.
    @discardableResult
    fileprivate func markFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasFinished = finished
        finished = true
        return !wasFinished
    }
}

extension SessionEvent {
    /// The event, as of the task with `identifier`.
    func from(_ identifier: Int) -> SessionEvent {
        switch self {
        case .progress(let tag, let bytes, let total, _):
            .progress(tag, bytes: bytes, total: total, task: identifier)
        case .completed(let tag, let result, _):
            .completed(tag, result, task: identifier)
        case .invalidated:
            .invalidated
        case .finishedBackgroundEvents:
            .finishedBackgroundEvents
        }
    }
}
