//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// `LiveTransport` on ephemeral sessions whose requests a stub `URLProtocol` answers, so nothing reaches the network.
/// URLSession reports no upload progress through a stub protocol; `SessionDelegateTests` covers it.
final class LiveTransportTests: XCTestCase {

    private let transfer = TransferID.new()

    /// A session's delegate runs on a serial queue of the session's own, with the scope's staging directory.
    ///
    /// - Given: a staging directory
    /// - When:
    ///    - the transport opens a session with it
    /// - Then:
    ///    - the session's delegate is a `SessionDelegate` with that directory, its queue runs one callback at a time,
    ///      and its configuration carries the transfer user agent
    ///
    func testTheSessionsDelegateRunsOnASerialQueue() async throws {
        let staging = try makeStaging()
        let session = try await openStubSession(for: self, staging: staging, recorder: SessionEventRecorder(), answers: false)

        XCTAssertEqual((session.session.delegate as? SessionDelegate)?.staging, staging)
        XCTAssertEqual(session.session.delegateQueue.maxConcurrentOperationCount, 1)
        XCTAssertEqual(
            session.session.configuration.httpAdditionalHeaders as? [String: String],
            ["User-Agent": TransferUserAgent.value]
        )
    }

    /// Tasks are made suspended and tagged, and only a resume sends them.
    ///
    /// - Given: a live session on the stub
    /// - When:
    ///    - it makes an upload, a download and a multipart upload's part
    /// - Then:
    ///    - each URLSession task is suspended, of its kind, with its tag as its description, and the stub has had no
    ///      request; once the test resumes the tasks, each request reaches the stub once and completes
    ///
    func testTasksAreMadeSuspendedAndTagged() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let urls = ["upload", "download", "part"].map { StubURLProtocol.uniqueURL($0) }
        for url in urls {
            StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag\""]))
        }
        let file = try makeFile(Data("upload".utf8))
        let tags = [tag(part: 0), tag(part: 0, attempt: 2), tag(part: 1)]

        let tasks = try await [
            session.makeTask(for: .upload(put(urls[0]), file: file), tag: tags[0]),
            session.makeTask(for: .download(URLRequest(url: urls[1])), tag: tags[1]),
            session.makeTask(for: .upload(put(urls[2]), file: file), tag: tags[2])
        ]

        let made = try tasks.map { try XCTUnwrap($0.urlSessionTask) }
        XCTAssertEqual(made.map(\.state), [.suspended, .suspended, .suspended])
        XCTAssertEqual(made.map(\.taskDescription), tags.map(\.taskDescription))
        XCTAssertTrue(made[0] is URLSessionUploadTask)
        XCTAssertTrue(made[1] is URLSessionDownloadTask)
        XCTAssertTrue(made[2] is URLSessionUploadTask)
        XCTAssertEqual(urls.map { StubURLProtocol.received(at: $0).count }, [0, 0, 0])

        tasks.forEach { $0.resume() }
        for tag in tags {
            let completed = await recorder.wait(for: "completed \(tag.part).\(tag.attempt) 200")
            XCTAssertTrue(completed, "\(tag)")
        }
        XCTAssertEqual(urls.map { StubURLProtocol.received(at: $0).count }, [1, 1, 1])
    }

    /// Every request carries the transfer user agent, with each of Amplify's tokens once, whatever it carried before.
    ///
    /// - Given: a live session on the stub
    /// - When:
    ///    - it sends an upload whose request already has a user agent with Amplify's tokens, a download whose request
    ///      has another agent, and a multipart upload's part
    /// - Then:
    ///    - the stub gets the transfer user agent on the upload and the download, and on the part with V2's
    ///      ` MultiPart/UploadPart` after it; each Amplify token appears once in each
    ///
    func testEveryRequestCarriesTheUserAgentOnce() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let urls = ["upload", "download", "part"].map { StubURLProtocol.uniqueURL($0) }
        for url in urls {
            StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag\""]))
        }
        var upload = put(urls[0])
        upload.setValue("\(AmplifyUserAgent.library) \(AmplifyUserAgent.client)", forHTTPHeaderField: "User-Agent")
        var download = URLRequest(url: urls[1])
        download.setValue("other/1.0", forHTTPHeaderField: "User-Agent")
        let file = try makeFile(Data("upload".utf8))
        let tags = [tag(part: 0), tag(part: 0, attempt: 2), tag(part: 1)]

        try await session.makeTask(for: .upload(upload, file: file), tag: tags[0]).resume()
        try await session.makeTask(for: .download(download), tag: tags[1]).resume()
        try await session.makeTask(for: .upload(put(urls[2]), file: file), tag: tags[2]).resume()
        for tag in tags {
            await recorder.wait(for: "completed \(tag.part).\(tag.attempt) 200")
        }

        let agents = urls.map { StubURLProtocol.received(at: $0).first?.request.value(forHTTPHeaderField: "User-Agent") }
        XCTAssertEqual(agents, [TransferUserAgent.value, TransferUserAgent.value, "\(TransferUserAgent.value) MultiPart/UploadPart"])
        for agent in agents {
            let tokens = agent?.split(separator: " ").map(String.init) ?? []
            XCTAssertEqual(tokens.count(where: { $0 == AmplifyUserAgent.library }), 1, agent ?? "nil")
            XCTAssertEqual(tokens.count(where: { $0 == AmplifyUserAgent.client }), 1, agent ?? "nil")
        }
    }

    /// An upload sends its file and completes with S3's response.
    ///
    /// - Given: a stub that answers a PUT with 200, an ETag and a version ID, and no body
    /// - When:
    ///    - a session uploads a 100,000-byte file
    /// - Then:
    ///    - the stub gets the PUT with every byte; the completion is the last event, with status 200 and the headers,
    ///      found in any case, and no body or file; nothing is left in the staging directory
    ///
    func testAnUploadSendsItsFileAndCompletesWithTheResponse() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"]))
        let tag = tag(part: 0)

        try await session.makeTask(for: .upload(put(url), file: makeFile(Data(repeating: 7, count: 100_000))), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 200")

        let received = try XCTUnwrap(StubURLProtocol.received(at: url).first)
        XCTAssertEqual(received.request.httpMethod, "PUT")
        XCTAssertEqual(received.bodyBytes, 100_000)
        XCTAssertEqual(recorder.descriptions.last, "completed 0.1 200")
        let response = try XCTUnwrap(recorder.response(of: tag))
        XCTAssertEqual(response.header("ETag"), "\"etag-1\"")
        XCTAssertEqual(response.header("X-Amz-Version-Id"), "version-1")
        XCTAssertNil(response.body)
        XCTAssertNil(response.file)
        XCTAssertEqual(try contents(of: staging), [])
    }

    /// An upload's error body comes with its completion, so its failure can be read and classified.
    ///
    /// - Given: a stub that answers a PUT with 403 and S3's "Request has expired" error
    /// - When:
    ///    - a session uploads a file
    /// - Then:
    ///    - the completion has status 403 and the whole body; read as a transfer failure it is `AccessDenied`, which
    ///      the retry policy presigns again; the body's file is gone from the staging directory
    ///
    func testAnUploadsErrorBodyComesWithItsCompletion() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired", requestId: "REQUEST-403")
        StubURLProtocol.reply(to: url, with: .init(status: 403, chunks: [xml]))
        let tag = tag(part: 0)

        try await session.makeTask(for: .upload(put(url), file: makeFile(Data("bytes".utf8))), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 403")

        let response = try XCTUnwrap(recorder.response(of: tag))
        XCTAssertEqual(response.body, xml)
        let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
        XCTAssertEqual(failure.s3ErrorCode, "AccessDenied")
        XCTAssertEqual(failure.requestId, "REQUEST-403")
        XCTAssertEqual(RetryPolicy.classify(failure), .expiredURL)
        XCTAssertEqual(try contents(of: staging), [])
    }

    /// An upload's error body comes with its completion even when the staging directory can't keep it, so an expired
    /// URL is still presigned again.
    ///
    /// - Given: a live session whose base directory is a file, so its staging directory can't be made, and a stub that
    ///   answers a PUT with 403 and S3's "Request has expired" error, in two pieces
    /// - When:
    ///    - a session uploads a file
    /// - Then:
    ///    - the completion has status 403 and the whole body, which the retry policy reads as an expired URL
    ///
    func testAnUploadsErrorBodyComesWithItsCompletionWhenItCantBeStaged() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(
            for: self,
            staging: StagingDirectory(scope: .photos, baseDirectory: base),
            recorder: recorder
        )
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired", requestId: "REQUEST-403")
        StubURLProtocol.reply(to: url, with: .init(status: 403, chunks: [xml.prefix(40), xml.dropFirst(40)]))
        let tag = tag(part: 0)

        try await session.makeTask(for: .upload(put(url), file: makeFile(Data("bytes".utf8))), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 403")

        let response = try XCTUnwrap(recorder.response(of: tag))
        XCTAssertEqual(response.body, xml)
        let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
        XCTAssertEqual(RetryPolicy.classify(failure), .expiredURL)
    }

    /// An upload that S3 refused before its connection failed completes with S3's error, once the whole error document
    /// arrived; otherwise, and for a download, the connection's error stands.
    ///
    /// - Given: a stub that answers and holds, each body padded after it with whitespace, so that URLSession gives it
    ///   to the delegate at once: an upload with 403 and S3's `AccessDenied`, an upload with that error cut in half, an
    ///   upload with 200 and the whole error, and a download with the 403 and the whole error
    /// - When:
    ///    - once each answer has reached the task, and an upload's body the delegate, the connection is lost
    /// - Then:
    ///    - the first upload completes with status 403 and the whole body, which reads as `AccessDenied`, a permanent
    ///      failure; the others complete with `NSURLErrorNetworkConnectionLost`; nothing is left in the staging
    ///      directory
    ///
    func testAnUploadS3RefusedBeforeItsConnectionFailedCompletesWithS3sError() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Access Denied", requestId: "REQUEST-403")
        let padding = Data(repeating: 0x20, count: 16_384)
        let file = try makeFile(Data(repeating: 7, count: 1_000))
        let cases: [(name: String, status: Int, body: Data, isDownload: Bool)] = [
            ("refused", 403, xml + padding, false),
            ("cut-short", 403, xml.prefix(xml.count / 2) + padding, false),
            ("accepted", 200, xml + padding, false),
            ("download", 403, xml + padding, true)
        ]
        let tags = cases.indices.map { tag(part: 0, attempt: $0 + 1) }

        for (entry, tag) in zip(cases, tags) {
            let url = StubURLProtocol.uniqueURL(entry.name)
            StubURLProtocol.reply(to: url, with: .init(status: entry.status, chunks: [entry.body], holds: true))
            let request: TransportRequest = entry.isDownload ? .download(URLRequest(url: url)) : .upload(put(url), file: file)
            let task = try await session.makeTask(for: request, tag: tag)
            task.resume()
            let answered = await waitUntil {
                task.urlSessionTask?.response != nil && (entry.isDownload || size(of: staging.responseFile(for: tag)) == entry.body.count)
            }
            XCTAssertTrue(answered, entry.name)
            StubURLProtocol.failHeldRequest(to: url, with: URLError(.networkConnectionLost))
        }
        _ = await waitUntil { recorder.descriptions.count(where: { $0.hasPrefix("completed") }) == cases.count }

        XCTAssertEqual(Set(recorder.descriptions), [
            "completed 0.1 403",
            "completed 0.2 error NSURLErrorDomain -1005",
            "completed 0.3 error NSURLErrorDomain -1005",
            "completed 0.4 error NSURLErrorDomain -1005"
        ])
        let response = try XCTUnwrap(recorder.response(of: tags[0]))
        XCTAssertEqual(response.body, xml + padding)
        let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
        XCTAssertEqual(failure.s3ErrorCode, "AccessDenied")
        XCTAssertEqual(failure.requestId, "REQUEST-403")
        XCTAssertEqual(RetryPolicy.classify(failure), .permanent)
        XCTAssertEqual(try contents(of: staging), [])
    }

    /// A download is staged before it is reported, and its events come in order.
    ///
    /// - Given: a stub that answers a GET with 200, a length of 10 and an ETag, and the body
    /// - When:
    ///    - a session downloads it
    /// - Then:
    ///    - progress comes first, up to 10 of 10 bytes; the completion is last, with status 200, the ETag, no body,
    ///      and the staged file and its size, 10; the file holds the body and is the staging directory's only file
    ///
    func testADownloadIsStagedAndReportedInOrder() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(
            headers: ["Content-Length": "10", "ETag": "\"etag-1\""],
            chunks: [Data("helloworld".utf8)]
        ))
        let tag = tag(part: 0)

        try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 200")

        let events = recorder.descriptions
        XCTAssertEqual(events.last, "completed 0.1 200")
        let progress = events.dropLast()
        XCTAssertFalse(progress.isEmpty)
        XCTAssertTrue(progress.allSatisfy { $0.hasPrefix("progress 0.1 ") }, "\(events)")
        XCTAssertEqual(progress.last, "progress 0.1 10/10")
        let response = try XCTUnwrap(recorder.response(of: tag))
        XCTAssertEqual(response.header("etag"), "\"etag-1\"")
        XCTAssertNil(response.body)
        XCTAssertEqual(response.file, staging.downloadFile(for: tag))
        XCTAssertEqual(response.fileSize, 10)
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: tag)), Data("helloworld".utf8))
        XCTAssertEqual(try contents(of: staging), [staging.downloadFile(for: tag).lastPathComponent])
    }

    /// A download's error response reports no progress, and its completion carries S3's error body and the staged file.
    ///
    /// - Given: a stub that answers a GET with 403 and S3's error
    /// - When:
    ///    - a session downloads it
    /// - Then:
    ///    - the only event is the completion, with status 403, the error XML as its body, and the staged file holding
    ///      it
    ///
    func testADownloadsErrorResponseCarriesItsBodyAndNoProgress() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Access Denied")
        StubURLProtocol.reply(to: url, with: .init(status: 403, headers: ["Content-Length": "\(xml.count)"], chunks: [xml]))
        let tag = tag(part: 0)

        try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 403")

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 403"])
        let response = try XCTUnwrap(recorder.response(of: tag))
        XCTAssertEqual(response.body, xml)
        XCTAssertEqual(response.file, staging.downloadFile(for: tag))
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: tag)), xml)
    }

    /// A download whose file can't be staged fails at once, and its session's completion of it fails too, so the
    /// transfer never waits.
    ///
    /// - Given: a live session whose base directory is a file, so its staging directory can't be made
    /// - When:
    ///    - it downloads an object
    /// - Then:
    ///    - the task's first completion is the staging failure, with the file system's error underneath; the session's
    ///      own completion follows as a second, finding no staged file, which the coordinator drops (T5)
    ///
    func testADownloadThatCantBeStagedFails() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(
            for: self,
            staging: StagingDirectory(scope: .photos, baseDirectory: base),
            recorder: recorder
        )
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(chunks: [Data("bytes".utf8)]))
        let tag = tag(part: 0)

        try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag).resume()
        _ = await waitUntil { recorder.descriptions.count(where: { $0.hasPrefix("completed") }) == 2 }

        let completions = recorder.events.compactMap { event -> Error? in
            guard case .completed(tag, .failure(let error), _) = event else {
                return nil
            }
            return error
        }
        XCTAssertEqual(completions.count, 2, "\(recorder.descriptions)")
        assertS3Error(completions.first ?? FixtureError(), ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded file could not be moved into the transfer's staging directory.",
            suggestion: "Start the download again."
        ))
        XCTAssertNotNil((completions.first as? S3Error)?.underlyingError)
        assertS3Error(completions.last ?? FixtureError(), ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded file is missing from the transfer's staging directory.",
            suggestion: "Start the download again."
        ))
    }

    /// A request that gets no response completes with URLSession's error, which the retry policy retries.
    ///
    /// - Given: a stub that fails a PUT as a lost network would
    /// - When:
    ///    - a session uploads a file
    /// - Then:
    ///    - the completion carries `NSURLErrorNotConnectedToInternet`, a connectivity failure, which the retry policy
    ///      retries on a budget of its own
    ///
    func testARequestWithoutAResponseCompletesWithItsError() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(failure: URLError(.notConnectedToInternet)))
        let tag = tag(part: 0)

        try await session.makeTask(for: .upload(put(url), file: makeFile(Data("bytes".utf8))), tag: tag).resume()
        await recorder.wait(for: "completed 0.1 error NSURLErrorDomain -1009")

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -1009"])
        XCTAssertEqual(RetryPolicy.classify(try XCTUnwrap(recorder.error(of: tag))), .connectivity)
    }

    /// Invalidating a session cancels its tasks, reports them, then reports `.invalidated`; no task can be made after.
    ///
    /// - Given: a live session with a download the stub answered and never finishes
    /// - When:
    ///    - the session is invalidated, and asked for a task at once, and again once it is invalid
    /// - Then:
    ///    - both asks throw, where URLSession would raise; the download completes with `NSURLErrorCancelled`, then
    ///      `.invalidated` is the last event, and the session lets go of its delegate, so nothing more can be reported
    ///
    func testInvalidationCancelsTheTasksThenReportsInvalidated() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(headers: ["Content-Length": "100"], holds: true))
        let tag = tag(part: 0)
        try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag).resume()
        let answered = await waitUntil { !StubURLProtocol.received(at: url).isEmpty }
        XCTAssertTrue(answered)
        weak var delegate: SessionDelegate?
        delegate = session.session.delegate as? SessionDelegate
        XCTAssertNotNil(delegate)

        session.invalidateAndCancel()
        await assertClosing { try await session.makeTask(for: .download(URLRequest(url: url)), tag: self.tag(part: 0, attempt: 2)) }
        await recorder.wait(for: "invalidated")
        await assertClosing { try await session.makeTask(for: .download(URLRequest(url: url)), tag: self.tag(part: 0, attempt: 3)) }

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -999", "invalidated"])
        let released = await waitUntil { delegate == nil }
        XCTAssertTrue(released)
    }

    /// A session the system invalidates makes no more tasks either.
    ///
    /// - Given: a live session
    /// - When:
    ///    - its URLSession is invalidated without the transport, as the system may, and the session is then asked for
    ///      a task
    /// - Then:
    ///    - it reports `.invalidated`, and the ask throws, where URLSession would raise
    ///
    func testASessionTheSystemInvalidatesMakesNoTasks() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder, answers: false)

        session.session.invalidateAndCancel()
        await recorder.wait(for: "invalidated")

        await assertClosing { try await session.makeTask(for: .download(URLRequest(url: StubURLProtocol.uniqueURL())), tag: self.tag(part: 0)) }
        XCTAssertEqual(recorder.descriptions, ["invalidated"])
    }

    /// A cancelled task completes with `NSURLErrorCancelled`, and an upload cancelled for its resume data gives none.
    ///
    /// - Given: a live session with a download and an upload that the stub answered and holds
    /// - When:
    ///    - the download's task is cancelled, and the upload's is cancelled for its resume data
    /// - Then:
    ///    - the upload gives no resume data, and each task completes with `NSURLErrorCancelled`
    ///
    func testACancelledTaskCompletesWithNSURLErrorCancelled() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let urls = [StubURLProtocol.uniqueURL("photo.jpg"), StubURLProtocol.uniqueURL("video.mp4")]
        for url in urls {
            StubURLProtocol.reply(to: url, with: .init(headers: ["Content-Length": "100"], holds: true))
        }
        let download = try await session.makeTask(for: .download(URLRequest(url: urls[0])), tag: tag(part: 0))
        let upload = try await session.makeTask(for: .upload(put(urls[1]), file: makeFile(Data("bytes".utf8))), tag: tag(part: 0, attempt: 2))
        download.resume()
        upload.resume()
        let answered = await waitUntil { urls.allSatisfy { !StubURLProtocol.received(at: $0).isEmpty } }
        XCTAssertTrue(answered)

        download.cancel()
        let resumeData = await upload.cancelProducingResumeData()
        _ = await waitUntil { recorder.descriptions.count(where: { $0.hasPrefix("completed") }) == 2 }

        XCTAssertNil(resumeData)
        XCTAssertEqual(
            Set(recorder.descriptions),
            ["completed 0.1 error NSURLErrorDomain -999", "completed 0.2 error NSURLErrorDomain -999"]
        )
    }

    /// A paused download resumes from its resume data, as its tagged task, with the user agent it was first sent with.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object and holds, then answers a range request with the rest;
    ///   a session whose configuration sends another user agent, so the resumed request's can only come from the
    ///   resume data
    /// - When:
    ///    - the download's task is cancelled for its resume data, and a task is made from that data for the next
    ///      attempt and resumed
    /// - Then:
    ///    - the first task has no `ETag` before it is resumed, and its response's once cancelled; it completes with
    ///      `NSURLErrorCancelled`, whose error holds the same resume data, so it reads as a `ResumableDownloadFailure`,
    ///      which the coordinator drops as a paused task's; the new task is suspended until resumed and has its own
    ///      tag; the stub gets `Range: bytes=50000-` with the transfer user agent; the attempt's progress starts at the
    ///      offset and ends at the whole object, counted from byte 0, and it completes with 206 and the whole object
    ///      staged
    ///
    func testAPausedDownloadResumesFromItsResumeData() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder) { scope in
            let configuration = StubURLProtocol.configuration(for: scope)
            configuration.httpAdditionalHeaders = ["User-Agent": "configuration/1.0"]
            return configuration
        }
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let validators = ["ETag": "\"etag-1\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT", "Accept-Ranges": "bytes"]
        StubURLProtocol.reply(
            to: url,
            with: .init(
                headers: validators.merging(["Content-Length": "100000"]) { $1 },
                chunks: [Data(repeating: 1, count: 50_000)],
                holds: true
            ),
            .init(
                status: 206,
                headers: validators.merging(["Content-Length": "50000", "Content-Range": "bytes 50000-99999/100000"]) { $1 },
                chunks: [Data(repeating: 2, count: 50_000)]
            )
        )
        let first = tag(part: 0)
        let paused = try await session.makeTask(for: .download(URLRequest(url: url)), tag: first)
        XCTAssertNil(paused.responseETag)
        paused.resume()
        await recorder.wait(for: "progress 0.1 50000/100000")
        let resumeData = await paused.cancelProducingResumeData()
        XCTAssertEqual(paused.responseETag, "\"etag-1\"")

        let second = tag(part: 0, attempt: 2)
        let resumed = try await session.makeTask(for: .resumeDownload(try XCTUnwrap(resumeData)), tag: second)
        XCTAssertEqual(resumed.urlSessionTask?.state, .suspended)
        XCTAssertEqual(resumed.urlSessionTask?.taskDescription, second.taskDescription)
        resumed.resume()
        await recorder.wait(for: "completed 0.2 206")

        let range = StubURLProtocol.received(at: url).last?.request
        XCTAssertEqual(range?.value(forHTTPHeaderField: "Range"), "bytes=50000-")
        XCTAssertEqual(range?.value(forHTTPHeaderField: "User-Agent"), TransferUserAgent.value)
        let events = recorder.descriptions
        XCTAssertTrue(events.contains("completed 0.1 error NSURLErrorDomain -999 resumable"), "\(events)")
        XCTAssertEqual((recorder.error(of: first) as? ResumableDownloadFailure)?.resumeData, resumeData)
        XCTAssertEqual(events.first { $0.hasPrefix("progress 0.2 ") }?.hasPrefix("progress 0.2 50000/"), true, "\(events)")
        XCTAssertEqual(events.last { $0.hasPrefix("progress 0.2 ") }, "progress 0.2 100000/100000", "\(events)")
        XCTAssertEqual(events.last, "completed 0.2 206")
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: second)), Data(repeating: 1, count: 50_000) + Data(repeating: 2, count: 50_000))
    }

    /// A download whose connection is lost after bytes arrived fails with the resume data URLSession kept in its error,
    /// and a task made from that data continues from the offset.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object with validators and holds, then answers a range request
    ///   with the rest
    /// - When:
    ///    - the held request fails as a lost connection does, and a task is made from the failure's resume data for the
    ///      next attempt and resumed
    /// - Then:
    ///    - the first task's completion is a `ResumableDownloadFailure` with -1005 and its response's `ETag`; the new
    ///      task's request asks for `Range: bytes=50000-`, and it completes with 206 and the whole object staged
    ///
    func testADownloadThatLosesItsConnectionResumesFromItsErrorsResumeData() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let validators = ["ETag": "\"etag-1\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT", "Accept-Ranges": "bytes"]
        StubURLProtocol.reply(
            to: url,
            with: .init(
                headers: validators.merging(["Content-Length": "100000"]) { $1 },
                chunks: [Data(repeating: 1, count: 50_000)],
                holds: true
            ),
            .init(
                status: 206,
                headers: validators.merging(["Content-Length": "50000", "Content-Range": "bytes 50000-99999/100000"]) { $1 },
                chunks: [Data(repeating: 2, count: 50_000)]
            )
        )
        let first = tag(part: 0)
        try await session.makeTask(for: .download(URLRequest(url: url)), tag: first).resume()
        await recorder.wait(for: "progress 0.1 50000/100000")

        StubURLProtocol.failHeldRequest(to: url, with: URLError(.networkConnectionLost))
        await recorder.wait(for: "completed 0.1 error NSURLErrorDomain -1005 resumable")
        let failure = try XCTUnwrap(recorder.error(of: first) as? ResumableDownloadFailure, "\(recorder.descriptions)")
        XCTAssertEqual(failure.eTag, "\"etag-1\"")
        let second = tag(part: 0, attempt: 2)
        try await session.makeTask(for: .resumeDownload(failure.resumeData), tag: second).resume()
        await recorder.wait(for: "completed 0.2 206")

        XCTAssertEqual(StubURLProtocol.received(at: url).last?.request.value(forHTTPHeaderField: "Range"), "bytes=50000-")
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: second)), Data(repeating: 1, count: 50_000) + Data(repeating: 2, count: 50_000))
    }

    /// A task made from resume data that is cancelled for its resume data before it runs gives the data back, and a
    /// task made from that data continues from the offset.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object with validators and holds, then answers a range request
    ///   with the rest; the download's resume data, from a cancel for it
    /// - When:
    ///    - a task is made from that data, and cancelled for its resume data without being resumed; a task is made
    ///      from what that gives, and resumed
    /// - Then:
    ///    - the cancel gives resume data; the last task asks for `Range: bytes=50000-`, and completes with 206 and the
    ///      whole object staged
    ///
    func testATaskFromResumeDataCancelledBeforeItRunsGivesItsDataBack() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let paused = try await pausedHalfway(at: url, on: session, recorder: recorder)

        let unrun = try await session.makeTask(for: .resumeDownload(paused), tag: tag(part: 0, attempt: 2))
        let again = await unrun.cancelProducingResumeData()
        let last = tag(part: 0, attempt: 3)
        try await session.makeTask(for: .resumeDownload(try XCTUnwrap(again)), tag: last).resume()
        await recorder.wait(for: "completed 0.3 206")

        XCTAssertEqual(StubURLProtocol.received(at: url).last?.request.value(forHTTPHeaderField: "Range"), "bytes=50000-")
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: last)), Data(repeating: 1, count: 50_000) + Data(repeating: 2, count: 50_000))
    }

    /// A task made from resume data that is cancelled plainly before it runs spends the data once it is let go, as the
    /// coordinator lets go of a task it cancels: a second task made from the same data starts over from byte 0.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object with validators and holds; the download's resume data,
    ///   from a cancel for it
    /// - When:
    ///    - a task is made from that data, cancelled without being resumed, and let go; once its completion comes, a
    ///      second task is made from the same data, and resumed
    /// - Then:
    ///    - the first completes with `NSURLErrorCancelled`, with no resume data; the second asks for no `Range`, so
    ///      URLSession had lost the paused bytes
    ///
    func testATaskFromResumeDataCancelledPlainlyBeforeItRunsSpendsItsData() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let paused = try await pausedHalfway(at: url, on: session, recorder: recorder)

        try await session.makeTask(for: .resumeDownload(paused), tag: tag(part: 0, attempt: 2)).cancel()
        await recorder.wait(for: "completed 0.2 error NSURLErrorDomain -999")
        try await session.makeTask(for: .resumeDownload(paused), tag: tag(part: 0, attempt: 3)).resume()
        await recorder.wait(for: "completed 0.3 206")

        XCTAssertEqual(StubURLProtocol.received(at: url).map { $0.request.value(forHTTPHeaderField: "Range") }, [nil, nil])
    }

    /// A paused range resumes inside itself: the task made from its resume data asks for the rest of the range, not of
    /// the object.
    ///
    /// - Given: a stub that answers a request for bytes 1,000 to 100,999 with the first 40,000 of them, with
    ///   validators, and holds, then answers a range request with the rest
    /// - When:
    ///    - the download's task is cancelled for its resume data, and a task made from that data is resumed
    /// - Then:
    ///    - the new task asks for `Range: bytes=41000-100999`, and completes with 206 and the range's 100,000 bytes
    ///      staged
    ///
    func testAResumedRangeAsksForTheRestOfTheRange() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let validators = ["ETag": "\"etag-1\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT", "Accept-Ranges": "bytes"]
        StubURLProtocol.reply(
            to: url,
            with: .init(
                status: 206,
                headers: validators.merging(["Content-Length": "100000", "Content-Range": "bytes 1000-100999/200000"]) { $1 },
                chunks: [Data(repeating: 1, count: 40_000)],
                holds: true
            ),
            .init(
                status: 206,
                headers: validators.merging(["Content-Length": "60000", "Content-Range": "bytes 41000-100999/200000"]) { $1 },
                chunks: [Data(repeating: 2, count: 60_000)]
            )
        )
        var request = URLRequest(url: url)
        request.setValue("bytes=1000-100999", forHTTPHeaderField: "Range")
        let paused = try await session.makeTask(for: .download(request), tag: tag(part: 0))
        paused.resume()
        await recorder.wait(for: "progress 0.1 40000/100000")
        let resumeData = await paused.cancelProducingResumeData()

        let second = tag(part: 0, attempt: 2)
        try await session.makeTask(for: .resumeDownload(try XCTUnwrap(resumeData)), tag: second).resume()
        await recorder.wait(for: "completed 0.2 206")

        XCTAssertEqual(StubURLProtocol.received(at: url).map { $0.request.value(forHTTPHeaderField: "Range") }, ["bytes=1000-100999", "bytes=41000-100999"])
        XCTAssertEqual(try Data(contentsOf: staging.downloadFile(for: second)), Data(repeating: 1, count: 40_000) + Data(repeating: 2, count: 60_000))
    }

    /// A task made from resume data and cancelled before it runs deletes the bytes the data kept once it is let go, as
    /// the coordinator lets go of the task it makes to discard resume data.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object with validators and holds; the download's resume data,
    ///   from a cancel for it, and the partial file it names in the temporary directory
    /// - When:
    ///    - a task is made from that data, cancelled without being resumed, and let go
    /// - Then:
    ///    - the partial file is gone
    ///
    func testATaskFromResumeDataCancelledBeforeItRunsDeletesItsBytes() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let paused = try await pausedHalfway(at: StubURLProtocol.uniqueURL("video.mp4"), on: session, recorder: recorder)
        guard let file = partialFile(of: paused) else {
            throw XCTSkip("The resume data names no partial file in the temporary directory.")
        }

        try await session.makeTask(for: .resumeDownload(paused), tag: tag(part: 0, attempt: 0)).cancel()

        let deleted = await waitUntil { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(deleted)
    }

    /// A resumed download that gets an error response reports no progress, and its completion carries S3's error.
    ///
    /// - Given: a stub that sends half of a 100,000-byte object and holds, then answers the range request with 403 and
    ///   S3's "Request has expired" error
    /// - When:
    ///    - the download's task is cancelled for its resume data, and a task made from that data is resumed
    /// - Then:
    ///    - the new attempt's only event is its completion, with status 403 and the error XML as its body
    ///
    func testAResumedDownloadsErrorResponseReportsNoProgress() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        let validators = ["ETag": "\"etag-1\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT", "Accept-Ranges": "bytes"]
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired")
        StubURLProtocol.reply(
            to: url,
            with: .init(
                headers: validators.merging(["Content-Length": "100000"]) { $1 },
                chunks: [Data(repeating: 1, count: 50_000)],
                holds: true
            ),
            .init(status: 403, headers: ["Content-Length": "\(xml.count)"], chunks: [xml])
        )
        let paused = try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag(part: 0))
        paused.resume()
        await recorder.wait(for: "progress 0.1 50000/100000")
        let resumeData = await paused.cancelProducingResumeData()

        let second = tag(part: 0, attempt: 2)
        try await session.makeTask(for: .resumeDownload(try XCTUnwrap(resumeData)), tag: second).resume()
        await recorder.wait(for: "completed 0.2 403")

        XCTAssertEqual(recorder.descriptions.filter { $0.contains(" 0.2 ") }, ["completed 0.2 403"])
        XCTAssertEqual(recorder.response(of: second)?.body, xml)
    }

    /// Resume data that is no property-list dictionary, some of which URLSession would raise for, is refused without a
    /// task; a dictionary URLSession can't use fails its task.
    ///
    /// - Given: a live session
    /// - When:
    ///    - it is asked for tasks from resume data that is empty, a string, an array, and an empty dictionary, the last
    ///      three as property lists
    /// - Then:
    ///    - the first three throw `.transfer`, and no task is made; the fourth makes a task, which fails with
    ///      `NSURLErrorUnsupportedURL` once resumed on this local session
    ///
    func testResumeDataURLSessionWouldRaiseForIsRefused() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder, answers: false)
        let string = Data("garbage".utf8)
        let array = try PropertyListSerialization.data(fromPropertyList: [1, 2], format: .binary, options: 0)
        let dictionary = try PropertyListSerialization.data(fromPropertyList: [String: String](), format: .binary, options: 0)
        let before = probeTaskIdentifier(of: session)

        for data in [Data(), string, array] {
            do {
                _ = try await session.makeTask(for: .resumeDownload(data), tag: tag(part: 0))
                XCTFail("Expected the resume data to be refused")
            } catch {
                assertS3Error(error, ExpectedS3Error(
                    caseName: "transfer",
                    description: "The paused download's resume data could not be read.",
                    suggestion: "Start the download again."
                ))
            }
        }
        XCTAssertEqual(probeTaskIdentifier(of: session), before + 1, "a task was made")

        try await session.makeTask(for: .resumeDownload(dictionary), tag: tag(part: 0, attempt: 3)).resume()
        await recorder.wait(for: "completed 0.3 error NSURLErrorDomain -1002")
        XCTAssertEqual(recorder.descriptions, ["completed 0.3 error NSURLErrorDomain -1002"])
    }

    /// An upload whose file is missing is refused without a task: a background session would raise for it, and a local
    /// one would send no body.
    ///
    /// - Given: a live session, and a file that was deleted
    /// - When:
    ///    - it is asked for an upload of that file
    /// - Then:
    ///    - it throws `.localFile`, with texts that name no path; no task is made, and the stub gets no request
    ///
    func testAnUploadWhoseFileIsMissingIsRefused() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder, answers: false)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init())
        let file = try makeFile(Data("bytes".utf8))
        try FileManager.default.removeItem(at: file)
        let before = probeTaskIdentifier(of: session)

        do {
            _ = try await session.makeTask(for: .upload(put(url), file: file), tag: tag(part: 0))
            XCTFail("Expected the upload to be refused")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            ))
        }

        XCTAssertEqual(probeTaskIdentifier(of: session), before + 1, "a task was made")
        XCTAssertEqual(StubURLProtocol.received(at: url).count, 0)
        XCTAssertEqual(recorder.descriptions, [])
    }

    /// An upload is sent from a link to its file that only the client deletes, so a file deleted once its task is made
    /// is still sent whole, where a background session would have raised had it been gone at the call.
    ///
    /// - Given: a live session, and a 100,000-byte file
    /// - When:
    ///    - an upload task of the file is made, the file is deleted, and the task is resumed
    /// - Then:
    ///    - once the task is made, the staging directory holds only the task's link, which is the file; the stub gets
    ///      every byte, the completion is 200, and the link is gone
    ///
    func testAnUploadIsSentFromALinkOnlyTheClientDeletes() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag-1\""]))
        let file = try makeFile(Data(repeating: 7, count: 100_000))
        let fileNumber = try systemFileNumber(of: file)
        let tag = tag(part: 0)

        let task = try await session.makeTask(for: .upload(put(url), file: file), tag: tag)
        XCTAssertEqual(try contents(of: staging), [staging.uploadLink(for: tag).lastPathComponent])
        XCTAssertEqual(try systemFileNumber(of: staging.uploadLink(for: tag)), fileNumber)
        try FileManager.default.removeItem(at: file)
        task.resume()
        await recorder.wait(for: "completed 0.1 200")

        XCTAssertEqual(StubURLProtocol.received(at: url).first?.bodyBytes, 100_000)
        XCTAssertEqual(recorder.descriptions.last, "completed 0.1 200")
        XCTAssertEqual(try contents(of: staging), [])
    }

    /// An upload of a directory is refused without a task, as a background session could raise for it.
    ///
    /// - Given: a live session, and a directory
    /// - When:
    ///    - it is asked for an upload of the directory
    /// - Then:
    ///    - it throws `.localFile`, saying the local URL is a directory; no task is made, the stub gets no request,
    ///      nothing is reported, and nothing is linked
    ///
    func testAnUploadOfADirectoryIsRefused() async throws {
        let staging = try makeStaging()
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: staging, recorder: recorder, answers: false)
        let url = StubURLProtocol.uniqueURL("photos")
        StubURLProtocol.reply(to: url, with: .init())
        let directory = try makeTemporaryDirectory(for: self)
        let before = probeTaskIdentifier(of: session)

        do {
            _ = try await session.makeTask(for: .upload(put(url), file: directory), tag: tag(part: 0))
            XCTFail("Expected the upload to be refused")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL is a directory, which can't be uploaded.",
                suggestion: "Pass the URL of a file, then start the upload again."
            ))
        }

        XCTAssertEqual(probeTaskIdentifier(of: session), before + 1, "a task was made")
        XCTAssertEqual(StubURLProtocol.received(at: url).count, 0)
        XCTAssertEqual(recorder.descriptions, [])
        XCTAssertEqual(try contents(of: staging), [])
    }

    /// An upload whose file is there but out of the app's reach is refused as unreadable, with the reason underneath;
    /// a path through a regular file is missing, as a deleted one is.
    ///
    /// - Given: a live session, a file in a directory the app may not search, and a path through a regular file
    /// - When:
    ///    - it is asked for an upload of each
    /// - Then:
    ///    - the first throws `.localFile`, saying the file could not be read, with `EACCES` underneath; the second
    ///      throws `.localFile`, saying the file is missing; no task is made, the stub gets no request, and nothing is
    ///      reported
    ///
    func testAnUploadsFileOutOfReachIsRefusedAsUnreadable() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder, answers: false)
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init())
        let file = try makeFile(Data("bytes".utf8))
        let closed = file.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path) }
        let throughAFile = try makeFile(Data("bytes".utf8)).appendingPathComponent("photo.jpg", isDirectory: false)
        let before = probeTaskIdentifier(of: session)

        do {
            _ = try await session.makeTask(for: .upload(put(url), file: file), tag: tag(part: 0))
            XCTFail("Expected the upload to be refused")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload could not be read.",
                suggestion: "Check that the app can read the file, and that its protection lets it be read when the "
                    + "upload runs, then start the upload again."
            ))
            XCTAssertEqual(((error as? S3Error)?.underlyingError as? POSIXError)?.code, .EACCES)
        }
        do {
            _ = try await session.makeTask(for: .upload(put(url), file: throughAFile), tag: tag(part: 0, attempt: 2))
            XCTFail("Expected the upload to be refused")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            ))
        }

        XCTAssertEqual(probeTaskIdentifier(of: session), before + 1, "a task was made")
        XCTAssertEqual(StubURLProtocol.received(at: url).count, 0)
        XCTAssertEqual(recorder.descriptions, [])
    }

    /// An upload whose file can't be linked is sent from the file itself.
    ///
    /// - Given: a live session whose base directory is a file, so its staging directory can't be made, and a
    ///   100,000-byte file
    /// - When:
    ///    - it uploads the file
    /// - Then:
    ///    - the stub gets every byte, and the completion is 200
    ///
    func testAnUploadThatCantBeLinkedIsSentFromItsFile() async throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(
            for: self,
            staging: StagingDirectory(scope: .photos, baseDirectory: base),
            recorder: recorder
        )
        let url = StubURLProtocol.uniqueURL("photo.jpg")
        StubURLProtocol.reply(to: url, with: .init(headers: ["ETag": "\"etag-1\""]))

        try await session.makeTask(for: .upload(put(url), file: makeFile(Data(repeating: 7, count: 100_000))), tag: tag(part: 0)).resume()
        await recorder.wait(for: "completed 0.1 200")

        XCTAssertEqual(StubURLProtocol.received(at: url).first?.bodyBytes, 100_000)
        XCTAssertEqual(recorder.descriptions.last, "completed 0.1 200")
    }

    /// Two scopes' sessions stage their downloads in their own directories.
    ///
    /// - Given: live sessions of two scopes on one base directory
    /// - When:
    ///    - each downloads an object, with the same attempt's tag
    /// - Then:
    ///    - each object is staged in its own scope's directory
    ///
    func testTwoScopesStageTheirDownloadsApart() async throws {
        let base = try makeTemporaryDirectory(for: self)
        let photos = StagingDirectory(scope: .photos, baseDirectory: base)
        let videos = StagingDirectory(scope: .videos, baseDirectory: base)
        let photosEvents = SessionEventRecorder()
        let videosEvents = SessionEventRecorder()
        let photosSession = try await openStubSession(for: self, scope: .photos, staging: photos, recorder: photosEvents)
        let videosSession = try await openStubSession(for: self, scope: .videos, staging: videos, recorder: videosEvents)
        let urls = [StubURLProtocol.uniqueURL("photo.jpg"), StubURLProtocol.uniqueURL("video.mp4")]
        StubURLProtocol.reply(to: urls[0], with: .init(chunks: [Data("photo".utf8)]))
        StubURLProtocol.reply(to: urls[1], with: .init(chunks: [Data("video".utf8)]))
        let tag = tag(part: 0)

        try await photosSession.makeTask(for: .download(URLRequest(url: urls[0])), tag: tag).resume()
        try await videosSession.makeTask(for: .download(URLRequest(url: urls[1])), tag: tag).resume()
        await photosEvents.wait(for: "completed 0.1 200")
        await videosEvents.wait(for: "completed 0.1 200")

        XCTAssertEqual(photosEvents.response(of: tag)?.file, photos.downloadFile(for: tag))
        XCTAssertEqual(videosEvents.response(of: tag)?.file, videos.downloadFile(for: tag))
        XCTAssertEqual(try Data(contentsOf: photos.downloadFile(for: tag)), Data("photo".utf8))
        XCTAssertEqual(try Data(contentsOf: videos.downloadFile(for: tag)), Data("video".utf8))
    }

    /// A session lists its tasks with the descriptions they were made with, as reattach reads them back, and a listed
    /// task is the session's own: cancelling it cancels the download.
    ///
    /// - Given: a live session with a download the stub answered and never finishes, and a task never resumed, which a
    ///   default session doesn't list
    /// - When:
    ///    - the session lists its tasks, and the listed task is cancelled
    /// - Then:
    ///    - it lists the download alone, with its tag's description, which reads back as that tag, around the same
    ///      URLSession task, with the made task's `taskIdentifier`; the download then completes with
    ///      `NSURLErrorCancelled`, of that identifier
    ///
    func testASessionListsItsTasksWithTheirDescriptions() async throws {
        let recorder = SessionEventRecorder()
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: recorder)
        let url = StubURLProtocol.uniqueURL("video.mp4")
        StubURLProtocol.reply(to: url, with: .init(headers: ["Content-Length": "100"], holds: true))
        let running = try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag(part: 0))
        running.resume()
        _ = try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag(part: 0, attempt: 2))
        let answered = await waitUntil { !StubURLProtocol.received(at: url).isEmpty }
        XCTAssertTrue(answered)

        let listed = await session.allTasks()

        XCTAssertEqual(listed.map(\.taskDescription), [tag(part: 0).taskDescription])
        XCTAssertEqual(listed.first.flatMap { TaskTag(taskDescription: $0.taskDescription) }, tag(part: 0))
        XCTAssertTrue(listed.first?.task.urlSessionTask === running.urlSessionTask)
        XCTAssertNotNil(running.taskIdentifier)
        XCTAssertEqual(listed.first?.task.taskIdentifier, running.taskIdentifier)
        listed.first?.task.cancel()
        let cancelled = await recorder.wait(for: "completed 0.1 error NSURLErrorDomain -999")
        XCTAssertTrue(cancelled)
        XCTAssertEqual(recorder.events.last?.taskIdentifier, running.taskIdentifier)
    }

    /// Only a background session keeps an earlier launch's tasks, so startup cleanup's age rule knows whether such a
    /// task's end may still come after the listing: a session of the stub's ephemeral configuration doesn't, and a
    /// background configuration, which a test process may not open a session of, does.
    ///
    /// - Given: a live session of an ephemeral configuration, a background configuration, a default one and an
    ///   ephemeral one
    /// - When:
    ///    - each is asked whether it keeps an earlier launch's tasks
    /// - Then:
    ///    - the background configuration does, and the session and the other two don't
    ///
    func testOnlyABackgroundSessionKeepsAnEarlierLaunchesTasks() async throws {
        let session = try await openStubSession(for: self, staging: try makeStaging(), recorder: SessionEventRecorder(), answers: false)

        XCTAssertFalse(session.keepsEarlierLaunchesTasks)
        XCTAssertTrue(LiveSession.keepsEarlierLaunchesTasks(TransferSessionConfiguration.make(for: .photos, background: true)))
        XCTAssertFalse(LiveSession.keepsEarlierLaunchesTasks(TransferSessionConfiguration.make(for: .photos, background: false)))
        XCTAssertFalse(LiveSession.keepsEarlierLaunchesTasks(.ephemeral))
    }

    // MARK: - Helpers

    /// The resume data of a download of `url` cancelled for it once half of its 100,000 bytes arrived: the stub sends
    /// that half with validators and holds, then answers a range request with the rest, 206.
    private func pausedHalfway(at url: URL, on session: LiveSession, recorder: SessionEventRecorder) async throws -> Data {
        let validators = ["ETag": "\"etag-1\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT", "Accept-Ranges": "bytes"]
        StubURLProtocol.reply(
            to: url,
            with: .init(
                headers: validators.merging(["Content-Length": "100000"]) { $1 },
                chunks: [Data(repeating: 1, count: 50_000)],
                holds: true
            ),
            .init(
                status: 206,
                headers: validators.merging(["Content-Length": "50000", "Content-Range": "bytes 50000-99999/100000"]) { $1 },
                chunks: [Data(repeating: 2, count: 50_000)]
            )
        )
        let task = try await session.makeTask(for: .download(URLRequest(url: url)), tag: tag(part: 0))
        task.resume()
        await recorder.wait(for: "progress 0.1 50000/100000")
        let resumeData = await task.cancelProducingResumeData()
        return try XCTUnwrap(resumeData)
    }


    private func tag(part: Int, attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: transfer, part: part, attempt: attempt)
    }

    private func makeStaging() throws -> StagingDirectory {
        StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
    }

    private func makeFile(_ data: Data) throws -> URL {
        let file = try makeTemporaryDirectory(for: self).appendingPathComponent("upload.bin", isDirectory: false)
        try data.write(to: file)
        return file
    }

    private func put(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        return request
    }

    /// The identifier of a task made now on `session`, which is never resumed. URLSession numbers a session's tasks in
    /// order, so two of these are one apart unless a task was made between them; `allTasks` would miss such a task,
    /// since a local session lists no suspended one.
    private func probeTaskIdentifier(of session: LiveSession) -> Int {
        session.session.dataTask(with: URL(fileURLWithPath: "/dev/null")).taskIdentifier
    }

    /// The partial file `resumeData` names in the temporary directory, read as only a test may: the
    /// `NSURLSessionResumeInfoTempFileName` of a flat property list, or a `CFNetworkDownload_` name among a keyed
    /// archive's objects; `nil` unless that file exists.
    private func partialFile(of resumeData: Data) -> URL? {
        let plist = try? PropertyListSerialization.propertyList(from: resumeData, format: nil) as? [String: Any]
        let archived = (plist?["$objects"] as? [Any])?.compactMap { $0 as? String }.first { $0.hasPrefix("CFNetworkDownload_") }
        guard let name = plist?["NSURLSessionResumeInfoTempFileName"] as? String ?? archived, !name.contains("/") else {
            return nil
        }
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The size of `file`; `nil` if there is none.
    private func size(of file: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int
    }

    /// The inode of `file`, which every hard link to it shares.
    private func systemFileNumber(of file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
    }

    /// The names in the staging directory; none if it doesn't exist.
    private func contents(of staging: StagingDirectory) throws -> [String] {
        guard FileManager.default.fileExists(atPath: staging.url.path) else {
            return []
        }
        return try FileManager.default.contentsOfDirectory(atPath: staging.url.path)
    }

    private func assertClosing(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> any TransferTask
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected the closing session to refuse the task", file: file, line: line)
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The transfer stopped because this bucket's transfer session closed.",
                suggestion: "Start the transfer again."
            ), file: file, line: line)
        }
    }
}
