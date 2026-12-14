//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// The delegate of a scope's URLSession, which calls it on the session's serial queue. It holds only what it was made
/// with, so the compiler checks that it is `Sendable`. Each callback reports what happened at once, as one
/// `SessionEvent`, and never starts a `Task`, which could reorder the events (V2 starts one per progress update).
/// Tasks without a transfer's tag are ignored.
///
/// - A download's file is moved into the staging directory before `didFinishDownloadingTo` returns, since URLSession
///   deletes it then, and the task's completion carries the staged file. A move that fails is reported at once, as
///   the task's completion.
/// - An upload's response body, which S3 sends only with an error, is collected in the staging directory, since the
///   delegate keeps nothing in memory, and goes with the upload's completion.
/// - A task's error goes on without the request it holds, the presigned URL: see `withoutRequest(_:)`.
/// - Invalidation is reported as `.invalidated`. The delegate never makes a session, as V2's does in that callback.
/// - The end of the events the system delivers a background session is reported as `.finishedBackgroundEvents`, after
///   them, for `AmplifyS3Client.handleBackgroundEvents(identifier:)`.
final class SessionDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, Sendable {
    let staging: StagingDirectory
    let events: @Sendable (SessionEvent) -> Void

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
        events(.progress(tag, bytes: totalBytesSent, total: Self.total(totalBytesExpectedToSend)))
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
        events(.progress(tag, bytes: totalBytesWritten, total: Self.total(totalBytesExpectedToWrite)))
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
        events(.progress(tag, bytes: fileOffset, total: Self.total(expectedTotalBytes)))
    }

    // MARK: - Bodies

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let tag = TaskTag(taskDescription: dataTask.taskDescription) else {
            return
        }
        do {
            try staging.appendResponseBody(data, for: tag)
        } catch {
            // The completion then has less of the body, or none, and its status still counts.
            log("could not keep an upload's response body", error)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = TaskTag(taskDescription: downloadTask.taskDescription) else {
            return
        }
        do {
            _ = try staging.stageDownload(from: location, for: tag)
        } catch {
            log("could not stage a downloaded file", error)
            events(.completed(tag, .failure(StagingDirectory.stagingFailure(error))))
        }
    }

    // MARK: - Completion

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let tag = TaskTag(taskDescription: task.taskDescription) else {
            return
        }
        events(.completed(tag, completion(of: task, tag: tag, error: error)))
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
        let body = isDownload ? nil : staging.takeResponseBody(for: tag)
        if let error {
            return .failure(Self.withoutRequest(error))
        }
        guard let response = task.response as? HTTPURLResponse else {
            return .failure(URLError(.badServerResponse))
        }
        let headers = Self.headers(of: response)
        guard isDownload else {
            return .success(TaskResponse(statusCode: response.statusCode, headers: headers, body: body))
        }
        let file = staging.downloadFile(for: tag)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return .failure(StagingDirectory.missingDownload)
        }
        // An error status's body is S3's error, which the machine reads.
        let errorBody = Self.isObject(response) ? nil : StagingDirectory.start(of: file)
        return .success(TaskResponse(statusCode: response.statusCode, headers: headers, body: errorBody, file: file))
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
