//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The single-part upload and download machines rebuilt from what an earlier launch saved: their link to the earlier
/// launch's tasks, the check of an upload's file against its record, and the commands that come meanwhile. The upload
/// is of `/tmp/photo.jpg`, 100 bytes modified 7 s after the reference date, and the download of `public/video.mp4`.
final class ReattachMachineTests: XCTestCase {
    private let context = TransferMachineContext(
        now: 0,
        date: Date(timeIntervalSinceReferenceDate: 0),
        retryPolicy: RetryPolicy(random: { 0.5 })
    )
    private let target = BucketTarget(bucketName: "my-app-bucket", region: "us-east-1")
    private let uploadId = TransferID("upload-1")
    private let downloadId = TransferID("download-1")

    // MARK: - A single-part upload

    /// A rebuilt upload adopts its latest attempt's task if the session has it; otherwise it saves its record, so its age
    /// counts from this launch, and checks its file against the record first, then starts its next attempt past every
    /// one seen.
    ///
    /// - Given: two uploads saved in progress
    /// - When:
    ///    - one is linked with its attempt 2's task; the other with none, attempt 3 seen, and its file is then found as
    ///      the record has it
    /// - Then:
    ///    - the first resumes attempt 2's task and runs, saving nothing; the second saves itself waiting and checks its
    ///      file, then presigns attempt 4
    ///
    func testARebuiltUploadAdoptsItsTaskOrChecksItsFileFirst() throws {
        var adopting = try rebuiltUpload()
        var restarting = try rebuiltUpload()

        XCTAssertEqual(describe(adopting.transition(.linked(linked(tag(uploadId, 2))), context: context)), ["resume task 2"])
        XCTAssertEqual(adopting.progress.state, .inProgress)
        XCTAssertEqual(describe(restarting.transition(.linked(linked(lastAttempt: 3)), context: context)), ["persist waiting", "inspect file"])
        XCTAssertEqual(describe(restarting.transition(.fileInspected(attributes(size: 100, modified: 7)), context: context)), ["presign 4"])
    }

    /// A pause before the link applies once the tasks are linked: an adopted task is paused, and with no task the upload
    /// is paused while its file is checked.
    ///
    /// - Given: two uploads saved in progress, each paused before its link
    /// - When:
    ///    - one is linked with its attempt 1's task, and the other with none
    /// - Then:
    ///    - the pauses ask for nothing; the first resumes its task, saves itself paused and pauses the task; the second
    ///      asks for the check of its file, then saves itself paused
    ///
    func testAPauseBeforeAnUploadsLinkAppliesAfterIt() throws {
        var adopting = try rebuiltUpload()
        var restarting = try rebuiltUpload()

        XCTAssertEqual(describe(adopting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(adopting.progress.state, .paused)
        XCTAssertEqual(describe(restarting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(
            describe(adopting.transition(.linked(linked(tag(uploadId, 1))), context: context)),
            ["resume task 1", "persist paused", "pause task 1"]
        )
        XCTAssertEqual(describe(restarting.transition(.linked(linked()), context: context)), ["inspect file", "persist paused"])
        XCTAssertEqual(restarting.progress.state, .paused)
    }

    /// While its file is checked, a pause stops the attempt, whose check is made again after a resume, and a cancel
    /// ends the upload.
    ///
    /// - Given: two rebuilt uploads checking their files, linked with no task
    /// - When:
    ///    - one is paused, its check then comes back, and it is resumed and its file found as the record has it; the
    ///      other is cancelled
    /// - Then:
    ///    - the pause saves it paused, and the check is ignored; the resume saves it waiting and checks the file again,
    ///      then presigns attempt 1; the cancel saves it cancelled and finishes it
    ///
    func testAPauseResumeOrCancelWhileTheFileIsChecked() throws {
        var paused = try rebuiltUpload()
        var cancelled = try rebuiltUpload()
        _ = paused.transition(.linked(linked()), context: context)
        _ = cancelled.transition(.linked(linked()), context: context)

        XCTAssertEqual(describe(paused.transition(.command(.pause), context: context)), ["persist paused"])
        XCTAssertEqual(describe(paused.transition(.fileInspected(attributes(size: 100, modified: 7)), context: context)), [])
        XCTAssertEqual(describe(paused.transition(.command(.resume), context: context)), ["persist waiting", "inspect file"])
        XCTAssertEqual(describe(paused.transition(.fileInspected(attributes(size: 100, modified: 7)), context: context)), ["presign 1"])
        XCTAssertEqual(describe(cancelled.transition(.command(.cancel), context: context)), ["persist cancelled", "finish cancelled"])
    }

    /// A file of the record's size but another modification date has changed since the upload started: the upload
    /// fails with `.localFile` before it sends anything.
    ///
    /// - Given: a rebuilt upload checking its file, linked with no task
    /// - When:
    ///    - its file is found at 100 bytes, modified 8 s after the reference date instead of 7 s
    /// - Then:
    ///    - it saves itself failed and finishes with `.localFile`, naming a changed file
    ///
    func testAFileOfAnotherModificationDateFailsTheUpload() throws {
        var machine = try rebuiltUpload()
        _ = machine.transition(.linked(linked()), context: context)

        let actions = machine.transition(.fileInspected(attributes(size: 100, modified: 8)), context: context)

        XCTAssertEqual(describe(actions), ["persist failed", "finish localFile"])
        guard case .finish(.failure(let error))? = actions.last else {
            return XCTFail("Expected a failure: \(describe(actions))")
        }
        XCTAssertEqual(error.errorDescription, "The file to upload changed after the upload started.")
    }

    /// A file of the record's size and modification date but another inode number is another file put in its place:
    /// the upload fails with `.localFile` before it sends anything.
    ///
    /// - Given: a rebuilt upload checking its file, linked with no task, whose record has inode 1
    /// - When:
    ///    - its file is found at 100 bytes, modified 7 s after the reference date, with inode 2
    /// - Then:
    ///    - it saves itself failed and finishes with `.localFile`, naming a changed file
    ///
    func testAFileOfAnotherInodeNumberFailsTheUpload() throws {
        var machine = try rebuiltUpload()
        _ = machine.transition(.linked(linked()), context: context)

        let actions = machine.transition(.fileInspected(attributes(size: 100, modified: 7, inode: 2)), context: context)

        XCTAssertEqual(describe(actions), ["persist failed", "finish localFile"])
        guard case .finish(.failure(let error))? = actions.last else {
            return XCTFail("Expected a failure: \(describe(actions))")
        }
        XCTAssertEqual(error.errorDescription, "The file to upload changed after the upload started.")
    }

    /// An upload saved paused adopts its latest attempt's task only to pause it again, since its pause may not have
    /// reached the task before the app went away: a 2xx the task reports completes it (T7). Otherwise it stays paused,
    /// and a resume checks its file first, then starts past the attempts seen. With no task it adopts nothing.
    ///
    /// - Given: three uploads saved paused
    /// - When:
    ///    - two are linked with their attempt 1's task, and one with none; the first's task then ends cancelled, its
    ///      pause is through, it is resumed, and its file is found as the record has it; the second's task reports a
    ///      200
    /// - Then:
    ///    - the links resume each task and pause it, with no write, and the third's asks for nothing; all stay paused.
    ///      The first's resume saves it waiting and checks the file, then presigns attempt 2; the second completes
    ///      with the 200's ETag
    ///
    func testAPausedRebuiltUploadPausesItsTaskAgainAndChecksItsFileOnResume() throws {
        var machine = try rebuiltUpload(state: .paused)
        var finished = try rebuiltUpload(state: .paused)
        var idle = try rebuiltUpload(state: .paused)

        XCTAssertEqual(describe(machine.transition(.linked(linked(tag(uploadId, 1))), context: context)), ["resume task 1", "pause task 1"])
        XCTAssertEqual(describe(finished.transition(.linked(linked(tag(uploadId, 1))), context: context)), ["resume task 1", "pause task 1"])
        XCTAssertEqual(describe(idle.transition(.linked(linked(lastAttempt: 1)), context: context)), [])
        XCTAssertEqual([machine, finished, idle].map(\.progress.state), [.paused, .paused, .paused])
        XCTAssertEqual(describe(machine.transition(.completed(tag(uploadId, 1), .failure(URLError(.cancelled))), context: context)), [])
        XCTAssertEqual(describe(machine.transition(.taskPaused(tag(uploadId, 1), resumeData: nil, eTag: nil), context: context)), [])
        XCTAssertEqual(machine.progress.state, .paused)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "inspect file"])
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 100, modified: 7)), context: context)), ["presign 2"])
        let completed = finished.transition(.completed(tag(uploadId, 1), uploaded(headers: ["ETag": "\"etag-1\""])), context: context)
        XCTAssertEqual(describe(completed), ["persist completed", "finish completed"])
    }

    /// A download saved paused without resume data adopts its latest attempt's task only to pause it again, since its
    /// pause may have found the task finished: a 2xx the task reports completes it (T7). One saved with resume data
    /// adopts nothing, and resumes from that data.
    ///
    /// - Given: two downloads saved paused, one without resume data and one with it
    /// - When:
    ///    - each is linked with its attempt 1's task, and the first's task reports a 200 with its file
    /// - Then:
    ///    - the first's link resumes the task and pauses it, and its 200 moves the file to the local file; the second's
    ///      link asks for nothing; both are paused until then
    ///
    func testAPausedRebuiltDownloadPausesItsTaskAgainUnlessItHasResumeData() throws {
        var paused = downloadRecord()
        paused.state = .paused
        var withData = paused
        withData.resumeData = Data([1, 2, 3])
        var finished = try XCTUnwrap(DownloadMachine(reattaching: paused, target: target))
        var resumable = try XCTUnwrap(DownloadMachine(reattaching: withData, target: target))

        XCTAssertEqual(describe(finished.transition(.linked(linked(tag(downloadId, 1))), context: context)), ["resume task 1", "pause task 1"])
        XCTAssertEqual(describe(resumable.transition(.linked(linked(tag(downloadId, 1))), context: context)), [])
        XCTAssertEqual([finished, resumable].map(\.progress.state), [.paused, .paused])
        let file = URL(fileURLWithPath: "/tmp/staging/download-1.0.1.download")
        let response = TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: file)
        XCTAssertEqual(describe(finished.transition(.completed(tag(downloadId, 1), .success(response)), context: context)), ["move file 1"])
    }

    /// A rebuilt upload takes the stall watchdog of the client whose context it takes, armed if its task runs and has
    /// sent some of its body but not all; it keeps the first it takes. One whose task has sent nothing, which URLSession
    /// may still hold back, is watched from the task's first progress report.
    ///
    /// - Given: uploads of 100 bytes that adopted their attempt 1's task, which had sent 40 bytes, none, or all 100, and
    ///   one checking its file
    /// - When:
    ///    - each takes a 60 s watchdog at 5 s, and the first then a 10 s one; at 20 s, the task that had sent nothing
    ///      reports 10 bytes sent
    /// - Then:
    ///    - the first counts its task's 40 bytes, and its deadline is 55 s, where the 60 s watchdog's window opens; the
    ///      others have none, and the second's report then arms it, to open its window at 70 s
    ///
    func testARebuiltUploadTakesItsContextsStallWatchdog() throws {
        var adopted = try rebuiltUpload()
        var unsent = try rebuiltUpload()
        var sent = try rebuiltUpload()
        var checking = try rebuiltUpload()
        _ = adopted.transition(.linked(linked(tag(uploadId, 1), sent: 40)), context: context)
        _ = unsent.transition(.linked(linked(tag(uploadId, 1))), context: context)
        _ = sent.transition(.linked(linked(tag(uploadId, 1), sent: 100)), context: context)
        _ = checking.transition(.linked(linked()), context: context)

        adopted.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        adopted.takeStallWatchdog(StallWatchdog(interval: seconds(10)), now: seconds(6))
        unsent.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        sent.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))
        checking.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: seconds(5))

        XCTAssertEqual(adopted.progress, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .inProgress))
        XCTAssertEqual(adopted.deadline, seconds(55))
        XCTAssertEqual([unsent, sent, checking].map(\.deadline), [nil, nil, nil])
        XCTAssertEqual([unsent, sent, checking].map(\.watchdog?.interval), [seconds(60), seconds(60), seconds(60)])
        _ = unsent.transition(.progress(tag(uploadId, 1), bytes: 10, total: 100), context: at(20))
        XCTAssertEqual(unsent.deadline, seconds(70))
    }

    /// An upload that has its watchdog as it links is watched from the link only if the task it adopts has sent some of
    /// its body but not all.
    ///
    /// - Given: three rebuilt uploads of 100 bytes, each with a 60 s watchdog taken before the link
    /// - When:
    ///    - at 0 s, each adopts its attempt 1's task, which had sent 40 bytes, none, or all 100
    /// - Then:
    ///    - each resumes its task; the first's deadline is 50 s, where the window opens, and the others have none
    ///
    func testAnAdoptedTaskIsWatchedFromTheLinkOnlyIfItHasSentPartOfItsBody() throws {
        let sentBytes: [Int64] = [40, 0, 100]

        let machines = try sentBytes.map { sent in
            var machine = try rebuiltUpload()
            machine.takeStallWatchdog(StallWatchdog(interval: seconds(60)), now: 0)
            XCTAssertNil(machine.deadline)
            XCTAssertEqual(describe(machine.transition(.linked(linked(tag(uploadId, 1), sent: sent)), context: context)), ["resume task 1"])
            return machine
        }

        XCTAssertEqual(machines.map(\.deadline), [seconds(50), nil, nil])
    }

    // MARK: - A download

    /// A rebuilt download adopts its latest attempt's task. One pinned to a version may have been made from resume data,
    /// so a failure that shows its data was unusable starts the download again at once, as such a task's does; a lost
    /// connection is retried after a backoff, pinned or not. With no task, a pinned download saves its record, so its
    /// age counts from this launch, and presigns its next attempt past every one seen, with `If-Match` on its version
    /// and its range.
    ///
    /// - Given: two downloads pinned to `etag-1` and one not pinned, saved in progress, and a pinned download of bytes 0
    ///   to 1,023 with no task
    /// - When:
    ///    - the first three are linked with their attempt 2's task, which then loses its connection, but for one pinned
    ///      download's, which fails with an unsupported URL; the fourth with none, attempt 3 seen, and its URL is
    ///      presigned
    /// - Then:
    ///    - each adopted task is resumed; the unsupported URL presigns attempt 3, and each lost connection asks for
    ///      nothing and waits out a backoff; the fourth saves itself waiting and presigns attempt 4, a GET with
    ///      `If-Match: "etag-1"` and `Range: bytes=0-1023`
    ///
    func testARebuiltDownloadAdoptsItsTaskOrStartsAgainWithIfMatch() throws {
        var pinned = try rebuiltDownload(eTag: "\"etag-1\"")
        var unusable = try rebuiltDownload(eTag: "\"etag-1\"")
        var unpinned = try rebuiltDownload()
        var restarting = try rebuiltDownload(eTag: "\"etag-1\"", range: .closed(0 ... 1_023))
        let lost = Result<TaskResponse, any Error>.failure(URLError(.networkConnectionLost))
        let unsupported = Result<TaskResponse, any Error>.failure(URLError(.unsupportedURL))

        XCTAssertEqual(describe(pinned.transition(.linked(linked(tag(downloadId, 2))), context: context)), ["resume task 2"])
        XCTAssertEqual(describe(unusable.transition(.linked(linked(tag(downloadId, 2))), context: context)), ["resume task 2"])
        XCTAssertEqual(describe(unpinned.transition(.linked(linked(tag(downloadId, 2))), context: context)), ["resume task 2"])
        XCTAssertEqual(describe(unusable.transition(.completed(tag(downloadId, 2), unsupported), context: context)), ["presign 3"])
        XCTAssertEqual(describe(pinned.transition(.completed(tag(downloadId, 2), lost), context: context)), [])
        XCTAssertNotNil(pinned.deadline)
        XCTAssertEqual(describe(unpinned.transition(.completed(tag(downloadId, 2), lost), context: context)), [])
        XCTAssertNotNil(unpinned.deadline)
        XCTAssertEqual(describe(restarting.transition(.linked(linked(lastAttempt: 3)), context: context)), ["persist waiting", "presign 4"])
        let presigned = restarting.transition(.presigned(tag(downloadId, 4), URL(string: "https://my-app-bucket.s3.amazonaws.com/x")!), context: context)
        guard case .startTask(_, .download(let request))? = presigned.first else {
            return XCTFail("Expected a download task: \(describe(presigned))")
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"etag-1\"")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-1023")
    }

    /// A pause before a download's link applies once the tasks are linked: the download is saved paused and its adopted
    /// task paused for its resume data, as a running download's pause does, and with no task the next attempt waits
    /// paused.
    ///
    /// - Given: two downloads saved in progress, each paused before its link
    /// - When:
    ///    - one is linked with its attempt 1's task, and the other with none
    /// - Then:
    ///    - the pauses ask for nothing; the first resumes its task, saves itself paused and pauses the task for its
    ///      resume data; the second presigns attempt 1, then saves itself paused
    ///
    func testAPauseBeforeADownloadsLinkAppliesAfterIt() throws {
        var adopting = try rebuiltDownload()
        var restarting = try rebuiltDownload()

        XCTAssertEqual(describe(adopting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(describe(restarting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(describe(adopting.transition(.linked(linked(tag(downloadId, 1))), context: context)), ["resume task 1", "persist paused", "pause task 1"])
        XCTAssertEqual(describe(restarting.transition(.linked(linked()), context: context)), ["presign 1", "persist paused"])
        XCTAssertEqual(restarting.progress.state, .paused)
    }

    // MARK: - A record it can't go on from

    /// A record without what its machine needs builds none, which reattach then fails: an upload's without its file,
    /// its size, its file's modification date or its inode number, and a download's without its local file.
    ///
    /// - Given: the records of an upload and a download saved in progress, and copies of the upload's without its
    ///   source, its size, its file's modification date or its inode number, and of the download's without its local
    ///   file
    /// - When:
    ///    - a machine is built from each
    /// - Then:
    ///    - the whole records build one, and none of the copies does
    ///
    func testARecordWithoutWhatItNeedsBuildsNoMachine() {
        var noSource = uploadRecord()
        noSource.source = nil
        var noSize = uploadRecord()
        noSize.size = nil
        var noModificationDate = uploadRecord()
        noModificationDate.sourceModificationDate = nil
        var noInode = uploadRecord()
        noInode.sourceInode = nil
        var noDestination = downloadRecord()
        noDestination.destination = nil

        XCTAssertNotNil(UploadMachine(reattaching: StoredTransfer(record: uploadRecord(), parts: []), target: target))
        for record in [noSource, noSize, noModificationDate, noInode] {
            XCTAssertNil(UploadMachine(reattaching: StoredTransfer(record: record, parts: []), target: target))
        }
        XCTAssertNotNil(DownloadMachine(reattaching: downloadRecord(), target: target))
        XCTAssertNil(DownloadMachine(reattaching: noDestination, target: target))
    }

    // MARK: - Startup cleanup

    /// Whether a link adopts a task is asked of a copy, so the question leaves the machine as it was.
    ///
    /// - Given: a rebuilt upload and a rebuilt download
    /// - When:
    ///    - each is asked about a link with its attempt 2's task, and about one with none, then linked with none
    /// - Then:
    ///    - each adopts only with the task; the link then saves each and checks the upload's file and presigns the
    ///      download's attempt 1, as with no question before
    ///
    func testAdoptsAsksACopyWhetherTheLinkAdoptsATask() throws {
        var upload = try rebuiltUpload()
        var download = try rebuiltDownload()

        XCTAssertTrue(upload.adopts(linked(tag(uploadId, 2)), context: context))
        XCTAssertFalse(upload.adopts(linked(), context: context))
        XCTAssertTrue(download.adopts(linked(tag(downloadId, 2)), context: context))
        XCTAssertFalse(download.adopts(linked(), context: context))

        XCTAssertEqual(describe(upload.transition(.linked(linked()), context: context)), ["persist waiting", "inspect file"])
        XCTAssertEqual(describe(download.transition(.linked(linked()), context: context)), ["persist waiting", "presign 1"])
    }

    /// Startup cleanup's `.fail` ends a rebuilt upload or download with its error, in place of its link or later, paused
    /// or not, and saves it failed; a download whose staged file is being moved ends as the move does.
    ///
    /// - Given: an upload in place of its link, a paused upload, an upload running its adopted task, a download in place
    ///   of its link, and a download moving its staged file
    /// - When:
    ///    - each is given `.fail` with `.localFile`
    /// - Then:
    ///    - each upload, and the first download, save themselves failed and finish with `.localFile`; the moving download
    ///      asks for nothing, and completes with its move
    ///
    func testFailEndsARebuiltUploadOrDownloadButAMove() throws {
        let failure = UploadSource.failure(UploadSource.Failure.changed)
        var unlinked = try rebuiltUpload()
        var paused = try rebuiltUpload(state: .paused)
        var running = try rebuiltUpload()
        XCTAssertEqual(describe(running.transition(.linked(linked(tag(uploadId, 1))), context: context)), ["resume task 1"])
        var download = try rebuiltDownload()
        var moving = try rebuiltDownload()
        XCTAssertEqual(describe(moving.transition(.linked(linked(tag(downloadId, 1))), context: context)), ["resume task 1"])
        let staged = URL(fileURLWithPath: "/tmp/staged.download")
        let headers = ["ETag": "\"etag-1\"", "Content-Length": "10"]
        XCTAssertEqual(describe(moving.transition(.completed(tag(downloadId, 1), downloaded(headers: headers, file: staged)), context: context)), ["move file 1"])

        XCTAssertEqual(describe(unlinked.transition(.fail(failure), context: context)), ["persist failed", "finish localFile"])
        XCTAssertEqual(describe(paused.transition(.fail(failure), context: context)), ["persist failed", "finish localFile"])
        XCTAssertEqual(describe(running.transition(.fail(failure), context: context)), ["persist failed", "finish localFile"])
        XCTAssertEqual(describe(download.transition(.fail(failure), context: context)), ["persist failed", "finish localFile"])
        XCTAssertEqual(describe(moving.transition(.fail(failure), context: context)), [])
        XCTAssertEqual(describe(moving.transition(.fileMoved(tag(downloadId, 1), size: 10), context: context)), ["persist completed", "finish completed"])
    }

    // MARK: - Helpers

    /// The upload of `/tmp/photo.jpg` to `public/photo.jpg` that an earlier launch saved with `state`.
    private func rebuiltUpload(state: S3TransferState = .inProgress) throws -> UploadMachine {
        try XCTUnwrap(UploadMachine(reattaching: StoredTransfer(record: uploadRecord(state: state), parts: []), target: target))
    }

    /// The record of the upload `rebuiltUpload(state:)` rebuilds.
    private func uploadRecord(state: S3TransferState = .inProgress) -> TransferRecord {
        var record = TransferRecord.make(uploadId.stringValue, revision: 3, state: state)
        record.contentType = "image/jpeg"
        record.source = URL(fileURLWithPath: "/tmp/photo.jpg")
        record.size = 100
        record.sourceModificationDate = Date(timeIntervalSinceReferenceDate: 7)
        record.sourceInode = 1
        return record
    }

    /// The download of `public/video.mp4` to `/tmp/video.mp4` that an earlier launch saved in progress, pinned to
    /// `eTag`, of `range`.
    private func rebuiltDownload(eTag: String? = nil, range: S3ByteRange? = nil) throws -> DownloadMachine {
        try XCTUnwrap(DownloadMachine(reattaching: downloadRecord(eTag: eTag, range: range), target: target))
    }

    /// The record of the download `rebuiltDownload(eTag:range:)` rebuilds.
    private func downloadRecord(eTag: String? = nil, range: S3ByteRange? = nil) -> TransferRecord {
        var record = TransferRecord.make(downloadId.stringValue, revision: 3, kind: .downloadFile, key: "public/video.mp4")
        record.destination = URL(fileURLWithPath: "/tmp/video.mp4")
        record.eTag = eTag
        record.bytesRange = range
        return record
    }

    private func tag(_ transfer: TransferID, _ attempt: Int) -> TaskTag {
        TaskTag(transfer: transfer, part: 0, attempt: attempt)
    }

    /// The link to `tags`, the earlier launch's tasks, each of which has sent `sent` bytes, whose latest attempt is
    /// theirs, or `lastAttempt` with none.
    private func linked(_ tags: TaskTag..., lastAttempt: Int? = nil, sent: Int64 = 0) -> LinkedTasks {
        let last = tags.map(\.attempt).max() ?? lastAttempt
        return LinkedTasks(
            tags: Set(tags),
            lastAttempts: last.map { [0: $0] } ?? [:],
            partFiles: [:],
            bytesSent: Dictionary(tags.map { ($0, sent) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// The context of an event at `time` seconds.
    private func at(_ time: TimeInterval) -> TransferMachineContext {
        TransferMachineContext(now: seconds(time), date: context.date, retryPolicy: context.retryPolicy)
    }

    /// Each action as "inspect file", "resolve key", "presign 1", "start task 1", "resume task 1", "pause task 1",
    /// "cancel task 1", "read file 1", "move file 1", "persist <state>", "finish completed" or "finish <S3Error case>".
    private func describe(_ actions: [TransferAction]) -> [String] {
        actions.map { action in
            switch action {
            case .inspectFile:
                "inspect file"
            case .resolveKey:
                "resolve key"
            case .presign(let tag, _):
                "presign \(tag.attempt)"
            case .startTask(let tag, _):
                "start task \(tag.attempt)"
            case .resumeTask(let tag):
                "resume task \(tag.attempt)"
            case .pauseTask(let tag):
                "pause task \(tag.attempt)"
            case .cancelTask(let tag):
                "cancel task \(tag.attempt)"
            case .readFile(let tag, _):
                "read file \(tag.attempt)"
            case .moveFile(let tag, _, _):
                "move file \(tag.attempt)"
            case .persist(let record):
                "persist \(record.state.storedName)"
            case .finish(.success):
                "finish completed"
            case .finish(.failure(let error)):
                "finish \(error.caseName)"
            case .stageData, .createUpload, .slicePart, .presignPart, .stopTask, .removeFile, .completeUpload, .abortUpload,
                 .persistPart, .listParts, .headObject:
                // Only `uploadData` and a multipart upload ask for these.
                "unexpected \(action)"
            }
        }
    }
}
