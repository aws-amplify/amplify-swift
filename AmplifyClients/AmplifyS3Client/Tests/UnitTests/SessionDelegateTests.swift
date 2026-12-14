//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The delegate's callbacks, called as URLSession would call them, with tasks of an ephemeral session that are never
/// resumed, so nothing is sent. `LiveTransportTests` runs them through a session.
final class SessionDelegateTests: XCTestCase {

    /// A finished download's file is in the staging directory by the time the callback returns, as it must be, since
    /// URLSession deletes the file then.
    ///
    /// - Given: a delegate whose staging directory doesn't exist yet, and a tagged download task
    /// - When:
    ///    - `didFinishDownloadingTo` is called with a file at URLSession's temporary location
    /// - Then:
    ///    - on return, the file is gone from that location and is in the staging directory, named for the task's tag,
    ///      with its bytes; the directory is excluded from backup; and nothing is reported, since the task's
    ///      completion carries the file
    ///
    func testADownloadIsMovedIntoStagingBeforeTheCallbackReturns() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: staging, events: recorder.sink)
        let session = makeSession()
        let tag = TaskTag(transfer: .new(), part: 0, attempt: 1)
        let task = session.downloadTask(with: URL(string: "https://my-photos.s3.us-east-1.amazonaws.com/photo.jpg")!)
        task.taskDescription = tag.taskDescription
        let location = try makeDownloadedFile(Data("the object's bytes".utf8))

        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: location)

        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
        let staged = staging.downloadFile(for: tag)
        XCTAssertEqual(try Data(contentsOf: staged), Data("the object's bytes".utf8))
        XCTAssertEqual(staged.lastPathComponent, "\(tag.transfer.stringValue).0.1.download")
        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(recorder.descriptions, [])
    }

    /// A download whose file can't be staged fails at once, with the file system's error underneath.
    ///
    /// - Given: a delegate whose base directory is a file, so its staging directory can't be made
    /// - When:
    ///    - `didFinishDownloadingTo` is called for a tagged download task
    /// - Then:
    ///    - it reports the task's completion as `.localFile`, with texts that name no path, and the error underneath;
    ///      the file is left where it was, for URLSession to delete
    ///
    func testADownloadThatCantBeStagedFailsAtOnce() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: StagingDirectory(scope: .photos, baseDirectory: base), events: recorder.sink)
        let session = makeSession()
        let tag = TaskTag(transfer: .new(), part: 0, attempt: 2)
        let task = session.downloadTask(with: URL(string: "https://my-photos.s3.us-east-1.amazonaws.com/photo.jpg")!)
        task.taskDescription = tag.taskDescription
        let location = try makeDownloadedFile(Data("bytes".utf8))

        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: location)

        XCTAssertEqual(recorder.descriptions, ["completed 0.2 localFile"])
        let error = try XCTUnwrap(recorder.error(of: tag))
        assertS3Error(error, ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded file could not be moved into the transfer's staging directory.",
            suggestion: "Check that the device has free storage, then start the download again."
        ))
        XCTAssertNotNil((error as? S3Error)?.underlyingError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
    }

    /// Progress is reported in the cumulative bytes URLSession counts, never in a callback's increment, with the total
    /// when URLSession knows it.
    ///
    /// - Given: a tagged upload task of a multipart upload's part, a tagged download task, and a tagged download task
    ///   that resumes
    /// - When:
    ///    - the upload sends its body in two steps; the download writes 30 then 20 bytes of an unknown size; and the
    ///      resumed download resumes at 40 of 100 bytes, then writes 25
    /// - Then:
    ///    - each callback reports one progress event, in order, with the bytes so far: 40 and 100 of 100 sent; 30 and
    ///      50 written of an unknown total; and 40, then 65, of 100
    ///
    func testProgressIsReportedInCumulativeBytes() throws {
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(
            staging: StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self)),
            events: recorder.sink
        )
        let session = makeSession()
        let transfer = TransferID.new()
        let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/part")!), from: Data())
        upload.taskDescription = TaskTag(transfer: transfer, part: 3, attempt: 1).taskDescription
        let download = session.downloadTask(with: URL(string: "https://example.com/object")!)
        download.taskDescription = TaskTag(transfer: transfer, part: 0, attempt: 2).taskDescription
        let resumed = session.downloadTask(with: URL(string: "https://example.com/object")!)
        resumed.taskDescription = TaskTag(transfer: transfer, part: 0, attempt: 3).taskDescription
        let unknown = NSURLSessionTransferSizeUnknown

        delegate.urlSession(session, task: upload, didSendBodyData: 40, totalBytesSent: 40, totalBytesExpectedToSend: 100)
        delegate.urlSession(session, task: upload, didSendBodyData: 60, totalBytesSent: 100, totalBytesExpectedToSend: 100)
        delegate.urlSession(session, downloadTask: download, didWriteData: 30, totalBytesWritten: 30, totalBytesExpectedToWrite: unknown)
        delegate.urlSession(session, downloadTask: download, didWriteData: 20, totalBytesWritten: 50, totalBytesExpectedToWrite: unknown)
        delegate.urlSession(session, downloadTask: resumed, didResumeAtOffset: 40, expectedTotalBytes: 100)
        delegate.urlSession(session, downloadTask: resumed, didWriteData: 25, totalBytesWritten: 65, totalBytesExpectedToWrite: 100)

        XCTAssertEqual(recorder.descriptions, [
            "progress 3.1 40/100",
            "progress 3.1 100/100",
            "progress 0.2 30/?",
            "progress 0.2 50/?",
            "progress 0.3 40/100",
            "progress 0.3 65/100"
        ])
    }

    /// An upload's response body is deleted from the staging directory whatever the task ends with.
    ///
    /// - Given: a tagged upload task that received its response body in two pieces
    /// - When:
    ///    - the task completes with an error, as when the connection drops after the body arrived
    /// - Then:
    ///    - its completion is the error, and no response body is left in the staging directory
    ///
    func testAnUploadsBodyIsDeletedWhenItsTaskFails() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: staging, events: recorder.sink)
        let session = makeSession()
        let tag = TaskTag(transfer: .new(), part: 0, attempt: 1)
        let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/object")!), from: Data())
        upload.taskDescription = tag.taskDescription
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Access Denied")

        delegate.urlSession(session, dataTask: upload, didReceive: xml.prefix(40))
        delegate.urlSession(session, dataTask: upload, didReceive: xml.dropFirst(40))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.responseFile(for: tag).path))
        delegate.urlSession(session, task: upload, didCompleteWithError: URLError(.networkConnectionLost))

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -1005"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.responseFile(for: tag).path))
    }

    /// A task's error goes on with its domain, code and description, but without the request it holds: the presigned
    /// URL, with the key, the credential and the signature, and the task, in it and in its underlying error.
    ///
    /// - Given: a tagged upload task of a presigned PUT of an identity path, and an error shaped as URLSession's for a
    ///   refused connection, whose failing URL is that PUT's, as is its underlying error's
    /// - When:
    ///    - the task completes with it
    /// - Then:
    ///    - the completion's error is `cannotConnectToHost` with the same description and stream error, and an
    ///      underlying error of the same domain and code; neither it nor the `S3Error` it maps to prints `X-Amz-`, the
    ///      key or the identity ID, which the error itself did
    ///
    func testATasksErrorGoesOnWithoutTheRequest() throws {
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(
            staging: StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self)),
            events: recorder.sink
        )
        let session = makeSession()
        let tag = TaskTag(transfer: .new(), part: 0, attempt: 1)
        let presigned = "https://my-photos.s3.us-east-1.amazonaws.com/private/us-east-1%3Aidentity-1/photo.jpg"
            + "?X-Amz-Credential=AKIDEXAMPLE&X-Amz-Security-Token=TOKEN&X-Amz-Signature=SIGNATURE"
        let url = try XCTUnwrap(URL(string: presigned))
        let upload = session.uploadTask(with: URLRequest(url: url), from: Data())
        upload.taskDescription = tag.taskDescription
        let underlying = NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorCannotConnectToHost, userInfo: [
            NSURLErrorFailingURLStringErrorKey: presigned,
            "_kCFStreamErrorCodeKey": 61,
            "_kCFStreamErrorDomainKey": 1
        ])
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, userInfo: [
            NSLocalizedDescriptionKey: "Could not connect to the server.",
            NSUnderlyingErrorKey: underlying,
            NSURLErrorFailingURLErrorKey: url,
            NSURLErrorFailingURLStringErrorKey: presigned,
            "_NSURLErrorFailingURLSessionTaskErrorKey": upload,
            "_NSURLErrorRelatedURLSessionTaskErrorKey": [upload],
            "_kCFStreamErrorCodeKey": 61,
            "_kCFStreamErrorDomainKey": 1
        ])
        XCTAssertTrue("\(error)".contains("X-Amz-Signature"))

        delegate.urlSession(session, task: upload, didCompleteWithError: error)

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -1004"])
        let passed = try XCTUnwrap(recorder.error(of: tag))
        XCTAssertEqual((passed as? URLError)?.code, .cannotConnectToHost)
        XCTAssertEqual(passed.localizedDescription, "Could not connect to the server.")
        XCTAssertEqual((passed as NSError).userInfo["_kCFStreamErrorCodeKey"] as? Int, 61)
        let passedUnderlying = try XCTUnwrap((passed as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)
        XCTAssertEqual(passedUnderlying.domain, "kCFErrorDomainCFNetwork")
        XCTAssertEqual(passedUnderlying.code, NSURLErrorCannotConnectToHost)
        let mapped = UploadMachine.map(passed)
        for text in ["\(passed)", String(reflecting: passed), "\(mapped)", String(reflecting: mapped)] {
            for secret in ["X-Amz-", "photo.jpg", "identity-1"] {
                XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
            }
        }
    }

    /// The delegate ignores tasks that carry no transfer's tag.
    ///
    /// - Given: a task with no description and one with another's
    /// - When:
    ///    - every callback is called for each, including a finished download and a completion with an error
    /// - Then:
    ///    - nothing is reported, nothing is staged, and the downloaded file is left for URLSession to delete
    ///
    func testTasksWithoutATransfersTagAreIgnored() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: staging, events: recorder.sink)
        let session = makeSession()
        let location = try makeDownloadedFile(Data("bytes".utf8))

        for description in [nil, "com.example.app.download"] {
            let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/a")!), from: Data())
            upload.taskDescription = description
            let download = session.downloadTask(with: URL(string: "https://example.com/b")!)
            download.taskDescription = description
            delegate.urlSession(session, task: upload, didSendBodyData: 1, totalBytesSent: 1, totalBytesExpectedToSend: 2)
            delegate.urlSession(session, dataTask: upload, didReceive: Data("<Error/>".utf8))
            delegate.urlSession(session, downloadTask: download, didWriteData: 1, totalBytesWritten: 1, totalBytesExpectedToWrite: 2)
            delegate.urlSession(session, downloadTask: download, didResumeAtOffset: 1, expectedTotalBytes: 2)
            delegate.urlSession(session, downloadTask: download, didFinishDownloadingTo: location)
            delegate.urlSession(session, task: upload, didCompleteWithError: nil)
            delegate.urlSession(session, task: download, didCompleteWithError: URLError(.networkConnectionLost))
        }

        XCTAssertEqual(recorder.descriptions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
    }

    /// Invalidation is reported, and a system invalidation is logged with its error's domain and code only.
    ///
    /// - Given: a delegate
    /// - When:
    ///    - the session becomes invalid without an error, as `invalidateAndCancel()` makes it, and with one whose text
    ///      names a path
    /// - Then:
    ///    - each reports `.invalidated`; only the second is logged, at debug, naming the scope's hash and the error's
    ///      domain and code, not its text
    ///
    func testInvalidationIsReported() throws {
        let sink = RecordingLogSink.shared
        let scope = TransferScope(bucket: "invalidation-\(UUID().uuidString.lowercased())", region: "us-east-1")
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(
            staging: StagingDirectory(scope: scope, baseDirectory: try makeTemporaryDirectory(for: self)),
            events: recorder.sink
        )
        let session = makeSession()
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorBackgroundSessionInUseByAnotherProcess,
            userInfo: [NSLocalizedDescriptionKey: "/Users/tester/Library/secret-path"]
        )

        delegate.urlSession(session, didBecomeInvalidWithError: nil)
        delegate.urlSession(session, didBecomeInvalidWithError: error)

        XCTAssertEqual(recorder.descriptions, ["invalidated", "invalidated"])
        XCTAssertEqual(
            sink.recorded.filter { $0.contains(scope.hash16) },
            ["debug AmplifyS3Client: Transfer session \(scope.hash16) became invalid: NSURLErrorDomain -996."]
        )
    }

    /// The end of the events the system delivered a background session is reported after them, for the calls waiting
    /// for it.
    ///
    /// - Given: a delegate, and a tagged upload task
    /// - When:
    ///    - the task's progress is reported, and then `urlSessionDidFinishEvents(forBackgroundURLSession:)` is called
    /// - Then:
    ///    - the delegate reports the progress, then `.finishedBackgroundEvents`
    ///
    func testTheEndOfABackgroundSessionsEventsIsReportedAfterThem() throws {
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(
            staging: StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self)),
            events: recorder.sink
        )
        let session = makeSession()
        let tag = TaskTag(transfer: .new(), part: 0, attempt: 1)
        let request = URLRequest(url: URL(string: "https://my-photos.s3.us-east-1.amazonaws.com/photo.jpg")!)
        let task = session.uploadTask(with: request, from: Data())
        task.taskDescription = tag.taskDescription

        delegate.urlSession(session, task: task, didSendBodyData: 5, totalBytesSent: 5, totalBytesExpectedToSend: 10)
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)

        XCTAssertEqual(recorder.descriptions, ["progress 0.1 5/10", "finished background events"])
    }

    // MARK: - Helpers

    /// An ephemeral session to make tasks with, which are never resumed; it is invalidated when the test ends.
    private func makeSession() -> URLSession {
        let session = URLSession(configuration: .ephemeral)
        addTeardownBlock { session.invalidateAndCancel() }
        return session
    }

    /// A file with `data`, where URLSession would leave a finished download.
    private func makeDownloadedFile(_ data: Data) throws -> URL {
        let file = try makeTemporaryDirectory(for: self).appendingPathComponent("CFNetworkDownload_1.tmp", isDirectory: false)
        try data.write(to: file)
        return file
    }
}
