//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Runs a scope's transfer tasks. `LiveTransport` runs them on the scope's `URLSession`; tests use a fake that the test
/// drives.
protocol TransferTransport: Sendable {
    /// Opens `scope`'s session. It calls `events` with each of the session's events, one at a time and in order, and
    /// never after `.invalidated`. The coordinator opens one session at a time, after its predecessor's is invalid.
    ///
    /// - Parameter staging: The scope's staging directory, which its coordinator owns: where the session keeps each
    ///   download's file until the transfer takes it.
    func openSession(
        for scope: TransferScope,
        staging: StagingDirectory,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession
}

/// An open session.
protocol TransferSession: Sendable {
    /// A new task for `request`, tagged `tag`. It starts suspended; only the coordinator resumes it. URLSession makes
    /// one at once; a transport may suspend first, and the coordinator keeps the effect in flight meanwhile.
    ///
    /// - Throws: where URLSession would raise or make a task that can't run: `LiveSession.closing` once
    ///   `invalidateAndCancel()` was called or `.invalidated` was reported; `LiveSession.unreadableResumeData` for
    ///   resume data that is no property-list dictionary; and `LiveSession.missingUploadFile` for an upload whose file
    ///   doesn't exist, `LiveSession.directoryUploadFile` for one that is a directory, and
    ///   `LiveSession.unreadableUploadFile(_:)` for one the app can't reach. `LiveSession` sends an upload from a hard
    ///   link to its file that it makes in the staging directory, or from the file itself where it can't.
    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask

    /// The session's tasks with the descriptions they were made with, as URLSession's `getAllTasks` lists them: after a
    /// relaunch, a background session's include those an earlier launch made, which may report their ends first.
    func allTasks() async -> [SessionTask]

    /// Whether it keeps an earlier launch's tasks, as a background session does: one of those may report its end only
    /// after `allTasks()` has stopped listing it, an order Apple doesn't document.
    var keepsEarlierLaunchesTasks: Bool { get }

    /// Cancels every task and invalidates the session; `.invalidated` follows once it is invalid.
    /// Not while a `makeTask` call on the session is in flight: one past its check would still reach URLSession.
    func invalidateAndCancel()
}

/// A task `TransferSession.allTasks()` lists. Its `taskDescription` names its tag if this client made it
/// (`TaskTag(taskDescription:)`); one it doesn't name isn't a transfer's.
struct SessionTask: Sendable {
    let taskDescription: String?
    let task: any TransferTask
}

/// A task a session made.
protocol TransferTask: Sendable {
    func resume()

    /// Cancels the task; it then reports its completion, which the coordinator drops.
    func cancel()

    /// Cancels the task as `cancel()` does, keeping what a download received: its resume data, or `nil` for an upload
    /// or a download that can't resume.
    func cancelProducingResumeData() async -> Data?

    /// The `ETag` of the response the task got, `nil` before one arrives. A task made from resume data has its own
    /// response, which names only the bytes it brought: URLSession doesn't check that they are of the kept ones' version.
    var responseETag: String? { get }

    /// URLSession's `taskIdentifier`, unique among its session's tasks, an earlier launch's included, so it tells apart
    /// two tasks with one tag; `nil` for a stand-in that doesn't know it.
    var taskIdentifier: Int? { get }

    /// URLSession's `countOfBytesSent`, the bytes of its request's body the task has sent, or
    /// `NSURLSessionTransferSizeUnknown` if it can't tell, which counts as none; 0 for a stand-in that doesn't know it.
    var bytesSent: Int64 { get }
}

/// Which attempt of which transfer a task runs, so that the coordinator drops the events of any other attempt (T5).
struct TaskTag: Hashable, Sendable {
    let transfer: TransferID
    /// The part of a multipart upload, from 1; 0 for a transfer with one request.
    let part: Int
    /// From 1; 0 only for a task made to discard resume data, which is never resumed.
    let attempt: Int
}

/// What a task sends or fetches.
enum TransportRequest: Sendable {
    /// Uploads `file` with `request`.
    case upload(URLRequest, file: URL)
    /// Downloads with `request`.
    case download(URLRequest)
    /// Resumes a paused download from URLSession's resume data.
    case resumeDownload(Data)
}

/// The HTTP response of a task that got one.
struct TaskResponse: Sendable, Equatable {
    let statusCode: Int
    /// An upload's response body. For a status outside 2xx, a download's too: the transport reads the start of its
    /// file, at most `S3ErrorBody.maximumSize` bytes, so that S3's error can be read.
    let body: Data?
    /// Where the transport staged a download's body, which URLSession writes to a file whatever the status; `nil` for
    /// an upload.
    let file: URL?
    /// The headers, by lowercased name, for a reader of them all, such as of the `x-amz-meta-` ones; `header(_:)` looks
    /// one up.
    let headers: [String: String]
    /// The staged file's size, as the transport found it when the task completed; `nil` for an upload, or when it
    /// couldn't tell.
    let fileSize: Int64?

    /// - Parameter headers: The response's headers. Of names that differ only in case, which URLSession never reports,
    ///   the first in sorted order keeps its value.
    init(statusCode: Int, headers: [String: String] = [:], body: Data? = nil, file: URL? = nil, fileSize: Int64? = nil) {
        self.statusCode = statusCode
        self.headers = Dictionary(
            headers.sorted { $0.key < $1.key }.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        self.body = body
        self.file = file
        self.fileSize = fileSize
    }

    /// The value of header `name`, matched ignoring case, as HTTP matches names.
    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// A download's failure after which URLSession kept the bytes it had received, as resume data in its error. Only
/// `DownloadMachine` reads it, and it passes `error` on, so `RetryPolicy` and `S3ErrorMapper` never see the wrapper.
struct ResumableDownloadFailure: Error {
    /// URLSession's error.
    let error: any Error
    let resumeData: Data
    /// The `ETag` of the response the task had got, `nil` if none came. A task made from resume data names only the
    /// bytes it brought.
    let eTag: String?
}

/// What a session reports, in the order it happened. A task's event carries the task's `taskIdentifier`, so the
/// coordinator applies it only to the task it keeps for the tag; `nil`, as a test may script, matches by tag alone.
enum SessionEvent: Sendable {
    /// A task has sent or received `bytes` so far, of `total` when known. A download reports none for a response
    /// outside 2xx, whose body is S3's error, not the object.
    case progress(TaskTag, bytes: Int64, total: Int64?, task: Int? = nil)
    /// A task ended with a response, whatever its status, or failed: with its error, but for an upload whose connection
    /// failed after S3's whole error response, which reports that response. A download's failure after which URLSession
    /// kept its bytes is a `ResumableDownloadFailure`. Only a task's first completion counts:
    /// `LiveTransport` reports a download whose file it could not stage at once, and URLSession's own completion of
    /// that task follows, which the coordinator drops (T5).
    case completed(TaskTag, Result<TaskResponse, any Error>, task: Int? = nil)
    /// The session is invalid; it reports nothing more.
    case invalidated
    /// The system has delivered every event it kept for the background session, as after relaunching the app for them:
    /// `urlSessionDidFinishEvents(forBackgroundURLSession:)`, reported after those events.
    case finishedBackgroundEvents

    /// The task the event is of; `nil` for `.invalidated` and `.finishedBackgroundEvents`.
    var tag: TaskTag? {
        switch self {
        case .progress(let tag, _, _, _), .completed(let tag, _, _):
            tag
        case .invalidated, .finishedBackgroundEvents:
            nil
        }
    }

    /// The `taskIdentifier` of the task the event is of; `nil` for `.invalidated` and `.finishedBackgroundEvents`, or
    /// if it isn't known.
    var taskIdentifier: Int? {
        switch self {
        case .progress(_, _, _, let task), .completed(_, _, let task):
            task
        case .invalidated, .finishedBackgroundEvents:
            nil
        }
    }
}
