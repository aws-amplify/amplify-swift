//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// The delegate of a scope's URLSession, which calls it on the session's serial queue. It holds only `let`s of
/// `Sendable` types, so the compiler checks that it is `Sendable`. Each callback reports what happened at once, as one
/// `SessionEvent`, with the task's `taskIdentifier`, and never starts a `Task`, which could reorder the events (V2
/// starts one per progress update). Tasks without a transfer's tag are ignored.
///
/// - A download's file is moved into the staging directory before `didFinishDownloadingTo` returns, since URLSession
///   deletes it then, and the task's completion carries the staged file. A move that fails is reported at once, as
///   the task's completion. A download that fails after its file was staged has the file deleted, since no transfer
///   takes it.
/// - An upload that URLSession ends with an error after S3's whole error response, as when S3 refuses it mid-body and
///   closes the connection, completes with that response, which V2 also reads first. Any other task that fails
///   reports its error, a download's even after a response, since its body may be cut short.
/// - A download that fails with no response, or with the object's, after which URLSession kept its bytes as resume
///   data in its error, reports a `ResumableDownloadFailure` with that data and its response's `ETag`.
/// - An upload task's link to its file in the staging directory, which it sends, is deleted at its completion,
///   whatever the task ends with.
/// - An upload's response body, which S3 sends only with an error, is collected in the staging directory, or in memory
///   once a write there fails, up to an error body's size, and goes with the upload's completion.
/// - A task's error goes on without the request it holds, the presigned URL: see `withoutRequest(_:)`. A download's
///   resume data, which holds the URL too, is read from the error first and goes beside the redacted error.
/// - Invalidation is reported as `.invalidated`. The delegate never makes a session, as V2's does in that callback.
/// - The end of the events the system delivers a background session is reported as `.finishedBackgroundEvents`, after
///   them, for `AmplifyS3Client.handleBackgroundEvents(identifier:)`.
final class SessionDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, Sendable {
    let staging: StagingDirectory
    let events: @Sendable (SessionEvent) -> Void
    /// The upload response bodies the staging directory couldn't keep.
    private let unstagedBodies = ResponseBodyBuffer()

    init(staging: StagingDirectory, events: @escaping @Sendable (SessionEvent) -> Void) {
        self.staging = staging
        self.events = events
    }

    // MARK: - Progress

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let tag = TaskTag(taskDescription: task.taskDescription) else {
            return
        }
        events(.progress(tag, bytes: totalBytesSent, total: Self.total(totalBytesExpectedToSend), task: task.taskIdentifier))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let tag = TaskTag(taskDescription: downloadTask.taskDescription), Self.isObject(downloadTask.response) else {
            return
        }
        events(.progress(
            tag,
            bytes: totalBytesWritten,
            total: Self.total(totalBytesExpectedToWrite),
            task: downloadTask.taskIdentifier
        ))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didResumeAtOffset fileOffset: Int64,
        expectedTotalBytes: Int64
    ) {
        guard let tag = TaskTag(taskDescription: downloadTask.taskDescription), Self.isObject(downloadTask.response) else {
            return
        }
        events(.progress(tag, bytes: fileOffset, total: Self.total(expectedTotalBytes), task: downloadTask.taskIdentifier))
    }

    // MARK: - Bodies

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let tag = TaskTag(taskDescription: dataTask.taskDescription) else {
            return
        }
        guard !unstagedBodies.holdsBody(of: tag) else {
            return unstagedBodies.append(data, to: tag)
        }
        do {
            try staging.appendResponseBody(data, for: tag)
        } catch {
            // Kept in memory from here on, after what was written, so that an expired URL's 403 can still be read.
            log("could not keep an upload's response body", error)
            unstagedBodies.append((staging.takeResponseBody(for: tag) ?? Data()) + data, to: tag)
        }
    }

    /// The response body collected for `tag`'s upload, which this forgets: from the staging directory, or from memory
    /// once a write there failed.
    func takeResponseBody(for tag: TaskTag) -> Data? {
        let staged = staging.takeResponseBody(for: tag)
        return unstagedBodies.take(for: tag) ?? staged
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = TaskTag(taskDescription: downloadTask.taskDescription) else {
            return
        }
        do {
            _ = try staging.stageDownload(from: location, for: tag)
        } catch {
            log("could not stage a downloaded file", error)
            events(.completed(tag, .failure(StagingDirectory.stagingFailure(error)), task: downloadTask.taskIdentifier))
        }
    }

    // MARK: - Completion

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let tag = TaskTag(taskDescription: task.taskDescription) else {
            return
        }
        events(.completed(tag, completion(of: task, tag: tag, error: error), task: task.taskIdentifier))
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        if let error {
            log("became invalid", error)
        }
        events(.invalidated)
    }

    // MARK: - Background events

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        events(.finishedBackgroundEvents)
    }

    /// What `task` ended with. A download whose file isn't staged fails, so that its transfer never waits for it.
    private func completion(of task: URLSessionTask, tag: TaskTag, error: Error?) -> Result<TaskResponse, any Error> {
        let isDownload = task is URLSessionDownloadTask
        let body = isDownload ? nil : takeResponseBody(for: tag)
        if !isDownload {
            staging.removeUploadLink(for: tag)
        }
        let response = task.response as? HTTPURLResponse
        if isDownload, error != nil || response == nil {
            // A failed download's file, if it was staged, would be left until the next launch's sweep.
            try? FileManager.default.removeItem(at: staging.downloadFile(for: tag))
        }
        if let error {
            // S3 answered before the connection failed, so its error is the upload's; a cut-short body keeps the error.
            if !isDownload, let response, !Self.isObject(response), body.flatMap(S3ErrorBody.init(xml:)) != nil {
                return .success(TaskResponse(statusCode: response.statusCode, headers: Self.headers(of: response), body: body))
            }
            return .failure(Self.failure(error, of: task))
        }
        guard let response else {
            return .failure(URLError(.badServerResponse))
        }
        let headers = Self.headers(of: response)
        guard isDownload else {
            return .success(TaskResponse(statusCode: response.statusCode, headers: headers, body: body))
        }
        let file = staging.downloadFile(for: tag)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else {
            return .failure(StagingDirectory.missingDownload)
        }
        // An error status's body is S3's error, which the machine reads.
        let errorBody = Self.isObject(response) ? nil : StagingDirectory.start(of: file)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value
        return .success(TaskResponse(statusCode: response.statusCode, headers: headers, body: errorBody, file: file, fileSize: fileSize))
    }

    /// `error` without its request (`withoutRequest(_:)`), wrapped as a `ResumableDownloadFailure` for a download of the
    /// object whose error holds resume data, which is read from `error` itself, since the redacted error keeps none.
    private static func failure(_ error: Error, of task: URLSessionTask) -> Error {
        let cleaned = withoutRequest(error)
        guard task is URLSessionDownloadTask, isObject(task.response),
              let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data else {
            return cleaned
        }
        let eTag = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        return ResumableDownloadFailure(error: cleaned, resumeData: data, eTag: eTag)
    }

    /// URLSession's `error` with its domain and code, but none of the request: its failing URL is the presigned one,
    /// with the key, the credential and the signature, which a printed `S3Error` would show. Only keys that can't hold
    /// it are kept, in its underlying error too; an error without others is passed on as it is.
    static func withoutRequest(_ error: Error) -> Error {
        redacted(error) ?? error
    }

    /// `error` without the keys it shouldn't keep, or `nil` if it has none.
    private static func redacted(_ error: Error) -> NSError? {
        let nsError = error as NSError
        var userInfo = nsError.userInfo.filter { keptErrorKeys.contains($0.key) }
        var isChanged = userInfo.count < nsError.userInfo.count
        if let underlying = userInfo[NSUnderlyingErrorKey] as? Error, let cleaned = redacted(underlying) {
            userInfo[NSUnderlyingErrorKey] = cleaned
            isChanged = true
        }
        return isChanged ? NSError(domain: nsError.domain, code: nsError.code, userInfo: userInfo) : nil
    }

    /// The keys of URLSession's errors that hold nothing of the request.
    private static let keptErrorKeys: Set<String> = [
        NSLocalizedDescriptionKey,
        NSUnderlyingErrorKey,
        NSURLErrorBackgroundTaskCancelledReasonKey,
        NSURLErrorNetworkUnavailableReasonKey,
        "_kCFStreamErrorCodeKey",
        "_kCFStreamErrorDomainKey"
    ]

    /// Whether `response`'s body is the object: a 2xx status, or no response yet.
    private static func isObject(_ response: URLResponse?) -> Bool {
        guard let response = response as? HTTPURLResponse else {
            return true
        }
        return (200 ..< 300).contains(response.statusCode)
    }

    /// `expected`, unless URLSession doesn't know it (`NSURLSessionTransferSizeUnknown`).
    private static func total(_ expected: Int64) -> Int64? {
        expected >= 0 ? expected : nil
    }

    private static func headers(of response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for case let (name as String, value as String) in response.allHeaderFields {
            headers[name] = value
        }
        return headers
    }

    /// Logs at debug, after "Transfer session <hash16>", with the error's domain and code only: its text can hold a
    /// path.
    private func log(_ message: String, _ error: Error) {
        let error = error as NSError
        AmplifyLogging.logger(for: "AmplifyS3Client")
            .debug("Transfer session \(staging.url.lastPathComponent) \(message): \(error.domain) \(error.code).")
    }
}

/// Upload response bodies kept in memory, at most `S3ErrorBody.maximumSize` bytes each, for the uploads whose bodies
/// the staging directory couldn't keep.
///
/// - Note: `@unchecked Sendable`: `bodies` is only touched while holding `lock`.
final class ResponseBodyBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [TaskTag: Data] = [:]

    /// Whether `tag`'s body is kept here.
    func holdsBody(of tag: TaskTag) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return bodies[tag] != nil
    }

    /// Appends `data` to `tag`'s body, keeping at most `S3ErrorBody.maximumSize` bytes, as the staging directory does.
    func append(_ data: Data, to tag: TaskTag) {
        lock.lock()
        defer { lock.unlock() }
        var body = bodies[tag] ?? Data()
        body.append(data.prefix(max(S3ErrorBody.maximumSize - body.count, 0)))
        bodies[tag] = body
    }

    /// `tag`'s body, which this forgets; `nil` if none is kept, or it is empty.
    func take(for tag: TaskTag) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return bodies.removeValue(forKey: tag).flatMap { $0.isEmpty ? nil : $0 }
    }
}
