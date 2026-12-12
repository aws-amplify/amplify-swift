//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Runs a scope's transfer tasks. The URLSession transport runs them on the scope's background `URLSession`; tests use
/// a fake that the test drives.
protocol TransferTransport: Sendable {
    /// Opens `scope`'s session. It calls `events` with each of the session's events, one at a time and in order, and
    /// never after `.invalidated`. The coordinator opens one session at a time, after its predecessor's is invalid.
    func openSession(
        for scope: TransferScope,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession
}

/// An open session.
protocol TransferSession: Sendable {
    /// A new task for `request`, tagged `tag`. It starts suspended; only the coordinator resumes it. URLSession makes
    /// one at once; a transport may suspend first, and the coordinator keeps the effect in flight meanwhile.
    func makeTask(for request: TransportRequest, tag: TaskTag) async throws -> any TransferTask

    /// Cancels every task and invalidates the session; `.invalidated` follows once it is invalid.
    func invalidateAndCancel()
}

/// A task a session made.
protocol TransferTask: Sendable {
    func resume()

    /// Cancels the task; it then reports its completion, which the coordinator drops.
    func cancel()
}

/// Which attempt of which transfer a task runs, so that the coordinator drops the events of any other attempt (T5).
struct TaskTag: Hashable, Sendable {
    let transfer: TransferID
    /// The part of a multipart upload, from 1; 0 for a transfer with one request.
    let part: Int
    /// From 1.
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

    /// - Parameter headers: The response's headers. Of names that differ only in case, which URLSession never reports,
    ///   the first in sorted order keeps its value.
    init(statusCode: Int, headers: [String: String] = [:], body: Data? = nil, file: URL? = nil) {
        self.statusCode = statusCode
        self.headers = Dictionary(
            headers.sorted { $0.key < $1.key }.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        self.body = body
        self.file = file
    }

    /// The value of header `name`, matched ignoring case, as HTTP matches names.
    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// What a session reports, in the order it happened.
enum SessionEvent: Sendable {
    /// A task has sent or received `bytes` so far, of `total` when known.
    case progress(TaskTag, bytes: Int64, total: Int64?)
    /// A task ended with a response, whatever its status, or failed without one.
    case completed(TaskTag, Result<TaskResponse, any Error>)
    /// The session is invalid; it reports nothing more.
    case invalidated
}

/// The live dependencies' transport while there is no URLSession one: it opens no session, so a transfer fails to
/// start. No transfer API reaches it.
struct UnavailableTransport: TransferTransport {
    func openSession(
        for scope: TransferScope,
        events: @escaping @Sendable (SessionEvent) -> Void
    ) async throws -> any TransferSession {
        throw S3Error.notYetImplemented("The transfer transport")
    }
}
