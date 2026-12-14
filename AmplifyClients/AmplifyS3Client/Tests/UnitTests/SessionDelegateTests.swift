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
            suggestion: "Start the download again."
        ))
        XCTAssertNotNil((error as? S3Error)?.underlyingError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
    }

    /// A download that fails after its file was staged has the file deleted, since no transfer takes it.
    ///
    /// - Given: two tagged download tasks whose files were staged, as when an attempt is cancelled or replaced after
    ///   URLSession finished writing its file; the tasks were never resumed, so they have no response
    /// - When:
    ///    - the first completes with `NSURLErrorCancelled`, and the second without an error
    /// - Then:
    ///    - their completions are the cancellation and `NSURLErrorBadServerResponse`, and neither file is left
    ///
    func testAFailedDownloadsStagedFileIsDeleted() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: staging, events: recorder.sink)
        let session = makeSession()
        let transfer = TransferID.new()

        for (attempt, error) in [(1, URLError(.cancelled)), (2, nil)] as [(Int, URLError?)] {
            let tag = TaskTag(transfer: transfer, part: 0, attempt: attempt)
            let task = session.downloadTask(with: URL(string: "https://my-photos.s3.us-east-1.amazonaws.com/photo.jpg")!)
            task.taskDescription = tag.taskDescription
            delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: try makeDownloadedFile(Data("bytes".utf8)))
            XCTAssertTrue(FileManager.default.fileExists(atPath: staging.downloadFile(for: tag).path), "\(attempt)")

            delegate.urlSession(session, task: task, didCompleteWithError: error)

            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.downloadFile(for: tag).path), "\(attempt)")
        }
        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -999", "completed 0.2 error NSURLErrorDomain -1011"])
    }

    /// A download's failure carries the resume data URLSession put in its error, so the retry can continue from it;
    /// any other failure passes on as it is.
    ///
    /// - Given: tagged download tasks that were never resumed, so they have no response, and a tagged upload task
    /// - When:
    ///    - a download completes with `NSURLErrorNetworkConnectionLost` holding resume data, another with that error
    ///      holding none, and the upload with the error that holds resume data
    /// - Then:
    ///    - the first completion is a `ResumableDownloadFailure` with that data, no `ETag` and the -1005 error; the
    ///      other two are the errors as they were, with no wrapper
    ///
    func testADownloadsFailureCarriesTheResumeDataURLSessionKept() throws {
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(
            staging: StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self)),
            events: recorder.sink
        )
        let session = makeSession()
        let transfer = TransferID.new()
        let url = URL(string: "https://my-photos.s3.us-east-1.amazonaws.com/photo.jpg")!
        let data = resumeData("lost at 50000")
        let resumable = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: [NSURLSessionDownloadTaskResumeData: data])
        let plain = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        let tasks: [(URLSessionTask, NSError)] = [
            (session.downloadTask(with: url), resumable),
            (session.downloadTask(with: url), plain),
            (session.uploadTask(with: URLRequest(url: url), from: Data()), resumable)
        ]

        for (attempt, (task, error)) in tasks.enumerated() {
            task.taskDescription = TaskTag(transfer: transfer, part: 0, attempt: attempt + 1).taskDescription
            delegate.urlSession(session, task: task, didCompleteWithError: error)
        }

        XCTAssertEqual(recorder.descriptions, [
            "completed 0.1 error NSURLErrorDomain -1005 resumable",
            "completed 0.2 error NSURLErrorDomain -1005",
            "completed 0.3 error NSURLErrorDomain -1005"
        ])
        let failure = try XCTUnwrap(recorder.error(of: TaskTag(transfer: transfer, part: 0, attempt: 1)) as? ResumableDownloadFailure)
        XCTAssertEqual(failure.resumeData, data)
        XCTAssertNil(failure.eTag)
        XCTAssertEqual((failure.error as NSError).code, NSURLErrorNetworkConnectionLost)
        XCTAssertFalse(recorder.error(of: TaskTag(transfer: transfer, part: 0, attempt: 3)) is ResumableDownloadFailure)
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

    /// Every event carries the `taskIdentifier` of the URLSession task it is of, so that the coordinator tells apart
    /// two tasks with one tag, such as an earlier launch's and its restart's.
    ///
    /// - Given: a tagged upload task and a tagged download task of one session, and a delegate whose staging directory
    ///   can't be made
    /// - When:
    ///    - the upload sends body data, then fails; the download resumes at an offset, writes data, then finishes, and
    ///      its file can't be staged
    /// - Then:
    ///    - the two tasks have different identifiers, and each of the five events carries its own task's
    ///
    func testEveryEventCarriesItsTasksIdentifier() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: StagingDirectory(scope: .photos, baseDirectory: base), events: recorder.sink)
        let session = makeSession()
        let transfer = TransferID.new()
        let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/part")!), from: Data())
        upload.taskDescription = TaskTag(transfer: transfer, part: 1, attempt: 1).taskDescription
        let download = session.downloadTask(with: URL(string: "https://example.com/object")!)
        download.taskDescription = TaskTag(transfer: transfer, part: 0, attempt: 1).taskDescription

        delegate.urlSession(session, task: upload, didSendBodyData: 10, totalBytesSent: 10, totalBytesExpectedToSend: 100)
        delegate.urlSession(session, task: upload, didCompleteWithError: URLError(.timedOut))
        delegate.urlSession(session, downloadTask: download, didResumeAtOffset: 5, expectedTotalBytes: 50)
        delegate.urlSession(session, downloadTask: download, didWriteData: 5, totalBytesWritten: 10, totalBytesExpectedToWrite: 50)
        delegate.urlSession(session, downloadTask: download, didFinishDownloadingTo: try makeDownloadedFile(Data("bytes".utf8)))

        XCTAssertNotEqual(upload.taskIdentifier, download.taskIdentifier)
        XCTAssertEqual(recorder.descriptions, [
            "progress 1.1 10/100",
            "completed 1.1 error NSURLErrorDomain -1001",
            "progress 0.1 5/50",
            "progress 0.1 10/50",
            "completed 0.1 localFile"
        ])
        XCTAssertEqual(recorder.events.map(\.taskIdentifier), [
            upload.taskIdentifier,
            upload.taskIdentifier,
            download.taskIdentifier,
            download.taskIdentifier,
            download.taskIdentifier
        ])
    }

    /// An upload's response body is deleted from the staging directory whatever the task ends with.
    ///
    /// - Given: a tagged upload task that received its response body in two pieces, and has no response
    /// - When:
    ///    - the task completes with an error, as when the connection drops before any response arrived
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

    /// An upload's response body that the staging directory can't keep is kept in memory, after what was written
    /// there, up to the size of the largest error body, and taken once.
    ///
    /// - Given: a delegate whose staging directory can't be made, and one whose response file stops taking writes
    ///   after its first piece
    /// - When:
    ///    - the first gets an upload's error body in two pieces, and another's of more than the largest error body;
    ///      the second gets an upload's body in two pieces; and each body is taken twice
    /// - Then:
    ///    - the first takes have each body in order: the whole error; the first 65,536 bytes of the large one; and the
    ///      written piece, then the rest; the second takes have none, and no response file is left
    ///
    func testAnUploadsBodyIsKeptInMemoryWhenItCantBeStaged() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("base", isDirectory: false)
        try Data().write(to: base)
        let unstaged = SessionDelegate(staging: StagingDirectory(scope: .photos, baseDirectory: base), events: SessionEventRecorder().sink)
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let readOnly = SessionDelegate(staging: staging, events: SessionEventRecorder().sink)
        let session = makeSession()
        let transfer = TransferID.new()
        let tasks = (1 ... 3).map { attempt in
            let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/object")!), from: Data())
            upload.taskDescription = TaskTag(transfer: transfer, part: 0, attempt: attempt).taskDescription
            return (upload, TaskTag(transfer: transfer, part: 0, attempt: attempt))
        }
        let xml = S3Responses.errorXML(code: "AccessDenied", message: "Request has expired")

        unstaged.urlSession(session, dataTask: tasks[0].0, didReceive: xml.prefix(40))
        unstaged.urlSession(session, dataTask: tasks[0].0, didReceive: xml.dropFirst(40))
        for (byte, count) in [(UInt8(1), 40_000), (2, 40_000), (3, 10)] {
            unstaged.urlSession(session, dataTask: tasks[1].0, didReceive: Data(repeating: byte, count: count))
        }
        readOnly.urlSession(session, dataTask: tasks[2].0, didReceive: xml.prefix(40))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: staging.responseFile(for: tasks[2].1).path)
        readOnly.urlSession(session, dataTask: tasks[2].0, didReceive: xml.dropFirst(40))

        XCTAssertEqual(unstaged.takeResponseBody(for: tasks[0].1), xml)
        XCTAssertEqual(
            unstaged.takeResponseBody(for: tasks[1].1),
            Data(repeating: 1, count: 40_000) + Data(repeating: 2, count: S3ErrorBody.maximumSize - 40_000)
        )
        XCTAssertEqual(readOnly.takeResponseBody(for: tasks[2].1), xml)
        for (delegate, tag) in [(unstaged, tasks[0].1), (unstaged, tasks[1].1), (readOnly, tasks[2].1)] {
            XCTAssertNil(delegate.takeResponseBody(for: tag), "\(tag)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.responseFile(for: tasks[2].1).path))
    }

    /// An upload's link to its file is deleted when its task completes, whatever it ends with; the file stays.
    ///
    /// - Given: a file, and two tagged upload tasks, each sent from a link to it in the staging directory
    /// - When:
    ///    - one completes without an error, and the other with one
    /// - Then:
    ///    - each completion is reported, and each link is gone; the file is left
    ///
    func testAnUploadsLinkIsDeletedWhenItsTaskCompletes() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let recorder = SessionEventRecorder()
        let delegate = SessionDelegate(staging: staging, events: recorder.sink)
        let session = makeSession()
        let file = try makeDownloadedFile(Data("bytes".utf8))
        let transfer = TransferID.new()

        for (attempt, error) in [(1, nil), (2, URLError(.networkConnectionLost))] as [(Int, URLError?)] {
            let tag = TaskTag(transfer: transfer, part: 0, attempt: attempt)
            let link = try XCTUnwrap(staging.makeUploadLink(to: file, for: tag))
            let upload = session.uploadTask(with: URLRequest(url: URL(string: "https://example.com/object")!), fromFile: link)
            upload.taskDescription = tag.taskDescription
            delegate.urlSession(session, task: upload, didCompleteWithError: error)
            XCTAssertFalse(FileManager.default.fileExists(atPath: link.path), "\(attempt)")
        }

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -1011", "completed 0.2 error NSURLErrorDomain -1005"])
        XCTAssertEqual(try Data(contentsOf: file), Data("bytes".utf8))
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

    /// A download's failure keeps the resume data URLSession put in its error, read before the error goes on without
    /// the request: the redacted error holds neither the presigned URL nor the resume data, which goes beside it.
    ///
    /// - Given: a tagged download task of a presigned GET of an identity path that was never resumed, so it has no
    ///   response, and an error shaped as URLSession's for a lost connection, whose failing URL is that GET's and which
    ///   holds resume data
    /// - When:
    ///    - the task completes with it
    /// - Then:
    ///    - the completion is a `ResumableDownloadFailure` with the error's resume data; its error is
    ///      `networkConnectionLost` with the same description and no resume data, and neither the failure, its error
    ///      nor the `S3Error` that maps to prints `X-Amz-`, the key or the identity ID, which the error itself did
    ///
    func testADownloadsResumeDataGoesOnBesideItsErrorWithoutTheRequest() throws {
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
        let download = session.downloadTask(with: url)
        download.taskDescription = tag.taskDescription
        let data = resumeData("lost at 50000")
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: [
            NSLocalizedDescriptionKey: "The network connection was lost.",
            NSURLErrorFailingURLErrorKey: url,
            NSURLErrorFailingURLStringErrorKey: presigned,
            NSURLSessionDownloadTaskResumeData: data,
            "_NSURLErrorFailingURLSessionTaskErrorKey": download
        ])
        XCTAssertTrue("\(error)".contains("X-Amz-Signature"))

        delegate.urlSession(session, task: download, didCompleteWithError: error)

        XCTAssertEqual(recorder.descriptions, ["completed 0.1 error NSURLErrorDomain -1005 resumable"])
        let failure = try XCTUnwrap(recorder.error(of: tag) as? ResumableDownloadFailure)
        XCTAssertEqual(failure.resumeData, data)
        XCTAssertEqual((failure.error as? URLError)?.code, .networkConnectionLost)
        XCTAssertEqual(failure.error.localizedDescription, "The network connection was lost.")
        XCTAssertNil((failure.error as NSError).userInfo[NSURLSessionDownloadTaskResumeData])
        let mapped = DownloadMachine.map(failure.error)
        let texts = ["\(failure)", "\(failure.error)", String(reflecting: failure.error), "\(mapped)", String(reflecting: mapped)]
        for text in texts {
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
