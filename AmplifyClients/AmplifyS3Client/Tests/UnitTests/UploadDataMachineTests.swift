//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The `uploadData` machine on its own: it resolves the key, stages the bytes, then gives every event to an
/// `UploadMachine` of the staged file and that key, whose records are `uploadData`'s and whose deadline is its own;
/// what a pause, a resume, a cancel, a key that can't be resolved or a failed write does meanwhile; and the texts of
/// the staged file's failures.
final class UploadDataMachineTests: XCTestCase {
    private let context = TransferMachineContext(
        now: 0,
        date: Date(timeIntervalSinceReferenceDate: 0),
        retryPolicy: RetryPolicy(random: { 0.5 })
    )
    private let staged = URL(fileURLWithPath: "/tmp/staging/upload-1.data")
    private let url = URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/public/notes.txt")!

    /// An upload resolves its key, stages its bytes, then uploads the staged file to that key as `uploadFile` uploads a
    /// file: it checks the file, checks the key, and saves `uploadData` records whose source is the staged file, which
    /// it then owns.
    ///
    /// - Given: a machine uploading 100 bytes to an identity path as `text/plain`
    /// - When:
    ///    - it starts, its key resolves to `public/notes.txt`, its bytes are staged, the staged file is inspected and
    ///      the key resolves again
    /// - Then:
    ///    - it asks to resolve the identity path, still holding the bytes and wanting no staging; then to stage the 100
    ///      bytes, and holds them no longer; then to inspect the staged file; then to resolve the key it resolved, as a
    ///      string, which asks no identity ID; then to persist a waiting `uploadData` record of the staged file, with
    ///      its size, modification date and inode number and the content type, and to presign a PUT; it shows 0 of 100
    ///      bytes, waiting, throughout; it wants the staging only while the bytes are written, and owns the staged file
    ///      once it is staged, and no file before
    ///
    func testAnUploadStagesItsBytesThenUploadsTheStagedFile() throws {
        var machine = makeMachine(size: 100, path: .fromIdentityID { _ in "public/notes.txt" })
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        XCTAssertFalse(machine.wantsStaging)

        let start = machine.transition(.start, context: context)
        XCTAssertEqual(describe(start), ["resolve key"])
        guard case .resolveKey(let identityPath)? = start.first, case .identityID = identityPath.source else {
            return XCTFail("Expected the identity path's resolve: \(describe(start))")
        }
        XCTAssertEqual(machine.data, objectBytes(100))
        XCTAssertFalse(machine.wantsStaging)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        let keyResolved = machine.transition(.resolved(key: "public/notes.txt"), context: context)
        XCTAssertEqual(describe(keyResolved), ["stage data"])
        guard case .stageData(let data)? = keyResolved.first else {
            return XCTFail("Expected the bytes' staging: \(describe(keyResolved))")
        }
        XCTAssertEqual(data, objectBytes(100))
        XCTAssertNil(machine.data)
        XCTAssertTrue(machine.wantsStaging)
        XCTAssertNil(machine.ownedFile)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        let stagedActions = machine.transition(.dataStaged(staged), context: context)
        XCTAssertEqual(describe(stagedActions), ["inspect file"])
        guard case .inspectFile(let inspected)? = stagedActions.first else {
            return XCTFail("Expected an inspection: \(describe(stagedActions))")
        }
        XCTAssertEqual(inspected, staged)
        XCTAssertFalse(machine.wantsStaging)
        XCTAssertEqual(machine.ownedFile, staged)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        let inspectedActions = machine.transition(.fileInspected(attributes(size: 100, modified: 7, inode: 42)), context: context)
        XCTAssertEqual(describe(inspectedActions), ["resolve key"])
        guard case .resolveKey(let stringPath)? = inspectedActions.first, case .string(let key) = stringPath.source else {
            return XCTFail("Expected the resolved key's check: \(describe(inspectedActions))")
        }
        XCTAssertEqual(key, "public/notes.txt")
        let resolved = machine.transition(.resolved(key: "public/notes.txt"), context: context)

        XCTAssertEqual(describe(resolved), ["persist waiting", "presign 1"])
        let record = try XCTUnwrap(records(resolved).first)
        XCTAssertEqual(record.kind, .uploadData)
        XCTAssertEqual(record.key, "public/notes.txt")
        XCTAssertEqual(record.source, staged)
        XCTAssertEqual(record.size, 100)
        XCTAssertEqual(record.sourceModificationDate, Date(timeIntervalSinceReferenceDate: 7))
        XCTAssertEqual(record.sourceInode, 42)
        XCTAssertEqual(record.contentType, "text/plain")
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
    }

    /// A pause while the bytes are written carries over to the upload of the staged file, which is checked and resolved,
    /// then saved as paused until a resume; a resume while they are written undoes the pause.
    ///
    /// - Given: two machines whose bytes are being written
    /// - When:
    ///    - the first is paused, its bytes are staged, its file inspected and its key resolved, then it is resumed; the
    ///      second is paused and resumed, then its bytes are staged
    /// - Then:
    ///    - the first shows 0 of 100 bytes paused while its bytes are written, and still wants them written; it asks to
    ///      inspect the staged file, to resolve the key and then only to persist a paused record, and on the resume to
    ///      persist a waiting record and check the staged file again, then, as it is unchanged, to presign a PUT; the
    ///      second shows waiting once resumed, and asks to inspect its staged file
    ///
    func testAPauseWhileTheBytesAreWrittenCarriesOverToTheUpload() {
        var paused = writingMachine(size: 100)
        XCTAssertEqual(describe(paused.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(paused.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .paused))
        XCTAssertTrue(paused.wantsStaging)

        XCTAssertEqual(describe(paused.transition(.dataStaged(staged), context: context)), ["inspect file"])
        XCTAssertEqual(paused.progress.state, .paused)
        XCTAssertEqual(describe(paused.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(paused.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist paused"])
        XCTAssertEqual(describe(paused.transition(.command(.resume), context: context)), ["persist waiting", "inspect file"])
        XCTAssertEqual(describe(paused.transition(.fileInspected(attributes(size: 100)), context: context)), ["presign 1"])

        var resumed = writingMachine(size: 100)
        _ = resumed.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(resumed.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(resumed.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        XCTAssertEqual(describe(resumed.transition(.dataStaged(staged), context: context)), ["inspect file"])
        XCTAssertEqual(resumed.progress.state, .waiting)
    }

    /// A pause while the key resolves carries over to the write and then to the upload; a resume meanwhile undoes it.
    ///
    /// - Given: two machines whose key is being resolved
    /// - When:
    ///    - the first is paused, its key resolves, its bytes are staged, its file is inspected and its key checked; the
    ///      second is paused and resumed, then its key resolves
    /// - Then:
    ///    - the first shows 0 of 100 bytes paused while its key resolves, wanting no staging; once its key resolves it
    ///      asks to stage the bytes, still paused; then to inspect the staged file, to check the key and then only to
    ///      persist a paused record; the second shows waiting once resumed, and asks to stage its bytes, still waiting
    ///
    func testAPauseWhileTheKeyResolvesCarriesOverToTheWrite() {
        var paused = makeMachine(size: 100)
        XCTAssertEqual(describe(paused.transition(.start, context: context)), ["resolve key"])
        XCTAssertEqual(describe(paused.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(paused.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .paused))
        XCTAssertFalse(paused.wantsStaging)

        XCTAssertEqual(describe(paused.transition(.resolved(key: "public/notes.txt"), context: context)), ["stage data"])
        XCTAssertEqual(paused.progress.state, .paused)
        XCTAssertTrue(paused.wantsStaging)
        XCTAssertEqual(describe(paused.transition(.dataStaged(staged), context: context)), ["inspect file"])
        XCTAssertEqual(describe(paused.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(paused.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist paused"])

        var resumed = makeMachine(size: 100)
        _ = resumed.transition(.start, context: context)
        _ = resumed.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(resumed.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(resumed.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        XCTAssertEqual(describe(resumed.transition(.resolved(key: "public/notes.txt"), context: context)), ["stage data"])
        XCTAssertEqual(resumed.progress.state, .waiting)
    }

    /// A cancel while the key resolves ends the upload at once, as cancelled, before anything is written or saved; the
    /// key that resolves afterwards asks for nothing.
    ///
    /// - Given: a machine whose key is being resolved
    /// - When:
    ///    - it is cancelled, then its key resolves
    /// - Then:
    ///    - the cancel asks only to finish with the upload's `.cancelled`, and the machine holds the bytes no longer
    ///      and wants no staging; the key asks for nothing, and the machine shows 0 of 100 bytes, cancelled, and owns
    ///      no file
    ///
    func testACancelWhileTheKeyResolvesEndsTheUploadWithNothingWritten() {
        var machine = makeMachine(size: 100)
        _ = machine.transition(.start, context: context)

        let cancel = machine.transition(.command(.cancel), context: context)
        XCTAssertEqual(describe(cancel), ["finish cancelled"])
        XCTAssertNil(machine.data)
        XCTAssertFalse(machine.wantsStaging)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), [])

        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .cancelled))
        XCTAssertNil(machine.ownedFile)
    }

    /// A key that can't be resolved ends the upload before anything is written or saved, with the resolve's error.
    ///
    /// - Given: a machine whose key is being resolved
    /// - When:
    ///    - the resolve fails with `.credentials`, as for an identity ID provider that throws, then a key resolves
    /// - Then:
    ///    - it asks only to finish with that error; it holds the bytes no longer and wants no staging; the late key
    ///      asks for nothing; it shows 0 of 100 bytes, failed, and owns no file
    ///
    func testAKeyThatCantBeResolvedEndsTheUploadBeforeTheWrite() {
        var machine = makeMachine(size: 100)
        _ = machine.transition(.start, context: context)
        let failure = S3Error.credentials("The identity ID provider could not provide an identity ID.", "Sign in, then try again.")

        let actions = machine.transition(.resolveFailed(failure), context: context)

        XCTAssertEqual(describe(actions), ["finish credentials"])
        guard case .finish(.failure(let error))? = actions.first else {
            return XCTFail("Expected a finish: \(describe(actions))")
        }
        assertS3Error(error, ExpectedS3Error(
            caseName: "credentials",
            description: "The identity ID provider could not provide an identity ID.",
            suggestion: "Sign in, then try again."
        ))
        XCTAssertNil(machine.data)
        XCTAssertFalse(machine.wantsStaging)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), [])
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .failed))
        XCTAssertNil(machine.ownedFile)
    }

    /// A cancel while the bytes are written ends the upload at once, as cancelled, with no record, since no key is
    /// known, and the write stops before its next step; a staged file that comes back afterwards is the coordinator's
    /// to delete.
    ///
    /// - Given: a machine whose bytes are being written
    /// - When:
    ///    - it is cancelled, then its bytes are staged
    /// - Then:
    ///    - the cancel asks only to finish with the upload's `.cancelled`, and the machine no longer wants the bytes
    ///      written; the staged file asks for nothing, and the machine shows 0 of 100 bytes, cancelled, and owns no file
    ///
    func testACancelWhileTheBytesAreWrittenEndsTheUploadAtOnce() {
        var machine = writingMachine(size: 100)

        let cancel = machine.transition(.command(.cancel), context: context)
        XCTAssertEqual(describe(cancel), ["finish cancelled"])
        XCTAssertFalse(machine.wantsStaging)
        guard case .finish(.failure(let error))? = cancel.first else {
            return XCTFail("Expected a finish: \(describe(cancel))")
        }
        assertS3Error(error, ExpectedS3Error(
            caseName: "cancelled",
            description: "The upload was cancelled.",
            suggestion: "Start the upload again."
        ))
        XCTAssertEqual(describe(machine.transition(.dataStaged(staged), context: context)), [])

        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .cancelled))
        XCTAssertNil(machine.ownedFile)
    }

    /// A write that fails ends the upload with `.localFile`, whose suggestion is to free storage when the device had
    /// none left, with the error underneath; an `S3Error` passes through.
    ///
    /// - Given: machines whose bytes are being written
    /// - When:
    ///    - their writes fail with POSIX's `ENOSPC` and `EDQUOT`, Cocoa's out-of-space error, POSIX's `EACCES`, and an
    ///      `S3Error`
    /// - Then:
    ///    - each asks only to finish: the first four with `.localFile`, saying the data could not be written to the
    ///      staging directory, the first three suggesting to free storage and the fourth to start again, each with its
    ///      error underneath; the last with the `S3Error` as it is; each shows 0 of 100 bytes, failed, and no longer
    ///      wants the bytes written
    ///
    func testAWriteThatFailsEndsTheUploadWithLocalFile() {
        let description = "The data to upload could not be written to the transfer's staging directory."
        let noStorage = "Check that the device has free storage, then start the upload again."
        let cases: [(Error, ExpectedS3Error)] = [
            (POSIXError(.ENOSPC), ExpectedS3Error(caseName: "localFile", description: description, suggestion: noStorage)),
            (POSIXError(.EDQUOT), ExpectedS3Error(caseName: "localFile", description: description, suggestion: noStorage)),
            (CocoaError(.fileWriteOutOfSpace), ExpectedS3Error(caseName: "localFile", description: description, suggestion: noStorage)),
            (POSIXError(.EACCES), ExpectedS3Error(caseName: "localFile", description: description, suggestion: "Start the upload again.")),
            (S3Error.unknown("A fixture's error.", "Try again."), ExpectedS3Error(
                caseName: "unknown",
                description: "A fixture's error.",
                suggestion: "Try again."
            ))
        ]

        for (written, expected) in cases {
            var machine = writingMachine(size: 100)

            let actions = machine.transition(.stageFailed(written), context: context)

            XCTAssertEqual(describe(actions), ["finish \(expected.caseName)"], "\(written)")
            guard case .finish(.failure(let error))? = actions.first else {
                XCTFail("Expected a finish for \(written): \(describe(actions))")
                continue
            }
            assertS3Error(error, expected)
            if expected.caseName == "localFile" {
                XCTAssertEqual((error.underlyingError as NSError?)?.code, (written as NSError).code, "\(written)")
            }
            XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .failed))
            XCTAssertFalse(machine.wantsStaging)
        }
    }

    /// The staged file is the client's copy of the data, which the app never had, so its failures have texts of their
    /// own, which suggest only starting again: when its inspection, its PUT's task, its PUT or a part's copy fails.
    ///
    /// - Given: machines uploading the staged bytes: three of 100 bytes, and one of 101 bytes, over a threshold of 100,
    ///   whose part 1 is being copied
    /// - When:
    ///    - the first's inspection fails with POSIX's `EACCES`; the second's task is refused, as for a missing file; the
    ///      third's PUT fails with URLSession's missing file; the fourth's part copy finds the file changed
    /// - Then:
    ///    - each finishes with `.localFile` and "Start the upload again.": the client's copy of the data to upload could
    ///      not be read, with `EACCES` underneath; is missing; is missing, with the URL error underneath; and changed
    ///      after the upload started
    ///
    func testTheStagedFilesFailuresHaveTheTextsOfTheClientsCopy() {
        let missing = "The client's copy of the data to upload is missing."
        var inspecting = stagedMachine(size: 100)
        let unreadable = inspecting.transition(.inspectFailed(POSIXError(.EACCES)), context: context)
        var starting = presignedMachine()
        let refused = starting.transition(.taskFailed(tag(1), LiveSession.missingUploadFile), context: context)
        var running = presignedMachine()
        _ = running.transition(.taskCreated(tag(1)), context: context)
        let unsent = running.transition(.completed(tag(1), .failure(URLError(.fileDoesNotExist))), context: context)
        var copying = stagedMachine(size: 101, threshold: 100)
        _ = copying.transition(.fileInspected(attributes(size: 101)), context: context)
        XCTAssertEqual(describe(copying.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist waiting", "create"])
        _ = copying.transition(.created(key: "public/notes.txt", uploadId: "mpu-1"), context: context)
        XCTAssertEqual(describe(copying.transition(.slotGranted, context: context)), ["slice 1.1"])
        let part = TaskTag(transfer: TransferID("upload-1"), part: 1, attempt: 1)
        let changed = copying.transition(.sliceFailed(part, UploadSource.Failure.changed), context: context)

        let failures: [(UploadDataMachine, [TransferAction], String, Int?)] = [
            (inspecting, unreadable, "The client's copy of the data to upload could not be read.", Int(EACCES)),
            (starting, refused, missing, nil),
            (running, unsent, missing, NSURLErrorFileDoesNotExist),
            (copying, changed, "The client's copy of the data to upload changed after the upload started.", nil)
        ]
        for (machine, actions, description, underlying) in failures {
            guard case .finish(.failure(let error))? = actions.last else {
                XCTFail("Expected a finish for \(description): \(describe(actions))")
                continue
            }
            assertS3Error(error, ExpectedS3Error(caseName: "localFile", description: description, suggestion: "Start the upload again."))
            XCTAssertEqual((error.underlyingError as NSError?)?.code, underlying, description)
            XCTAssertEqual(machine.progress.state, .failed, description)
        }
    }

    /// An attempt after the first checks the staged file again, and a staged file that went missing or changed since
    /// its inspection fails the upload with the client's copy's texts, not those of a file of the app's.
    ///
    /// - Given: two machines uploading 100 staged bytes, whose first PUT got S3's 503 `SlowDown` at 10 s
    /// - When:
    ///    - `.due` comes at the backoff's end, and the check finds the first's file missing and the second's 50 bytes
    ///      long
    /// - Then:
    ///    - each asks to inspect the staged file again, then finishes with `.localFile` and "Start the upload again.":
    ///      the client's copy of the data to upload is missing, and changed after the upload started
    ///
    func testAStagedFileThatChangedBeforeARetryFailsWithTheTextsOfTheClientsCopy() {
        let checks: [(TransferEvent, String)] = [
            (.inspectFailed(UploadSource.Failure.missing), "The client's copy of the data to upload is missing."),
            (.fileInspected(attributes(size: 50)), "The client's copy of the data to upload changed after the upload started.")
        ]
        for (check, description) in checks {
            var machine = presignedMachine()
            XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: at(0))), ["resume task 1"])
            let slowDown = uploadFailed(503, code: "SlowDown", message: "Please reduce your request rate.")
            XCTAssertEqual(describe(machine.transition(.completed(tag(1), slowDown), context: at(10))), [], description)
            XCTAssertEqual(describe(machine.transition(.due, context: at(10.25))), ["inspect file"], description)

            let actions = machine.transition(check, context: at(10.25))

            guard case .finish(.failure(let error))? = actions.last else {
                XCTFail("Expected a finish for \(description): \(describe(actions))")
                continue
            }
            assertS3Error(error, ExpectedS3Error(caseName: "localFile", description: description, suggestion: "Start the upload again."))
            XCTAssertEqual(machine.progress.state, .failed, description)
        }
    }

    /// A multipart upload's part that fails for good has the data's texts too: when the session refuses its task, as
    /// for a copy it can't find, and when URLSession found no file to send. Each counts in the part's budget, since
    /// the next attempt copies the part again, so the fourth attempt's fails the upload.
    ///
    /// - Given: two machines uploading 101 staged bytes over a threshold of 100, as multipart upload `mpu-1`: one whose
    ///   part 1's task is being made, and one whose part 1's task runs
    /// - When:
    ///    - each attempt's task of the first is refused with the session's missing file, and each of the second's
    ///      completes with URLSession's missing file; after each of the first three, the backoff is waited out, a slot
    ///      granted and the part copied, presigned and its task made again
    /// - Then:
    ///    - each of the first three asks only to delete that attempt's copy; the fourth deletes the copy, persists a
    ///      failed record, aborts `mpu-1` and finishes with `.localFile`, "A part of the data to upload could not be
    ///      read from the transfer's staging directory." and "Start the upload again.", the second with the URL error
    ///      underneath
    ///
    func testAPartsFailuresHaveTheTextsOfTheData() throws {
        for running in [false, true] {
            var machine = partMachine(running: running)
            var time: TimeInterval = 0
            var actions: [TransferAction] = []
            for attempt in 1 ... 4 {
                let part = TaskTag(transfer: TransferID("upload-1"), part: 1, attempt: attempt)
                if attempt > 1 {
                    time = TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000
                    _ = machine.transition(.due, context: at(time))
                    XCTAssertEqual(describe(machine.transition(.slotGranted, context: at(time))), ["slice 1.\(attempt)"])
                    _ = machine.transition(.partSliced(part, URL(fileURLWithPath: "/tmp/staging/upload-1.1.\(attempt).part")), context: at(time))
                    _ = machine.transition(.presigned(part, url), context: at(time))
                    if running {
                        XCTAssertEqual(describe(machine.transition(.taskCreated(part), context: at(time))), ["resume task \(attempt)"])
                    }
                }
                actions = running
                    ? machine.transition(.completed(part, .failure(URLError(.fileDoesNotExist))), context: at(time))
                    : machine.transition(.taskFailed(part, LiveSession.missingUploadFile), context: at(time))
                if attempt < 4 {
                    XCTAssertEqual(describe(actions), ["remove upload-1.1.\(attempt).part"], "\(running)")
                }
            }

            XCTAssertEqual(describe(actions), ["remove upload-1.1.4.part", "persist failed", "abort", "finish localFile"], "\(running)")
            let error = try XCTUnwrap(finishError(actions))
            assertS3Error(error, ExpectedS3Error(
                caseName: "localFile",
                description: "A part of the data to upload could not be read from the transfer's staging directory.",
                suggestion: "Start the upload again."
            ))
            XCTAssertEqual((error.underlyingError as NSError?)?.code, running ? NSURLErrorFileDoesNotExist : nil)
        }
    }

    /// A failure the error mapper knows nothing of names the data, which the app never had as a file, when the staged
    /// file's PUT fails, or a part's last attempt does.
    ///
    /// - Given: a machine uploading 100 staged bytes whose PUT's task runs, and one uploading 101 bytes over a
    ///   threshold of 100 whose part 1's task runs
    /// - When:
    ///    - each task fails with an error that is neither S3's, URLSession's nor the SDK's
    /// - Then:
    ///    - each finishes with `.unknown`, "The client could not upload the data.", "Retry the operation.", with the
    ///      error underneath
    ///
    func testAFailureTheMapperDoesntKnowNamesTheData() {
        var single = presignedMachine()
        _ = single.transition(.taskCreated(tag(1)), context: context)
        let putFailed = single.transition(.completed(tag(1), .failure(FixtureError())), context: context)
        var multipart = partMachine(running: true)
        let partFailed = multipart.transition(.completed(partTag, .failure(FixtureError())), context: context)

        for actions in [putFailed, partFailed] {
            guard let error = finishError(actions) else {
                XCTFail("Expected a finish: \(describe(actions))")
                continue
            }
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The client could not upload the data.",
                suggestion: "Retry the operation."
            ))
            XCTAssertTrue(error.underlyingError is FixtureError, "\(error)")
        }
    }

    // MARK: - Deadlines

    /// The machine's deadline is its upload's, so the coordinator wakes it: none while the bytes are written, the stall
    /// watchdog's while the PUT sends, and a backoff's end after a failure that is retried, when `.due` starts the next
    /// attempt. Its retry deadline, which a `handleBackgroundEvents` call waits for, is only that backoff's end.
    ///
    /// - Given: a machine with a 60 s stall timeout uploading 100 bytes
    /// - When:
    ///    - it starts, its key resolves, its bytes are staged, its file is inspected and its key checked; its PUT is
    ///      presigned, and its task made and reports its first 10 bytes sent at 0 s; the task gets S3's 503 `SlowDown`
    ///      at 10 s; `.due` comes at the backoff's end
    /// - Then:
    ///    - it has no deadline until the task has sent bytes; then 50 s, the watchdog's interval less its 10 s window,
    ///      with no retry deadline; after the 503, 10.25 s, its retry deadline too; `.due` then asks to inspect the
    ///      staged file again, and leaves neither, and the unchanged file then asks to presign attempt 2
    ///
    func testTheDeadlineIsTheUploadsWatchdogsOrBackoffs() {
        var machine = makeMachine(size: 100, watchdog: StallWatchdog(timeout: 60))
        _ = machine.transition(.start, context: context)
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.resolved(key: "public/notes.txt"), context: context)
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.dataStaged(staged), context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist waiting", "presign 1"])
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])
        XCTAssertNil(machine.deadline)

        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: at(0))), ["resume task 1"])
        XCTAssertNil(machine.deadline)
        XCTAssertEqual(describe(machine.transition(.progress(tag(1), bytes: 10, total: 100), context: at(0))), [])
        XCTAssertEqual(machine.deadline, seconds(50))
        XCTAssertNil(machine.retryDeadline)
        let slowDown = uploadFailed(503, code: "SlowDown", message: "Please reduce your request rate.")
        XCTAssertEqual(describe(machine.transition(.completed(tag(1), slowDown), context: at(10))), [])
        XCTAssertEqual(machine.deadline, seconds(10.25))
        XCTAssertEqual(machine.retryDeadline, seconds(10.25))
        XCTAssertEqual(describe(machine.transition(.due, context: at(10.25))), ["inspect file"])
        XCTAssertNil(machine.deadline)
        XCTAssertNil(machine.retryDeadline)
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 100)), context: at(10.25))), ["presign 2"])
    }

    /// Staged bytes over the threshold go to a multipart upload of the staged file, whose records are `uploadData`'s.
    ///
    /// - Given: a machine with a threshold of 100 bytes uploading 101 bytes, whose key has resolved
    /// - When:
    ///    - its bytes are staged, the staged file is inspected at 101 bytes, its key is checked, S3 creates upload
    ///      `mpu-1`, and it is granted a part slot
    /// - Then:
    ///    - it asks to check the key; then to persist a waiting record and send a Create; then to persist the record
    ///      with the upload ID and the 5 MiB part size, each an `uploadData` record of the staged file; then to copy
    ///      part 1 from the staged file; it shows 0 of 101 bytes, waiting
    ///
    func testStagedBytesOverTheThresholdGoToAMultipartUploadOfThem() throws {
        var machine = writingMachine(size: 101, threshold: 100)
        _ = machine.transition(.dataStaged(staged), context: context)

        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 101)), context: context)), ["resolve key"])
        let resolved = machine.transition(.resolved(key: "public/notes.txt"), context: context)
        XCTAssertEqual(describe(resolved), ["persist waiting", "create"])
        let created = machine.transition(.created(key: "public/notes.txt", uploadId: "mpu-1"), context: context)
        XCTAssertEqual(describe(created), ["persist waiting"])
        let saved = records(resolved) + records(created)
        XCTAssertEqual(saved.map(\.kind), [.uploadData, .uploadData])
        XCTAssertEqual(saved.map(\.source), [staged, staged])
        XCTAssertEqual(saved.map(\.uploadId), [nil, "mpu-1"])
        XCTAssertEqual(saved.map(\.partSize), [5 * 1_024 * 1_024, 5 * 1_024 * 1_024])
        XCTAssertTrue(machine.wantsPartSlot)
        let granted = machine.transition(.slotGranted, context: context)

        XCTAssertEqual(describe(granted), ["slice 1.1"])
        guard case .slicePart(_, let slice)? = granted.first else {
            return XCTFail("Expected a part's copy: \(describe(granted))")
        }
        XCTAssertEqual(slice.source, staged)
        XCTAssertEqual(slice.length, 101)
        XCTAssertEqual(machine.partSlots, 1)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 101, state: .waiting))
    }

    /// A finished machine absorbs every event (T1, T2): it asks for nothing more, and its snapshot stays final.
    ///
    /// - Given: a machine cancelled while its bytes were written
    /// - When:
    ///    - it is given every kind of event
    /// - Then:
    ///    - nothing asks for anything, the snapshot stays cancelled, and it has no deadline, wants no staging and owns no
    ///      file
    ///
    func testAFinishedMachineAbsorbsEveryEvent() {
        var machine = writingMachine(size: 100)
        XCTAssertEqual(describe(machine.transition(.command(.cancel), context: context)), ["finish cancelled"])
        let final = machine.progress
        let first = tag(1)

        let events: [TransferEvent] = [
            .start,
            .command(.pause),
            .command(.resume),
            .command(.cancel),
            .fileInspected(attributes(size: 10)),
            .inspectFailed(FixtureError()),
            .dataStaged(staged),
            .stageFailed(FixtureError()),
            .resolved(key: "public/other.txt"),
            .resolveFailed(FixtureError()),
            .presigned(first, url),
            .presignFailed(first, FixtureError()),
            .taskCreated(first),
            .taskFailed(first, FixtureError()),
            .progress(first, bytes: 90, total: 100),
            .completed(first, uploaded()),
            .taskPaused(first, resumeData: nil, eTag: nil),
            .fileRead(first, Data([1])),
            .readFailed(first, FixtureError()),
            .fileMoved(first, size: 1),
            .moveFailed(first, FixtureError()),
            .created(key: "public/notes.txt", uploadId: "mpu-1"),
            .createFailed(FixtureError()),
            .slotGranted,
            .partSliced(first, staged),
            .sliceFailed(first, FixtureError()),
            .uploadCompleted(eTag: "\"etag-1\"", versionID: nil),
            .completeFailed(FixtureError()),
            .objectHeaded(MultipartFixture.object(parts: 1, size: 100)),
            .headFailed(FixtureError()),
            .due
        ]
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: context)), [], "\(event)")
        }

        XCTAssertEqual(final.state, .cancelled)
        XCTAssertEqual(machine.progress, final)
        XCTAssertNil(machine.deadline)
        XCTAssertFalse(machine.wantsStaging)
        XCTAssertNil(machine.ownedFile)
    }

    // MARK: - Helpers

    /// A machine uploading `size` bytes to `path`, `public/notes.txt` by default, as `text/plain`, with 5 MiB parts.
    private func makeMachine(
        size: Int,
        path: S3Path = .fromString("public/notes.txt"),
        threshold: Int64 = 5 * 1_024 * 1_024,
        watchdog: StallWatchdog? = nil
    ) -> UploadDataMachine {
        UploadDataMachine(
            id: TransferID("upload-1"),
            path: path,
            data: objectBytes(size),
            request: UploadMachine.Request(
                target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
                contentType: "text/plain",
                metadata: [:],
                accelerate: false,
                serverSideEncryption: nil
            ),
            multipartUploadThreshold: threshold,
            multipartUploadPartSize: 5 * 1_024 * 1_024,
            watchdog: watchdog
        )
    }

    /// A machine whose key resolved to `public/notes.txt`, writing its `size` bytes.
    private func writingMachine(size: Int, threshold: Int64 = 5 * 1_024 * 1_024) -> UploadDataMachine {
        var machine = makeMachine(size: size, threshold: threshold)
        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), ["stage data"])
        return machine
    }

    /// A machine whose `size` bytes are staged, waiting for the staged file's inspection.
    private func stagedMachine(size: Int, threshold: Int64 = 5 * 1_024 * 1_024) -> UploadDataMachine {
        var machine = writingMachine(size: size, threshold: threshold)
        XCTAssertEqual(describe(machine.transition(.dataStaged(staged), context: context)), ["inspect file"])
        return machine
    }

    /// A machine uploading 100 staged bytes whose PUT's first task is being made.
    private func presignedMachine() -> UploadDataMachine {
        var machine = stagedMachine(size: 100)
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist waiting", "presign 1"])
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])
        return machine
    }

    /// A machine uploading 101 staged bytes over a threshold of 100, as `upload-1`'s multipart upload `mpu-1`, whose
    /// part 1's task is being made, or runs if `running`.
    private func partMachine(running: Bool) -> UploadDataMachine {
        var machine = stagedMachine(size: 101, threshold: 100)
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 101)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/notes.txt"), context: context)), ["persist waiting", "create"])
        _ = machine.transition(.created(key: "public/notes.txt", uploadId: "mpu-1"), context: context)
        XCTAssertEqual(describe(machine.transition(.slotGranted, context: context)), ["slice 1.1"])
        _ = machine.transition(.partSliced(partTag, URL(fileURLWithPath: "/tmp/staging/upload-1.1.1.part")), context: context)
        _ = machine.transition(.presigned(partTag, url), context: context)
        if running {
            XCTAssertEqual(describe(machine.transition(.taskCreated(partTag), context: context)), ["resume task 1"])
        }
        return machine
    }

    /// Part 1's first attempt.
    private var partTag: TaskTag {
        TaskTag(transfer: TransferID("upload-1"), part: 1, attempt: 1)
    }

    /// The error of the finish among `actions`, if one is there.
    private func finishError(_ actions: [TransferAction]) -> S3Error? {
        for case .finish(.failure(let error)) in actions {
            return error
        }
        return nil
    }

    private func tag(_ attempt: Int) -> TaskTag {
        TaskTag(transfer: TransferID("upload-1"), part: 0, attempt: attempt)
    }

    /// The context at `time` seconds on the clock.
    private func at(_ time: TimeInterval) -> TransferMachineContext {
        TransferMachineContext(now: seconds(time), date: context.date, retryPolicy: context.retryPolicy)
    }

    /// The records `actions` asks to persist.
    private func records(_ actions: [TransferAction]) -> [TransferRecord] {
        actions.compactMap { action in
            guard case .persist(let record) = action else {
                return nil
            }
            return record
        }
    }

    /// Each action as "stage data", "inspect file", "resolve key", "presign 1", "start task 1", "resume task 1",
    /// "persist <state>", "create", "slice 1.1" (part 1's attempt 1), "remove <file name>", "abort", "finish completed"
    /// or "finish <S3Error case>"; any other as "other <action>".
    private func describe(_ actions: [TransferAction]) -> [String] {
        actions.map { action in
            switch action {
            case .stageData:
                "stage data"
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
            case .persist(let record):
                "persist \(record.state.storedName)"
            case .createUpload:
                "create"
            case .slicePart(let tag, _):
                "slice \(tag.part).\(tag.attempt)"
            case .removeFile(let file):
                "remove \(file.lastPathComponent)"
            case .abortUpload:
                "abort"
            case .finish(.success):
                "finish completed"
            case .finish(.failure(let error)):
                "finish \(error.caseName)"
            case .cancelTask, .pauseTask, .readFile, .moveFile, .presignPart, .stopTask, .completeUpload, .persistPart,
                 .listParts, .headObject:
                "other \(action)"
            }
        }
    }
}
