//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The transport that runs each scope's transfers on a URLSession of its own: a background one on iOS, tvOS and
/// watchOS, and a default one on macOS and visionOS (`TransferSessionConfiguration`). The session's `SessionDelegate`
/// reports to the coordinator from a serial queue of the session's own.
struct LiveTransport: TransferTransport {
    /// A scope's session configuration. Tests give an ephemeral one with a stub `URLProtocol`, which a background
    /// session would refuse.
    let makeConfiguration: @Sendable (TransferScope) -> URLSessionConfiguration

    init(
        makeConfiguration: @escaping @Sendable (TransferScope) -> URLSessionConfiguration = {
            TransferSessionConfiguration.make(for: $0)
        }
    ) {
        self.makeConfiguration = makeConfiguration
    }

    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        let validity = SessionValidity()
        let delegate = SessionDelegate(staging: staging) { event in
            if case .invalidated = event {
                validity.invalidate()
            }
            events(event)
        }
        // Serial, so the callbacks, and so the events, come in the order URLSession made them.
        let queue = OperationQueue()
        queue.name = scope.sessionIdentifier
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: makeConfiguration(scope), delegate: delegate, delegateQueue: queue)
        return LiveSession(session: session, validity: validity)
    }
}

/// A scope's open URLSession. Its tasks start suspended, carry their tag as their `taskDescription`, and send the
/// transfer user agent. It refuses a task where URLSession would raise: see `refusal(of:)` and `SessionValidity`.
struct LiveSession: TransferSession {
    let session: URLSession
    let validity: SessionValidity

    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask {
        if let refusal = Self.refusal(of: request) {
            throw refusal
        }
        return try validity.whileValid {
            let task: URLSessionTask = switch request {
            case .upload(let request, let file):
                session.uploadTask(with: Self.prepared(request, for: tag), fromFile: file)
            case .download(let request):
                session.downloadTask(with: Self.prepared(request, for: tag))
            case .resumeDownload(let data):
                // Its request is the one the resume data holds, with the user agent it was first sent with.
                session.downloadTask(withResumeData: data)
            }
            task.taskDescription = tag.taskDescription
            return LiveTask(task: task)
        }
    }

    /// URLSession's `getAllTasks`, each task with its `taskDescription`. A background session lists its suspended tasks
    /// too; a default one lists only those resumed.
    func allTasks() async -> [SessionTask] {
        await session.allTasks.map { SessionTask(taskDescription: $0.taskDescription, task: LiveTask(task: $0)) }
    }

    func invalidateAndCancel() {
        validity.invalidate()
        session.invalidateAndCancel()
    }

    /// `request` with the transfer user agent in place of any it has, so each token appears once.
    static func prepared(_ request: URLRequest, for tag: TaskTag) -> URLRequest {
        var request = request
        request.setValue(TransferUserAgent.value(for: tag), forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Why `request` is refused before URLSession sees it; `nil` if it isn't. `FakeTransport` refuses the same.
    static func refusal(of request: TransportRequest) -> S3Error? {
        switch request {
        case .upload(_, let file):
            // A background session raises for a missing file, and a local one sends no body.
            FileManager.default.fileExists(atPath: file.path) ? nil : missingUploadFile
        case .download:
            nil
        case .resumeDownload(let data):
            isReadable(resumeData: data) ? nil : unreadableResumeData
        }
    }

    /// Whether `resumeData` is a property-list dictionary: URLSession raises for a property list that isn't one, such
    /// as a string or an array. Data that is no property list is refused too, though URLSession would fail its task.
    /// The check is partial: a dictionary whose entries have the wrong types can still make a local session raise.
    static func isReadable(resumeData: Data) -> Bool {
        (try? PropertyListSerialization.propertyList(from: resumeData, format: nil)) is [String: Any]
    }

    static let closing = S3Error.unknown(
        "The transfer could not start because this bucket's transfer session was closing.",
        "Start the transfer again."
    )

    static let unreadableResumeData = S3Error.transfer(
        "The paused download's resume data could not be read.",
        "Start the download again."
    )

    static let missingUploadFile = S3Error.localFile(
        "The file to upload is missing.",
        "Check that the file exists, then start the upload again."
    )
}

/// A task a `LiveSession` made.
struct LiveTask: TransferTask {
    let task: URLSessionTask

    func resume() {
        task.resume()
    }

    func cancel() {
        task.cancel()
    }

    func cancelProducingResumeData() async -> Data? {
        guard let download = task as? URLSessionDownloadTask else {
            task.cancel()
            return nil
        }
        return await download.cancelByProducingResumeData()
    }

    // URLSessionTask's `response` is an atomic property, so any thread may read it.
    var responseETag: String? {
        (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
    }
}

/// Whether a session may still make tasks. While a session invalidates, URLSession raises for a new task on a local
/// session, and gives a background one a task that never ends; once it is invalid, it raises on both.
/// `invalidateAndCancel()` ends validity, and so does `.invalidated`, which the system can also send.
///
/// - Note: `@unchecked Sendable`: `isValid` is only touched while holding `lock`.
final class SessionValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var isValid = true

    /// Runs `body` while holding the lock, so the session can't start invalidating meanwhile, unless it already has.
    ///
    /// - Throws: `LiveSession.closing` if it has.
    func whileValid<Value>(_ body: () throws -> Value) throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        guard isValid else {
            throw LiveSession.closing
        }
        return try body()
    }

    func invalidate() {
        lock.lock()
        isValid = false
        lock.unlock()
    }
}
