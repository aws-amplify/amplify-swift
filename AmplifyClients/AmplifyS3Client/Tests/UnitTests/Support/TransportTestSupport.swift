//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

extension BundleFacts {
    /// An app's bundle.
    static let app = BundleFacts(bundleURL: URL(fileURLWithPath: "/Applications/Photos.app", isDirectory: true))
    /// A share extension's bundle, inside its app's.
    static let shareExtension = BundleFacts(
        bundleURL: URL(fileURLWithPath: "/Applications/Photos.app/Contents/PlugIns/Share.appex", isDirectory: true),
        extensionPoint: "com.apple.share-services"
    )
    /// The WatchKit extension of a watch app built with one, inside the watch app's bundle.
    static let watchKitExtension = BundleFacts(
        bundleURL: URL(
            fileURLWithPath: "/private/var/containers/Bundle/Application/6F9619FF/Photos WatchKit App.app/PlugIns/"
                + "Photos WatchKit Extension.appex",
            isDirectory: true
        ),
        extensionPoint: "com.apple.watchkit"
    )
}

/// A `URLProtocol` that answers a session's requests from the replies a test registered for their URLs, with no
/// network, and records every request with the bytes of its body. Background sessions refuse custom protocols, so the
/// tests' sessions are ephemeral, with the transfer sessions' settings (`configuration(for:)`).
///
/// - Note: `@unchecked Sendable`: URLSession makes and calls it on its own threads, and it keeps no state of its own;
///   its replies and records are in `StubTable`.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    /// How the stub answers one request.
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        /// The body, in the pieces it is loaded in.
        var chunks: [Data] = []
        /// After the response and the chunks, never finishes, as a slow transfer wouldn't, until the task is cancelled
        /// or `failHeldRequest(to:with:)` fails it.
        var holds = false
        /// Fails the request with this instead of answering.
        var failure: URLError?
    }

    /// A request the stub got.
    struct Received: Sendable {
        let request: URLRequest
        /// The bytes of its body stream, which an upload task sends its file through.
        let bodyBytes: Int
    }

    /// An ephemeral configuration whose requests the stub answers, with every transfer session's settings.
    static func configuration(for scope: TransferScope) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        TransferSessionConfiguration.applySettings(to: configuration)
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    /// `https://<UUID>.stub.test/<name>`, which no other test uses.
    static func uniqueURL(_ name: String = "object") -> URL {
        URL(string: "https://\(UUID().uuidString.lowercased()).stub.test/\(name)")!
    }

    /// Answers the next requests to `url` with `replies` in order; the last one answers every request after them. It
    /// forgets the requests `url` got before, so a test that reuses a URL sees only its own. A request to a URL with no
    /// reply, on a host with none, fails with `URLError(.unsupportedURL)`.
    static func reply(to url: URL, with replies: Reply...) {
        StubTable.shared.setReplies(replies, for: url)
    }

    /// The requests made to `url`, oldest first.
    static func received(at url: URL) -> [Received] {
        StubTable.shared.received(at: url)
    }

    /// Fails the request to `url` that a reply holds with `error`, as a connection lost after the answer would. Through
    /// a protocol, URLSession drops an answer it hasn't given the task yet when the request fails, and gives none of a
    /// body under about a kilobyte until the request ends, so a test waits for the answer before it calls this.
    static func failHeldRequest(to url: URL, with error: URLError) {
        guard let held = StubTable.shared.takeHeld(for: url) else {
            return
        }
        held.client?.urlProtocol(held, didFailWithError: error)
    }

    /// Answers every request to `host` that has no reply for its URL with `reply`, whatever its path and query: a
    /// presigned URL, which a test can't know in advance. It forgets the requests `host` got before.
    static func reply(toHost host: String, with reply: Reply) {
        StubTable.shared.setReply(reply, forHost: host)
    }

    /// The requests made to `host`, oldest first.
    static func received(atHost host: String) -> [Received] {
        StubTable.shared.received(atHost: host)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let request = request
        let received = Received(request: request, bodyBytes: Self.bodyBytes(of: request))
        guard let url = request.url, let reply = StubTable.shared.nextReply(recording: received, for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        client?.urlProtocol(self, didReceive: response ?? URLResponse(), cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        if reply.holds {
            StubTable.shared.hold(self, for: url)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        if let url = request.url {
            StubTable.shared.release(self, for: url)
        }
    }

    private static func bodyBytes(of request: URLRequest) -> Int {
        guard let stream = request.httpBodyStream else {
            return request.httpBody?.count ?? 0
        }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var total = 0
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else {
                return total
            }
            total += count
        }
    }
}

/// The stub's replies and the requests it got, by URL and by host, and the requests its replies hold, by URL.
///
/// - Note: `@unchecked Sendable`: `replies`, `requests`, `held`, `hostReplies` and `hostRequests` are only touched
///   while holding `lock`.
private final class StubTable: @unchecked Sendable {
    static let shared = StubTable()
    private let lock = NSLock()
    private var replies: [String: [StubURLProtocol.Reply]] = [:]
    private var requests: [String: [StubURLProtocol.Received]] = [:]
    private var hostReplies: [String: StubURLProtocol.Reply] = [:]
    private var hostRequests: [String: [StubURLProtocol.Received]] = [:]
    private var held: [String: StubURLProtocol] = [:]

    func hold(_ loading: StubURLProtocol, for url: URL) {
        lock.lock()
        held[url.absoluteString] = loading
        lock.unlock()
    }

    /// The loading held for `url`, which this forgets.
    func takeHeld(for url: URL) -> StubURLProtocol? {
        lock.lock()
        defer { lock.unlock() }
        return held.removeValue(forKey: url.absoluteString)
    }

    /// Forgets `loading` if it is the one held for `url`.
    func release(_ loading: StubURLProtocol, for url: URL) {
        lock.lock()
        if held[url.absoluteString] === loading {
            held[url.absoluteString] = nil
        }
        lock.unlock()
    }

    func setReplies(_ replies: [StubURLProtocol.Reply], for url: URL) {
        lock.lock()
        self.replies[url.absoluteString] = replies
        requests[url.absoluteString] = nil
        lock.unlock()
    }

    func setReply(_ reply: StubURLProtocol.Reply, forHost host: String) {
        lock.lock()
        hostReplies[host] = reply
        hostRequests[host] = nil
        lock.unlock()
    }

    func nextReply(recording received: StubURLProtocol.Received, for url: URL) -> StubURLProtocol.Reply? {
        lock.lock()
        defer { lock.unlock() }
        requests[url.absoluteString, default: []].append(received)
        if let host = url.host {
            hostRequests[host, default: []].append(received)
        }
        guard var queued = replies[url.absoluteString], let next = queued.first else {
            return url.host.flatMap { hostReplies[$0] }
        }
        if queued.count > 1 {
            queued.removeFirst()
            replies[url.absoluteString] = queued
        }
        return next
    }

    func received(at url: URL) -> [StubURLProtocol.Received] {
        lock.lock()
        defer { lock.unlock() }
        return requests[url.absoluteString] ?? []
    }

    func received(atHost host: String) -> [StubURLProtocol.Received] {
        lock.lock()
        defer { lock.unlock() }
        return hostRequests[host] ?? []
    }
}

/// Records a session's events, in the order the delegate reported them.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
final class SessionEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [SessionEvent] = []

    /// The `events` closure a session is opened with.
    var sink: @Sendable (SessionEvent) -> Void {
        { [self] event in
            lock.lock()
            recorded.append(event)
            lock.unlock()
        }
    }

    var events: [SessionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// The events, each as `describe(_:)` gives it.
    var descriptions: [String] {
        events.map(describe)
    }

    /// Waits, for at most 10 seconds, until an event reads as `description`, as `describe(_:)` gives it.
    @discardableResult
    func wait(for description: String) async -> Bool {
        await waitUntil { self.descriptions.contains(description) }
    }

    /// The response of the completion of `tag`, the first if there are several.
    func response(of tag: TaskTag) -> TaskResponse? {
        for case .completed(tag, .success(let response), _) in events {
            return response
        }
        return nil
    }

    /// The error of the completion of `tag`, the first if there are several.
    func error(of tag: TaskTag) -> Error? {
        for case .completed(tag, .failure(let error), _) in events {
            return error
        }
        return nil
    }
}

/// "progress <part>.<attempt> <bytes>/<total, or ?>", "completed <part>.<attempt> <status>", "completed
/// <part>.<attempt> <S3Error case>", "completed <part>.<attempt> error <domain> <code>", the same followed by
/// "resumable" for a `ResumableDownloadFailure`, "invalidated" or "finished background events".
func describe(_ event: SessionEvent) -> String {
    switch event {
    case .progress(let tag, let bytes, let total, _):
        "progress \(tag.part).\(tag.attempt) \(bytes)/\(total.map(String.init) ?? "?")"
    case .completed(let tag, .success(let response), _):
        "completed \(tag.part).\(tag.attempt) \(response.statusCode)"
    case .completed(let tag, .failure(let failure as ResumableDownloadFailure), _):
        "completed \(tag.part).\(tag.attempt) error \((failure.error as NSError).domain) \((failure.error as NSError).code) resumable"
    case .completed(let tag, .failure(let error as S3Error), _):
        "completed \(tag.part).\(tag.attempt) \(error.caseName)"
    case .completed(let tag, .failure(let error), _):
        "completed \(tag.part).\(tag.attempt) error \((error as NSError).domain) \((error as NSError).code)"
    case .invalidated:
        "invalidated"
    case .finishedBackgroundEvents:
        "finished background events"
    }
}

/// Skips a test that needs the stub to answer: URLSession on watchOS doesn't load requests through custom
/// `URLProtocol` classes, so a stub can't answer there.
func skipIfURLProtocolStubsCantAnswer() throws {
    #if os(watchOS)
    throw XCTSkip("URLSession on watchOS doesn't load requests through custom URLProtocol classes.")
    #endif
}

/// A live session on the stub, for `scope`, whose events `recorder` records; it is invalidated when the test ends.
///
/// - Parameters:
///   - answers: Whether the test needs the stub to answer a request; such a test is skipped on watchOS.
///   - makeConfiguration: The session's configuration; one the stub answers.
func openStubSession(
    for test: XCTestCase,
    scope: TransferScope = .photos,
    staging: StagingDirectory,
    recorder: SessionEventRecorder,
    answers: Bool = true,
    makeConfiguration: @escaping @Sendable (TransferScope) -> URLSessionConfiguration = StubURLProtocol.configuration(for:)
) async throws -> LiveSession {
    if answers {
        try skipIfURLProtocolStubsCantAnswer()
    }
    let transport = LiveTransport(makeConfiguration: makeConfiguration)
    let opened = try await transport.openSession(for: scope, staging: staging, events: recorder.sink)
    let session = try XCTUnwrap(opened as? LiveSession)
    test.addTeardownBlock { session.invalidateAndCancel() }
    return session
}

extension TransferTask {
    /// The URLSession task a live session made.
    var urlSessionTask: URLSessionTask? {
        (self as? LiveTask)?.task
    }
}
