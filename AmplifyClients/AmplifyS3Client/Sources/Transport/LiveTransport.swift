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
        return LiveSession(session: session, validity: validity, staging: staging)
    }
}

/// A scope's open URLSession. Its tasks start suspended, carry their tag as their `taskDescription`, and send the
/// transfer user agent; an upload's sends its file from a link in the staging directory (`linked(_:for:in:)`). It
/// refuses a task where URLSession would raise: see `refusal(of:)` and `SessionValidity`.
struct LiveSession: TransferSession {
    let session: URLSession
    let validity: SessionValidity
    let staging: StagingDirectory

    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask {
        if let refusal = Self.refusal(of: request) {
            throw refusal
        }
        // A locked read, released before URLSession is called; see TransferSession.invalidateAndCancel().
        guard validity.isValid else {
            throw Self.closing
        }
        // A link only the client deletes: a background session raises for a file missing at this call.
        let sent = try Self.linked(request, for: tag, in: staging)
        let task: URLSessionTask = switch sent {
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

    /// URLSession's `getAllTasks`, each task with its `taskDescription`. A background session lists its suspended tasks
    /// too; a default one lists only those resumed.
    func allTasks() async -> [SessionTask] {
        await session.allTasks.map { SessionTask(taskDescription: $0.taskDescription, task: LiveTask(task: $0)) }
    }

    var keepsEarlierLaunchesTasks: Bool {
        Self.keepsEarlierLaunchesTasks(session.configuration)
    }

    /// Whether a session of `configuration` keeps an earlier launch's tasks: a background one, which has an identifier.
    static func keepsEarlierLaunchesTasks(_ configuration: URLSessionConfiguration) -> Bool {
        configuration.identifier != nil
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
            uploadRefusal(of: file)
        case .download:
            nil
        case .resumeDownload(let data):
            isReadable(resumeData: data) ? nil : unreadableResumeData
        }
    }

    /// Why an upload of `file` is refused: a background session raises for a missing file, and a local one sends no
    /// body; URLSession can't send a directory. A file the app can't reach is refused as unreadable, with the reason
    /// underneath, since it is there.
    static func uploadRefusal(of file: URL) -> S3Error? {
        var info = stat()
        let code = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                return ENOENT
            }
            return stat(path, &info) == 0 ? 0 : errno
        }
        switch code {
        case 0:
            return info.st_mode & S_IFMT == S_IFDIR ? directoryUploadFile : nil
        case ENOENT, ENOTDIR:
            return missingUploadFile
        default:
            return unreadableUploadFile(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        }
    }

    /// `request` with an upload's file replaced by a hard link to it in `staging`, which only the client deletes, at
    /// the task's completion. A file already in `staging`, such as a part's copy, is sent as it is, and so is one that
    /// can't be linked, as on another volume, once `uploadRefusal(of:)` passes it again.
    static func linked(_ request: TransportRequest, for tag: TaskTag, in staging: StagingDirectory) throws -> TransportRequest {
        guard case .upload(let urlRequest, let file) = request, !staging.contains(file) else {
            return request
        }
        if let link = staging.makeUploadLink(to: file, for: tag) {
            return .upload(urlRequest, file: link)
        }
        if let refusal = uploadRefusal(of: file) {
            throw refusal
        }
        return request
    }

    /// Whether `resumeData` is a property-list dictionary: URLSession raises for a property list that isn't one, such
    /// as a string or an array. Data that is no property list is refused too, though URLSession would fail its task.
    /// The check is partial: a dictionary whose entries have the wrong types can still make a local session raise.
    static func isReadable(resumeData: Data) -> Bool {
        (try? PropertyListSerialization.propertyList(from: resumeData, format: nil)) is [String: Any]
    }

    static let closing = S3Error.unknown(
        "The transfer stopped because this bucket's transfer session closed.",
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

    static let directoryUploadFile = S3Error.localFile(
        "The local URL is a directory, which can't be uploaded.",
        "Pass the URL of a file, then start the upload again."
    )

    /// The file to upload is there, but the app can't reach it, as `underlying` says.
    static func unreadableUploadFile(_ underlying: Error) -> S3Error {
        .localFile(
            "The file to upload could not be read.",
            "Check that the app can read the file, and that its protection lets it be read when the upload runs, "
                + "then start the upload again.",
            underlying
        )
    }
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

    var taskIdentifier: Int? {
        task.taskIdentifier
    }

    // Atomic, as `response` is.
    var bytesSent: Int64 {
        task.countOfBytesSent
    }
}

/// Whether a session may still make tasks. While a session invalidates, URLSession raises for a new task on a local
/// session, and gives a background one a task that never ends; once it is invalid, it raises on both.
/// `invalidateAndCancel()` ends validity, and so does `.invalidated`, which the system can also send.
///
/// The lock only orders reads of the flag against `invalidate()`; nothing holds it while URLSession makes a task.
///
/// - Note: `@unchecked Sendable`: `valid` is only touched while holding `lock`.
final class SessionValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return valid
    }

    func invalidate() {
        lock.lock()
        valid = false
        lock.unlock()
    }
}
