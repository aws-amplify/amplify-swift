//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// How `uploadFile`'s failures map to `S3Error` and are retried, on a fake transport and a manual clock, and how its
/// stall watchdog stops an upload that makes no progress.
final class UploadFileFailureTests: XCTestCase {

    // MARK: - Errors and retries

    /// S3's error responses map to `S3Error`, at once for those a retry wouldn't change; an upload's error body comes
    /// with its completion.
    ///
    /// - Given: three uploads
    /// - When:
    ///    - their tasks complete with 403 `AccessDenied`, 404 `NoSuchBucket`, and a 400 `InvalidRequest` about Transfer
    ///      Acceleration, each with S3's error body
    /// - Then:
    ///    - each fails after its first attempt: `.accessDenied`, `.notFound` naming the bucket, and `.service` naming
    ///      acceleration, with S3's status and code
    ///
    func testErrorResponsesMapToS3ErrorsWithoutARetry() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let responses: [(Int, String, String, ExpectedS3Error)] = [
            (403, "AccessDenied", "Access Denied", ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
                suggestion: "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this "
                    + "path. S3 also answers 403 to a read of an object that does not exist when the credentials cannot "
                    + "list the bucket.",
                statusCode: 403,
                s3ErrorCode: "AccessDenied"
            )),
            (404, "NoSuchBucket", "The specified bucket does not exist", ExpectedS3Error(
                caseName: "notFound",
                description: "The bucket does not exist. S3 returned HTTP 404 NoSuchBucket.",
                suggestion: "Check the bucket's name and region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in "
                    + "the options.",
                statusCode: 404,
                s3ErrorCode: "NoSuchBucket"
            )),
            (400, "InvalidRequest", "S3 Transfer Acceleration is not configured on this bucket", ExpectedS3Error(
                caseName: "service",
                description: "S3 Transfer Acceleration is not on for this bucket. S3 returned HTTP 400 InvalidRequest.",
                suggestion: "Turn on Transfer Acceleration for the bucket, or turn off useAccelerateEndpoint.",
                statusCode: 400,
                s3ErrorCode: "InvalidRequest"
            ))
        ]

        for (status, code, message, expected) in responses {
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            await coordinator.quiesce()
            harness.transport.emit(.completed(operation.tag(), uploadFailed(status, code: code, message: message)))
            await coordinator.quiesce()
            XCTAssertEqual(harness.transport.madeTags.last, operation.tag(), "HTTP \(status) should not be retried")
            XCTAssertEqual(harness.clock.deadlines, [], "HTTP \(status) should not back off")
            await assertFails(operation, with: expected)
        }
    }

    /// S3's 503 `SlowDown` is throttling, retried after a full-jitter backoff seven times, and the eighth attempt fails
    /// the upload with the last attempt's error; each attempt sends the whole file with a URL presigned for it.
    ///
    /// - Given: an upload, on a manual clock with a jitter of one half
    /// - When:
    ///    - every attempt completes with 503 `SlowDown`, while the clock moves on to each backoff's end
    /// - Then:
    ///    - each attempt after the first waits 0.25 s, 0.5 s, 1 s, 2 s, 4 s, 8 s, then 10 s, and is presigned again,
    ///      asking the credentials provider each time; after the eighth the upload fails with `.service` naming
    ///      `SlowDown`, and a failed final snapshot
    ///
    func testAServiceErrorIsRetriedWithBackoffThenFails() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        var now: UInt64 = 0

        for (attempt, backoff) in zip(1 ... 8, [0.25, 0.5, 1, 2, 4, 8, 10, nil]) {
            harness.transport.emit(.completed(operation.tag(attempt), uploadFailed(503, code: "SlowDown", message: "Please reduce your request rate.")))
            guard let backoff else {
                break
            }
            now += seconds(backoff)
            await advance(harness, to: now, untilResumed: operation.tag(attempt + 1), on: coordinator)
        }

        await assertFails(operation, with: ExpectedS3Error(
            caseName: "service",
            description: "S3 could not complete the request. S3 returned HTTP 503 SlowDown.",
            suggestion: "This is usually temporary. Retry the operation later.",
            statusCode: 503,
            s3ErrorCode: "SlowDown"
        ))
        XCTAssertEqual(harness.transport.madeTags, (1 ... 8).map { operation.tag($0) })
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.upload?.file), Array(repeating: local, count: 8))
        XCTAssertEqual(credentials.calls, 8)
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
    }

    /// A network failure is retried, and a later attempt that succeeds completes the upload.
    ///
    /// - Given: an upload on a manual clock with a jitter of one half
    /// - When:
    ///    - its first attempt fails without a response, as when the device is offline, and the clock moves 0.375 s on,
    ///      the first connectivity backoff, half to all of 0.5 s
    ///    - its second attempt completes with 200
    /// - Then:
    ///    - the upload succeeds with the second attempt's `ETag`
    ///
    func testANetworkFailureIsRetried() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(), .failure(URLError(.notConnectedToInternet))))
        await advance(harness, to: seconds(0.375), untilResumed: operation.tag(2), on: coordinator)
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-2\""])))
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-2\"")
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
    }

    /// An expired presigned URL is presigned again at once, and that attempt doesn't count.
    ///
    /// - Given: an upload
    /// - When:
    ///    - its first attempt gets S3's 403 `AccessDenied` "Request has expired", and its second 200
    /// - Then:
    ///    - the second attempt started without a backoff, presigned again, with the credentials provider asked again,
    ///      and the upload succeeds
    ///
    func testAnExpiredURLIsPresignedAgainAtOnce() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()

        harness.transport.emit(.completed(operation.tag(), uploadFailed(403, code: "AccessDenied", message: "Request has expired")))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [operation.tag(1), operation.tag(2)])
        XCTAssertEqual(harness.clock.deadlines, [])
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\""])))
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(harness.transport.madeRequests.compactMap(\.upload).count, 2)
        XCTAssertEqual(credentials.calls, 2)
    }

    /// An expiry whose PUT waited past its URL's 50 minutes before it ended, as one URLSession holds back can, is
    /// presigned again at once, however often, and never counts against the upload's retries.
    ///
    /// - Given: an upload of a file of 10 bytes whose credentials provider counts its calls, on a manual clock whose
    ///   date moves with it
    /// - When:
    ///    - five attempts in a row end with S3's 403 "Request has expired", each 3,001 s after its URL was presigned;
    ///      then the sixth completes with 200
    /// - Then:
    ///    - after each expiry the next attempt's task is resumed with no backoff waiting; the upload succeeds with the
    ///      sixth attempt's `ETag`, after six tasks, each presigned with the credentials provider asked
    ///
    func testAPUTThatWaitedPastItsURLIsPresignedAgainUncounted() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider()
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()

        for attempt in 1 ... 5 {
            harness.clock.advance(by: seconds(3_001))
            harness.transport.emit(.completed(operation.tag(attempt), uploadFailed(403, code: "AccessDenied", message: "Request has expired")))
            let resumed = await waitUntil { harness.transport.resumedTags.last == operation.tag(attempt + 1) }
            guard resumed, harness.clock.deadlines.isEmpty else {
                operation.cancel()
                return XCTFail("Expiry \(attempt) wasn't presigned again at once: \(harness.clock.deadlines), \(operation.state)")
            }
        }
        harness.transport.emit(.completed(operation.tag(6), uploaded(headers: ["ETag": "\"etag-6\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-6\"")
        XCTAssertEqual(harness.transport.madeTags, (1 ... 6).map { operation.tag($0) })
        XCTAssertEqual(credentials.calls, 6)
    }

    /// A file URLSession can't read while it uploads fails the upload with `.localFile`, with the texts the file's
    /// check gives the same problem, and isn't tried again.
    ///
    /// - Given: three running uploads
    /// - When:
    ///    - their tasks fail with `NSURLErrorFileDoesNotExist`, `NSURLErrorFileIsDirectory` and
    ///      `NSURLErrorNoPermissionsToReadFile`
    /// - Then:
    ///    - each value throws `.localFile` with the check's texts for a missing file, a directory and a file that
    ///      can't be read, with the URL error underneath; no other task was made
    ///
    func testAFileURLSessionCantReadFailsWithLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let cases: [(URLError.Code, ExpectedS3Error)] = [
            (.fileDoesNotExist, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            )),
            (.fileIsDirectory, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL is a directory, which can't be uploaded.",
                suggestion: "Pass the URL of a file, then start the upload again."
            )),
            (.noPermissionsToReadFile, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload could not be read.",
                suggestion: "Check that the app can read the file, and that its protection lets it be read when the upload "
                    + "runs, then start the upload again."
            ))
        ]

        for (code, expected) in cases {
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            await coordinator.quiesce()

            harness.transport.emit(.completed(operation.tag(), .failure(URLError(code))))

            await coordinator.quiesce()
            XCTAssertEqual(harness.transport.madeTags.last, operation.tag(), "\(code.rawValue) should not be retried")
            XCTAssertEqual(harness.clock.deadlines, [], "\(code.rawValue) should not back off")
            let error = await assertFails(operation, with: expected)
            XCTAssertEqual((error?.underlyingError as? URLError)?.code, code)
        }
    }

    /// A presign whose credentials provider fails fails the upload with `.credentials`, and nothing is sent.
    ///
    /// - Given: a client whose credentials provider throws
    /// - When:
    ///    - it uploads a file
    /// - Then:
    ///    - the value throws `.credentials`, with the provider's error underneath, and no task was made
    ///
    func testAFailedPresignFailsTheUploadWithCredentials() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(
            dependencies: harness.dependencies,
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))

        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)

        do {
            _ = try await operation.value
            XCTFail("Expected the presign to fail")
        } catch {
            XCTAssertEqual((error as? S3Error)?.caseName, "credentials")
            XCTAssertTrue((error as? S3Error)?.underlyingError is FixtureError, "\(error)")
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.state, .failed)
    }

    /// A presign whose credentials provider fails for a reason that may pass is retried after a backoff, counted.
    ///
    /// - Given: a client whose credentials provider throws `CredentialsError.unknown` once, then succeeds, on a manual
    ///   clock with a jitter of one half
    /// - When:
    ///    - it uploads a file of 10 bytes
    /// - Then:
    ///    - no task is made and the upload waits until 0.25 s, the first backoff; then it presigns again, its task
    ///      completes with 200, and the provider was asked twice
    ///
    func testAPresignWhoseCredentialsFailForAPassingReasonIsRetried() async throws {
        let harness = CoordinatorHarness()
        let credentials = ScriptedCredentialsProvider([CredentialsError.unknown("The refresh failed.", "Retry later.")])
        let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        guard armed else {
            operation.cancel()
            return XCTFail("The retry should wait until 0.25 s: \(harness.clock.deadlines), \(operation.state)")
        }
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.state, .waiting)

        harness.clock.advance(to: seconds(0.25))
        let resumed = await waitUntil { harness.transport.resumedTags == [operation.tag(2)] }
        XCTAssertTrue(resumed, "\(harness.transport.resumedTags)")
        harness.transport.emit(.completed(operation.tag(2), uploaded(headers: ["ETag": "\"etag-1\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        XCTAssertEqual(credentials.calls, 2)
    }

    /// A presign whose credentials provider keeps failing for a reason that may pass fails after its retries, and one
    /// whose provider says the session expired fails at once.
    ///
    /// - Given: clients whose credentials providers throw `CredentialsError.unknown`, and `.sessionExpired`, on every
    ///   call, on manual clocks with a jitter of one half
    /// - When:
    ///    - each uploads a file of 10 bytes, and the first's clock moves on to each backoff's end
    /// - Then:
    ///    - the first waits 0.25 s, 0.5 s and 1 s, and after its fourth presign fails with `.credentials`, the
    ///      provider's error underneath; the second fails so after its first presign, with no backoff; neither made a
    ///      task
    ///
    func testAPresignWhoseCredentialsKeepFailingFailsAfterItsRetriesOrAtOnce() async throws {
        let cases: [(CredentialsError, [TimeInterval])] = [
            (.unknown("The refresh failed.", "Retry later."), [0.25, 0.5, 1]),
            (.sessionExpired("The session expired.", "Sign in again."), [])
        ]
        for (failure, backoffs) in cases {
            let harness = CoordinatorHarness()
            let credentials = ScriptedCredentialsProvider(Array(repeating: failure, count: backoffs.count + 1))
            let client = try AmplifyS3Client.test(dependencies: harness.dependencies, credentialsProvider: credentials)
            let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
            let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
            var now: UInt64 = 0
            for backoff in backoffs {
                now += seconds(backoff)
                let armed = await waitUntil { harness.clock.deadlines == [now] }
                guard armed else {
                    XCTFail("The retry should wait until \(now): \(harness.clock.deadlines)")
                    break
                }
                harness.clock.advance(to: now)
            }

            let error = await assertFails(operation, with: ExpectedS3Error(
                caseName: "credentials",
                description: failure.errorDescription,
                suggestion: failure.recoverySuggestion
            ))
            XCTAssertTrue(error?.underlyingError is CredentialsError, "\(String(describing: error))")
            XCTAssertEqual(credentials.calls, backoffs.count + 1)
            XCTAssertEqual(harness.transport.madeTags, [])
            XCTAssertEqual(harness.clock.deadlines, [])
        }
    }

    // MARK: - The file, before each later attempt

    /// A file that changed after its upload started fails the upload before an attempt after the first sends it, with
    /// `.localFile`, whether that attempt follows a resume, a retry's backoff or an expired URL, and so does another
    /// file put in its place with the same size and modification date.
    ///
    /// - Given: four uploads of files of 1,000 bytes, on a manual clock with a jitter of one half
    /// - When:
    ///    - the first is paused, its file rewritten with 4,000 bytes, and resumed; the second's PUT gets a 503, and its
    ///      file is cut to 500 bytes before the backoff ends; the third's file gets a modification date a second later,
    ///      and then its PUT gets S3's 403 "Request has expired"; the fourth's file is replaced by one of 1,000 bytes
    ///      made beside it with its modification date, and then its PUT gets the same 403
    /// - Then:
    ///    - each value throws `.localFile` saying the file changed after the upload started, and each ends failed; no
    ///      task was made after each upload's first
    ///
    func testAFileChangedBeforeAResumeOrARetryFailsWithLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let locals = try LocalFiles(for: self)
        let changed = ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload changed after the upload started.",
            suggestion: "Start the upload again once nothing is writing to the file."
        )

        let rewritten = try locals.file("rewritten.jpg", holding: objectBytes(1_000))
        let resumed = client.uploadFile(path: .fromString("public/rewritten.jpg"), local: rewritten)
        await coordinator.quiesce()
        resumed.pause()
        await coordinator.quiesce()
        try objectBytes(4_000).write(to: rewritten)
        resumed.resume()
        await assertFails(resumed, with: changed)

        let truncated = try locals.file("truncated.jpg", holding: objectBytes(1_000))
        let retried = client.uploadFile(path: .fromString("public/truncated.jpg"), local: truncated)
        await coordinator.quiesce()
        harness.transport.emit(.completed(retried.tag(), uploaded(503)))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed, "The backoff should end at 0.25 s: \(harness.clock.deadlines)")
        let handle = try FileHandle(forWritingTo: truncated)
        try handle.truncate(atOffset: 500)
        try handle.close()
        harness.clock.advance(to: seconds(0.25))
        await assertFails(retried, with: changed)

        let touched = try locals.file("touched.jpg", holding: objectBytes(1_000))
        let represigned = client.uploadFile(path: .fromString("public/touched.jpg"), local: touched)
        await coordinator.quiesce()
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: touched.path)[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(1)], ofItemAtPath: touched.path)
        harness.transport.emit(.completed(represigned.tag(), uploadFailed(403, code: "AccessDenied", message: "Request has expired")))
        await assertFails(represigned, with: changed)

        let original = try locals.file("replaced.jpg", holding: objectBytes(1_000))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.path)
        let replaced = client.uploadFile(path: .fromString("public/replaced.jpg"), local: original)
        await coordinator.quiesce()
        let replacement = try locals.file("replaced.jpg.new", holding: objectBytes(1_000))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: replacement.path)
        XCTAssertEqual(rename(replacement.path, original.path), 0, "\(errno)")
        harness.transport.emit(.completed(replaced.tag(), uploadFailed(403, code: "AccessDenied", message: "Request has expired")))
        await assertFails(replaced, with: changed)

        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [resumed.tag(), retried.tag(), represigned.tag(), replaced.tag()])
    }

    /// A file that is a directory before a resume, or that the app can no longer open before a retry, fails the upload
    /// with `.localFile` and the inspection's texts, before any task is made for it.
    ///
    /// - Given: two uploads of files of 1,000 bytes, on a manual clock with a jitter of one half
    /// - When:
    ///    - the first is paused, its file replaced by a directory, and resumed; the second's PUT gets a 503, and its
    ///      file is set to mode 000 before the backoff ends
    /// - Then:
    ///    - the first throws `.localFile` with the directory's texts, and the second with "The file to upload could
    ///      not be read." and POSIX's `EACCES` underneath; each ends failed, and no task was made after each one's
    ///      first. The second is skipped where the mode doesn't keep the file closed, as for the superuser
    ///
    func testAFileThatCantBeReadBeforeARetryOrAResumeFailsWithLocalFile() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        let locals = try LocalFiles(for: self)

        let replaced = try locals.file("replaced.jpg", holding: objectBytes(1_000))
        let resumed = client.uploadFile(path: .fromString("public/replaced.jpg"), local: replaced)
        await coordinator.quiesce()
        resumed.pause()
        await coordinator.quiesce()
        try FileManager.default.removeItem(at: replaced)
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: false)
        resumed.resume()
        await assertFails(resumed, with: ExpectedS3Error(
            caseName: "localFile",
            description: "The local URL is a directory, which can't be uploaded.",
            suggestion: "Pass the URL of a file, then start the upload again."
        ))
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [resumed.tag()])

        let locked = try locals.file("locked.jpg", holding: objectBytes(1_000))
        let retried = client.uploadFile(path: .fromString("public/locked.jpg"), local: locked)
        await coordinator.quiesce()
        harness.transport.emit(.completed(retried.tag(), uploaded(503)))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(armed, "The backoff should end at 0.25 s: \(harness.clock.deadlines)")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
        }
        defer { retried.cancel() }
        try XCTSkipIf(access(locked.path, R_OK) == 0, "The file can still be read, as by the superuser.")
        harness.clock.advance(to: seconds(0.25))
        let error = await assertFails(retried, with: ExpectedS3Error(
            caseName: "localFile",
            description: "The file to upload could not be read.",
            suggestion: "Check that the app can read the file, and that its protection lets it be read when the upload "
                + "runs, then start the upload again."
        ))
        XCTAssertEqual((error?.underlyingError as? POSIXError)?.code, .EACCES, "\(String(describing: error))")
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags, [resumed.tag(), retried.tag()])
    }

    // MARK: - The stall watchdog

    /// An upload whose PUT has started sending and then sends no bytes for its stall timeout fails with `.transfer`,
    /// reason `.stall`; its task is cancelled, and its terminal record has the error.
    ///
    /// - Given: a client with a 60 s stall timeout and a store that records its writes, and an upload whose task runs
    ///   from 0 s
    /// - When:
    ///    - the task reports its first bytes sent at 0 s; the clock reaches 50 s, where the watchdog's window opens,
    ///      then 60 s
    /// - Then:
    ///    - no wake is armed until the first report; the value throws `.transfer` naming 60 seconds, with reason
    ///      `.stall`; the final snapshot is failed; the task was cancelled; the store saved the first record, then the
    ///      failed one with the error, then deleted it
    ///
    func testAStallFailsTheUploadWithReasonStall() async throws {
        let store = RecordingTransferStore()
        let harness = CoordinatorHarness { _, _ in store }
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 60), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
        harness.transport.emit(.progress(operation.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))

        harness.clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)
        XCTAssertEqual(operation.state, .inProgress)
        harness.clock.advance(to: seconds(60))

        let error = await assertFails(operation, with: ExpectedS3Error(
            caseName: "transfer",
            description: "The upload made no progress for 60 seconds, so it was stopped.",
            suggestion: "Check the network connection, then upload again. progressStallTimeout sets how long an upload "
                + "may go without progress while it is sending."
        ))
        XCTAssertEqual((error?.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(operation.handle.snapshot.state, .failed)
        XCTAssertEqual(harness.transport.cancelledTags, [operation.tag()])
        await coordinator.quiesce()
        let log = await store.log
        XCTAssertEqual(log, ["upsert 1 waiting", "upsert 2 failed", "delete"])
        let failed = await store.upserts.last
        XCTAssertEqual(failed?.lastError?.caseName, "transfer")
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
    }

    /// The watchdog is armed only while the PUT runs: a paused upload never stalls, and a resumed one is watched again
    /// from the new task's first progress report.
    ///
    /// - Given: a client with a 60 s stall timeout, and an upload whose task runs from 0 s and reports its first bytes
    ///   sent then
    /// - When:
    ///    - it is paused at 10 s, the clock passes 50 s and reaches 200 s, it is resumed at 200 s, its new task reports
    ///      its first bytes sent at 200 s, and the clock reaches 250 s, then 260 s
    /// - Then:
    ///    - the wake that was armed for 50 s finds nothing due, and the upload stays paused until 200 s; once resumed,
    ///      the new task is watched from its report until 250 s, the window opens until 260 s, and the upload stalls
    ///      then
    ///
    func testTheWatchdogIsDisarmedWhilePaused() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 60), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()

        harness.clock.advance(to: seconds(10))
        operation.pause()
        await coordinator.quiesce()
        harness.clock.advance(to: seconds(50))
        let ticked = await waitFor { await coordinator.tickCount == 1 }
        XCTAssertTrue(ticked)
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
        harness.clock.advance(to: seconds(200))
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .paused)

        operation.resume()
        await coordinator.quiesce()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
        XCTAssertEqual(operation.state, .inProgress)
        harness.transport.emit(.progress(operation.tag(2), bytes: 1, total: 10))
        await coordinator.quiesce()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(250))
        harness.clock.advance(to: seconds(250))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(260) }
        XCTAssertTrue(windowOpened)
        harness.clock.advance(to: seconds(260))

        let stalled = await waitUntil { operation.state == .failed }
        XCTAssertTrue(stalled, "\(operation.state)")
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Expected a stall")
        } catch {
            XCTAssertEqual(((error as? S3Error)?.underlyingError as? TransferFailure)?.reason, .stall, "\(error)")
        }
        XCTAssertEqual(harness.transport.madeTags, [operation.tag(1), operation.tag(2)])
    }

    /// An upload whose PUT has sent the whole file isn't watched while it waits for S3's response, which URLSession's
    /// request timeout bounds, so it doesn't stall.
    ///
    /// - Given: a client with a 60 s stall timeout, and an upload of a file of 10 bytes whose task runs from 0 s
    /// - When:
    ///    - the task reports its first byte sent at 0 s, and all 10 bytes at 5 s; the clock reaches 50 s, where the
    ///      wake the first report armed finds nothing due, and then 200 s; the task completes with 200
    /// - Then:
    ///    - no wake is armed after the tick, the upload is still in progress at 200 s, and it completes
    ///
    func testAnUploadWaitingForS3sResponseDoesntStall() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 60), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()

        harness.clock.advance(to: seconds(5))
        harness.transport.emit(.progress(operation.tag(), bytes: 10, total: 10))
        await coordinator.quiesce()
        harness.clock.advance(to: seconds(50))
        let ticked = await waitFor { await coordinator.tickCount == 1 }
        XCTAssertTrue(ticked)
        let wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
        harness.clock.advance(to: seconds(200))
        await coordinator.barrier()
        XCTAssertEqual(operation.state, .inProgress)

        harness.transport.emit(.completed(operation.tag(), uploaded(headers: ["ETag": "\"etag-1\""])))
        let completed = await waitUntil { operation.state == .completed }
        XCTAssertTrue(completed, "\(operation.state)")
        // A no-op once it has completed; on a regression it stops `value` waiting forever.
        operation.cancel()
        let result = try await operation.value

        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
    }

    /// A PUT that URLSession holds back, as past the session's connections per host, sends nothing, and isn't a stall:
    /// it is watched from its first progress report, and stalls only if it then sends nothing for the timeout.
    ///
    /// - Given: a client with a 30 s stall timeout, and two uploads whose tasks run from 0 s: one of 1,000 bytes that
    ///   reports progress every 10 s, and one of 10 bytes that URLSession holds back, so it reports none
    /// - When:
    ///    - the clock reaches 120 s in steps of 10 s; the held PUT then reports its first bytes sent, at 120 s, and
    ///      nothing after; the clock reaches 130 s, 140 s and 150 s
    /// - Then:
    ///    - the held upload is in progress at every step up to 140 s; at 150 s, 30 s after its first report, it fails
    ///      with `.transfer` naming 30 seconds, with reason `.stall`, and its task is cancelled; the other upload is
    ///      still in progress
    ///
    func testAPUTURLSessionHoldsBackDoesntStall() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 30), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let files = try LocalFiles(for: self)
        let sending = try client.uploadFile(path: .fromString("public/sending.jpg"), local: files.file("sending.jpg", holding: objectBytes(1_000)))
        let held = try client.uploadFile(path: .fromString("public/held.jpg"), local: files.file("held.jpg", holding: objectBytes(10)))
        await coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.resumedTags), [sending.tag(), held.tag()])

        for second in stride(from: 10.0, through: 140.0, by: 10.0) {
            await advance(harness, to: seconds(second), on: coordinator)
            guard held.state == .inProgress else {
                XCTFail("The held upload should be in progress at \(second) s, not \(held.state)")
                break
            }
            harness.transport.emit(.progress(sending.tag(), bytes: Int64(second), total: 1_000))
            if second == 120 {
                // URLSession starts the held PUT.
                harness.transport.emit(.progress(held.tag(), bytes: 4, total: 10))
            }
            await coordinator.quiesce()
        }
        harness.clock.advance(to: seconds(150))

        let error = await assertFails(held, with: ExpectedS3Error(
            caseName: "transfer",
            description: "The upload made no progress for 30 seconds, so it was stopped.",
            suggestion: "Check the network connection, then upload again. progressStallTimeout sets how long an upload "
                + "may go without progress while it is sending."
        ))
        XCTAssertEqual((error?.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(harness.transport.cancelledTags, [held.tag()])
        XCTAssertEqual(sending.state, .inProgress)
        sending.cancel()
    }

    /// Progress in an open observation window can move the upload's deadline earlier, and the wake follows it: with a
    /// 15 s timeout the window opens 5 s after the task's first progress report, and progress then waits only 5 s
    /// before the next.
    ///
    /// - Given: a client with a 15 s stall timeout, and an upload whose task runs from 0 s and reports its first bytes
    ///   sent then
    /// - When:
    ///    - the clock reaches 5 s, where the window opens until 15 s; the task reports progress at 6 s; the clock
    ///      reaches 11 s, then 21 s
    /// - Then:
    ///    - the wake is armed for 5 s, 15 s, 11 s, then 21 s, and the upload stalls at 21 s, 15 s after its progress,
    ///      with `.transfer` naming 15 seconds and reason `.stall`
    ///
    func testProgressInAnOpenWindowMovesTheWakeEarlier() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 15), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let operation = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        await coordinator.quiesce()
        harness.transport.emit(.progress(operation.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(5))

        harness.clock.advance(to: seconds(5))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(15) }
        XCTAssertTrue(windowOpened)
        harness.clock.advance(to: seconds(6))
        harness.transport.emit(.progress(operation.tag(), bytes: 4, total: 10))
        await coordinator.quiesce()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(11))
        harness.clock.advance(to: seconds(11))
        let reopened = await waitFor { await coordinator.wakeDeadline == seconds(21) }
        XCTAssertTrue(reopened)
        XCTAssertEqual(operation.state, .inProgress)
        harness.clock.advance(to: seconds(21))
        let stalled = await waitUntil { operation.state == .failed }
        XCTAssertTrue(stalled, "\(operation.state)")
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        operation.cancel()

        do {
            _ = try await operation.value
            XCTFail("Expected a stall")
        } catch {
            XCTAssertEqual((error as? S3Error)?.errorDescription, "The upload made no progress for 15 seconds, so it was stopped.")
            XCTAssertEqual(((error as? S3Error)?.underlyingError as? TransferFailure)?.reason, .stall, "\(error)")
        }
    }

    /// The upload's own stall timeout wins over the client's, and `.disabled` turns the watchdog off.
    ///
    /// - Given: a client with a 60 s stall timeout
    /// - When:
    ///    - it uploads with a stall timeout of 20 s, whose task reports its first bytes sent at 0 s, and the clock
    ///      reaches 10 s, then 20 s; it uploads another file with the stall timeout `.disabled`, whose task reports its
    ///      first bytes sent too
    /// - Then:
    ///    - the first upload stalls at 20 s, its error naming 20 seconds; the second's sending task arms no wake
    ///
    func testTheUploadsStallTimeoutWinsOverTheClients() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 60), dependencies: harness.dependencies)
        let coordinator = client.coordinator()
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let short = client.uploadFile(path: .fromString("public/short.jpg"), local: local, options: S3UploadFileOptions(progressStallTimeout: .seconds(20)))
        await coordinator.quiesce()
        harness.transport.emit(.progress(short.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()

        harness.clock.advance(to: seconds(10))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(20) }
        XCTAssertTrue(windowOpened)
        harness.clock.advance(to: seconds(20))
        let stalled = await waitUntil { short.state == .failed }
        XCTAssertTrue(stalled, "\(short.state)")
        // A no-op once it has failed; on a regression it stops `value` waiting forever.
        short.cancel()
        do {
            _ = try await short.value
            XCTFail("Expected a stall")
        } catch {
            XCTAssertEqual((error as? S3Error)?.errorDescription, "The upload made no progress for 20 seconds, so it was stopped.")
        }

        let unwatched = client.uploadFile(path: .fromString("public/unwatched.jpg"), local: local, options: S3UploadFileOptions(progressStallTimeout: .disabled))
        await coordinator.quiesce()
        harness.transport.emit(.progress(unwatched.tag(), bytes: 1, total: 10))
        await coordinator.quiesce()
        XCTAssertEqual(unwatched.state, .inProgress)
        let wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
    }

    /// An upload's stall timeout of `.seconds(_:)` that isn't finite and greater than 0 fails its operation before it
    /// returns, with `.validation` and the upload's suggestion, and before a coordinator or a task is made.
    ///
    /// - Given: a client with a 60 s stall timeout, and a local file of 10 bytes
    /// - When:
    ///    - it uploads the file with a stall timeout of `.seconds(0)`, and again with `.seconds(.nan)`
    /// - Then:
    ///    - each operation had failed when it returned, with `.validation` naming the timeout and the upload's
    ///      suggestion; the registry has no coordinator, and no task was made
    ///
    func testAnUploadsStallTimeoutThatIsNotValidFailsBeforeItReturns() async throws {
        let harness = CoordinatorHarness()
        let client = try AmplifyS3Client.test(options: .uploads(stallTimeout: 60), dependencies: harness.dependencies)
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(10))
        let suggestion = "Pass .seconds(_:) with a positive number of seconds, .disabled to turn the stall timeout off "
            + "for this upload, or nil to use the client's."

        for (timeout, text) in [(S3StallTimeout.seconds(0), "0.0"), (.seconds(.nan), "nan")] {
            let operation = client.uploadFile(
                path: .fromString("public/photo.jpg"),
                local: local,
                options: S3UploadFileOptions(progressStallTimeout: timeout)
            )
            XCTAssertEqual(operation.state, .failed, text)
            // A no-op once it has failed; on a regression it stops `value` waiting forever.
            operation.cancel()
            do {
                _ = try await operation.value
                XCTFail("Expected a stall timeout of \(text) to fail the upload")
            } catch {
                assertValidation(
                    error,
                    "progressStallTimeout is \(text) seconds; it must be finite and greater than 0.",
                    suggestion: suggestion
                )
            }
        }
        XCTAssertEqual(harness.registry.coordinatorCount, 0)
        XCTAssertEqual(harness.transport.madeTags, [])
    }

    // MARK: - Helpers

    /// Fails unless `operation` fails with `expected`, and returns its error; it is cancelled before its value is
    /// awaited, which a failed operation ignores, so a regression that keeps it running fails the test instead of
    /// hanging it.
    @discardableResult
    private func assertFails(
        _ operation: S3Operation<S3UploadResult>,
        with expected: ExpectedS3Error,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> S3Error? {
        let failed = await waitUntil { operation.state == .failed }
        XCTAssertTrue(failed, "The upload should have failed: \(operation.state)", file: file, line: line)
        operation.cancel()
        do {
            let result = try await operation.value
            XCTFail("Expected the upload to fail, not to upload \(result.item.path)", file: file, line: line)
            return nil
        } catch {
            assertS3Error(error, expected, file: file, line: line)
            return error as? S3Error
        }
    }

    /// Moves the clock to `deadline` once the wake task sleeps until it, then waits for `tag`'s task to be resumed.
    private func advance(
        _ harness: CoordinatorHarness,
        to deadline: UInt64,
        untilResumed tag: TaskTag,
        on coordinator: TransferCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let armed = await waitUntil { harness.clock.deadlines == [deadline] }
        XCTAssertTrue(armed, "The wake should sleep until \(deadline): \(harness.clock.deadlines)", file: file, line: line)
        harness.clock.advance(to: deadline)
        let retried = await waitUntil { harness.transport.resumedTags.contains(tag) }
        XCTAssertTrue(retried, "Attempt \(tag.attempt) should start", file: file, line: line)
        await coordinator.quiesce()
    }

    /// Moves the clock to `time`, then waits until the coordinator has applied the tick of any wake due by then, so the
    /// next move can't make that tick late.
    private func advance(
        _ harness: CoordinatorHarness,
        to time: UInt64,
        on coordinator: TransferCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        harness.clock.advance(to: time)
        let ticked = await waitFor { await coordinator.wakeDeadline.map { $0 > time } ?? true }
        XCTAssertTrue(ticked, "The wake due by \(time) should have ticked", file: file, line: line)
    }
}
