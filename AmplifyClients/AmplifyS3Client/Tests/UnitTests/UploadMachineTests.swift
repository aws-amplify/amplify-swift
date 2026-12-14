//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The single-part upload machine on its own, given events in orders a coordinator test can't fix, and its route to a
/// multipart upload.
final class UploadMachineTests: XCTestCase {
    private let context = TransferMachineContext(
        now: 0,
        date: Date(timeIntervalSinceReferenceDate: 0),
        retryPolicy: RetryPolicy(random: { 0.5 })
    )
    private let url = URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/public/photo.jpg")!
    private let local = URL(fileURLWithPath: "/tmp/photo.jpg")

    // MARK: - Before the first attempt

    /// An upload checks its local file, then resolves its key, then saves its first record and presigns a PUT with its
    /// metadata, whose task sends the file with the content type.
    ///
    /// - Given: a machine uploading `/tmp/photo.jpg` as `image/jpeg` with the metadata `camera: X100`, accelerated
    /// - When:
    ///    - it starts, its file is inspected, its key resolves, its URL is presigned and its task is made
    /// - Then:
    ///    - it asks to inspect the file, to resolve the key, to persist a waiting record and presign a PUT of the key
    ///      with the metadata and acceleration, to start a PUT task of the file with `Content-Type: image/jpeg` and the
    ///      responsive-data service type, and to resume it; it shows 0 of the file's 100 bytes once the file is
    ///      inspected
    ///
    func testAnUploadChecksItsFileThenResolvesItsKeyThenPresigns() throws {
        var machine = makeMachine(metadata: ["camera": "X100"], accelerate: true)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .waiting))

        let start = machine.transition(.start, context: context)
        XCTAssertEqual(describe(start), ["inspect file"])
        guard case .inspectFile(let inspected)? = start.first else {
            return XCTFail("Expected an inspection: \(describe(start))")
        }
        XCTAssertEqual(inspected, local)
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 100, state: .waiting))
        let resolved = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        XCTAssertEqual(describe(resolved), ["persist waiting", "presign 1"])
        guard case .presign(_, let presign)? = resolved.last else {
            return XCTFail("Expected a presign: \(describe(resolved))")
        }
        XCTAssertEqual(presign, PresignRequest(
            method: .put,
            key: "public/photo.jpg",
            target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            accelerate: true,
            metadata: ["camera": "X100"]
        ))
        let presigned = machine.transition(.presigned(tag(1), url), context: context)

        XCTAssertEqual(describe(presigned), ["start task 1"])
        guard case .startTask(_, .upload(let request, let file))? = presigned.first else {
            return XCTFail("Expected an upload task: \(describe(presigned))")
        }
        XCTAssertEqual(file, local)
        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(request.networkServiceType, .responsiveData)
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: context)), ["resume task 1"])
        XCTAssertEqual(machine.progress.state, .inProgress)
    }

    /// A file of exactly the threshold's size is uploaded with one PUT, as is an empty one with a threshold of 0.
    ///
    /// - Given: a machine with a threshold of 100 bytes, and one with a threshold of 0
    /// - When:
    ///    - the first's file is inspected at 100 bytes, and the second's at 0
    /// - Then:
    ///    - each asks to resolve its key, on its way to a PUT
    ///
    func testAFileOfTheThresholdsSizeIsOnePut() {
        for (threshold, size) in [(Int64(100), Int64(100)), (0, 0)] {
            var machine = makeMachine(threshold: threshold)
            _ = machine.transition(.start, context: context)

            let actions = machine.transition(.fileInspected(attributes(size: size)), context: context)

            XCTAssertEqual(describe(actions), ["resolve key"], "threshold \(threshold)")
        }
    }

    // MARK: - The multipart route

    /// A file over the threshold goes to a multipart upload, which gets every event from then on: it resolves the key,
    /// then sends CreateMultipartUpload, then wants part slots.
    ///
    /// - Given: a machine with a threshold of 100 bytes, uploading as `image/jpeg` with the metadata `camera: X100`
    /// - When:
    ///    - its file is inspected at 101 bytes, its key resolves, and S3 creates upload `mpu-1`
    /// - Then:
    ///    - it asks to resolve the key; then to persist a waiting record and send a Create of the key with the content
    ///      type and the metadata; then to persist the record again, with the upload ID and the part size, and it
    ///      wants a part slot, which starts part 1's copy; it shows 0 of 101 bytes, waiting
    ///
    func testAFileOverTheThresholdGoesToAMultipartUpload() throws {
        var machine = makeMachine(threshold: 100, metadata: ["camera": "X100"])
        _ = machine.transition(.start, context: context)

        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 101)), context: context)), ["resolve key"])
        let resolved = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        XCTAssertEqual(describe(resolved), ["persist waiting", "create"])
        guard case .createUpload(let create)? = resolved.last else {
            return XCTFail("Expected a Create: \(describe(resolved))")
        }
        XCTAssertEqual(create, MultipartUploadMachine.CreateRequest(
            key: "public/photo.jpg",
            target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
            contentType: "image/jpeg",
            metadata: ["camera": "X100"],
            serverSideEncryption: nil
        ))
        XCTAssertFalse(machine.wantsPartSlot)
        let created = machine.transition(.created(key: "public/photo.jpg", uploadId: "mpu-1"), context: context)
        XCTAssertEqual(describe(created), ["persist waiting"])
        let record = try XCTUnwrap(records(created).first)
        XCTAssertEqual(record.uploadId, "mpu-1")
        XCTAssertEqual(record.partSize, 5 * 1_024 * 1_024)
        XCTAssertTrue(machine.wantsPartSlot)
        XCTAssertEqual(describe(machine.transition(.slotGranted, context: context)), ["slice 1.1"])
        XCTAssertEqual(machine.partSlots, 1)

        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 0, totalBytes: 101, state: .waiting))
    }

    /// An upload with server-side encryption is a multipart upload whatever its size: one part of up to 5 GiB at or
    /// below the threshold, D19's one-part route, and the configured part size above it.
    ///
    /// - Given: machines with a threshold of 5 MiB and a part size of 5 MiB, uploading with `.aes256`
    /// - When:
    ///    - their files are inspected at 10 bytes, at no bytes, at 5 MiB, and at 12 MiB
    /// - Then:
    ///    - each goes to a multipart upload: the first three as one part of a 5 GiB plan, the last as three parts of
    ///      5 MiB; each Create carries `AES256`
    ///
    func testAnUploadWithEncryptionIsAMultipartUpload() throws {
        let mebibyte: Int64 = 1_024 * 1_024
        let cases: [(Int64, Int64, Int)] = [
            (10, 5 * 1_024 * mebibyte, 1),
            (0, 5 * 1_024 * mebibyte, 1),
            (5 * mebibyte, 5 * 1_024 * mebibyte, 1),
            (12 * mebibyte, 5 * mebibyte, 3)
        ]
        for (size, partSize, count) in cases {
            var machine = makeMachine(encryption: .aes256)
            _ = machine.transition(.start, context: context)
            _ = machine.transition(.fileInspected(attributes(size: size)), context: context)

            let resolved = machine.transition(.resolved(key: "public/photo.jpg"), context: context)

            XCTAssertEqual(machine.multipart?.plan?.partSize, partSize, "\(size) bytes")
            XCTAssertEqual(machine.multipart?.plan?.count, count, "\(size) bytes")
            guard case .createUpload(let create)? = resolved.last else {
                return XCTFail("Expected a Create: \(describe(resolved))")
            }
            XCTAssertEqual(create.serverSideEncryption, .aes256)
        }
    }

    /// A pause while the file is inspected carries over to the multipart upload: it saves the record paused once the
    /// key is known, and sends the Create only after a resume.
    ///
    /// - Given: a machine with a threshold of 100 bytes, paused while its file is inspected
    /// - When:
    ///    - its file is inspected at 101 bytes, its key resolves, and it is resumed
    /// - Then:
    ///    - it shows paused; the key's resolution asks only to persist a paused record; the resume asks to persist a
    ///      waiting one and to send the Create
    ///
    func testAPauseWhileTheFileIsInspectedCarriesOverToTheMultipartUpload() {
        var machine = makeMachine(threshold: 100)
        _ = machine.transition(.start, context: context)
        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), [])

        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 101)), context: context)), ["resolve key"])
        XCTAssertEqual(machine.progress.state, .paused)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist paused"])

        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "create"])
    }

    /// A multipart upload sends its metadata and content type as headers of its Create, so a metadata name or a content
    /// type a header can't carry fails it with `.validation` once the file is inspected, before its key resolves. One
    /// PUT, which sends the metadata as query items, goes on.
    ///
    /// - Given: machines with a threshold of 100 bytes and the metadata name `café`, the metadata name `my key`, or the
    ///   content type `text/plain; name=résumé`
    /// - When:
    ///    - each one's file is inspected at 101 bytes, and at 10 bytes with `.aes256`; and one with the metadata name
    ///      `café` has its file inspected at 10 bytes, without encryption
    /// - Then:
    ///    - each multipart upload finishes with `.validation`, which names the character, U+00E9 or U+0020, and asks for
    ///      nothing else; the one-PUT upload resolves its key
    ///
    func testAMultipartUploadFailsForANameOrContentTypeItsHeadersCantCarry() {
        let cases: [([String: String], String, String)] = [
            (["café": "Paris"], "image/jpeg", "U+00E9"),
            (["my key": "x"], "image/jpeg", "U+0020"),
            (["camera": "X100"], "text/plain; name=résumé", "U+00E9")
        ]
        let routes: [(Int64, S3ServerSideEncryption?)] = [(101, nil), (10, .aes256)]
        for (metadata, contentType, codePoint) in cases {
            for (size, encryption) in routes {
                var machine = makeMachine(threshold: 100, metadata: metadata, contentType: contentType, encryption: encryption)
                _ = machine.transition(.start, context: context)

                let actions = machine.transition(.fileInspected(attributes(size: size)), context: context)

                XCTAssertEqual(describe(actions), ["finish validation"], "\(metadata), \(contentType), \(size) bytes")
                guard case .finish(.failure(let error))? = actions.last else {
                    continue
                }
                XCTAssertTrue(error.errorDescription.contains(codePoint), error.errorDescription)
                XCTAssertEqual(machine.progress.state, .failed)
            }
        }
        var single = makeMachine(threshold: 100, metadata: ["café": "Paris"])
        _ = single.transition(.start, context: context)
        XCTAssertEqual(describe(single.transition(.fileInspected(attributes(size: 10)), context: context)), ["resolve key"])
    }

    /// The coordinator asks before each step of a part's copy whether it is still wanted: only the copy of the part's
    /// current attempt is, while it is copied and through a pause, which lets it finish, and not once a cancel drops it.
    ///
    /// - Given: a multipart upload of a file of 101 bytes, with a threshold of 100, whose part 1's first attempt is
    ///   being copied
    /// - When:
    ///    - it is asked about that attempt's copy, another attempt's and another part's; then it is paused; then it is
    ///      cancelled
    /// - Then:
    ///    - only part 1's first attempt's copy is wanted, and still once paused; once cancelled, none is
    ///
    func testOnlyTheCopyOfAPartsCurrentAttemptIsWanted() {
        var machine = makeMachine(threshold: 100)
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 101)), context: context)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        _ = machine.transition(.created(key: "public/photo.jpg", uploadId: "mpu-1"), context: context)
        XCTAssertEqual(describe(machine.transition(.slotGranted, context: context)), ["slice 1.1"])
        let copying = TaskTag(transfer: TransferID("upload-1"), part: 1, attempt: 1)

        XCTAssertTrue(machine.wantsCopy(for: copying))
        XCTAssertFalse(machine.wantsCopy(for: TaskTag(transfer: TransferID("upload-1"), part: 1, attempt: 2)))
        XCTAssertFalse(machine.wantsCopy(for: TaskTag(transfer: TransferID("upload-1"), part: 2, attempt: 1)))
        _ = machine.transition(.command(.pause), context: context)
        XCTAssertTrue(machine.wantsCopy(for: copying))
        _ = machine.transition(.command(.cancel), context: context)
        XCTAssertFalse(machine.wantsCopy(for: copying))
    }

    /// A file that fails its checks fails the upload with `.localFile`, before its key resolves, and saves nothing.
    ///
    /// - Given: a machine that has asked to inspect its file
    /// - When:
    ///    - the inspection fails with `.directory`
    /// - Then:
    ///    - it finishes with `.localFile`, asking to persist nothing, and shows failed
    ///
    func testAFileThatFailsItsChecksFailsTheUpload() {
        var machine = makeMachine()
        _ = machine.transition(.start, context: context)

        let actions = machine.transition(.inspectFailed(UploadSource.Failure.directory), context: context)

        XCTAssertEqual(describe(actions), ["finish localFile"])
        XCTAssertEqual(machine.progress.state, .failed)
    }

    /// A local URL that can't name a file fails the upload as it starts, before its file is inspected.
    ///
    /// - Given: a machine whose local URL is an `https` URL
    /// - When:
    ///    - it starts
    /// - Then:
    ///    - it finishes with `.validation` at once, asking for nothing else
    ///
    func testAnInvalidLocalURLFailsAsItStarts() throws {
        var machine = makeMachine(local: try XCTUnwrap(URL(string: "https://example.com/photo.jpg")))

        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["finish validation"])
    }

    /// A pause while the file is inspected, or while the key resolves, is saved once the key is known, as paused, and
    /// nothing is presigned until a resume.
    ///
    /// - Given: a machine whose file is being inspected, and one whose key is resolving
    /// - When:
    ///    - each is paused; the first's file is inspected; each one's key resolves, and then each is resumed
    /// - Then:
    ///    - each shows paused throughout; the inspection asks to resolve the key; each key asks only to persist a
    ///      paused record; each resume asks to persist a waiting one and presign attempt 1
    ///
    func testAPauseBeforeTheKeyIsKnownIsSavedWithIt() {
        var inspecting = makeMachine()
        _ = inspecting.transition(.start, context: context)
        var resolving = makeMachine()
        _ = resolving.transition(.start, context: context)
        XCTAssertEqual(describe(resolving.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])

        XCTAssertEqual(describe(inspecting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(inspecting.progress.state, .paused)
        XCTAssertEqual(describe(inspecting.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(resolving.transition(.command(.pause), context: context)), [])

        for (name, machine) in [("inspecting", inspecting), ("resolving", resolving)] {
            var machine = machine
            XCTAssertEqual(machine.progress.state, .paused, name)
            XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist paused"], name)
            XCTAssertEqual(machine.progress.state, .paused, name)
            XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 1"], name)
        }
    }

    /// A pause and a resume before the key is known, while the file is inspected or while the key resolves, leave the
    /// upload to start once the key is known.
    ///
    /// - Given: a machine whose file is being inspected, and one whose key is resolving
    /// - When:
    ///    - each is paused and resumed; the first's file is inspected; each one's key resolves
    /// - Then:
    ///    - the pause and the resume ask for nothing, and each shows waiting; the inspection asks to resolve the key;
    ///      each key asks to persist a waiting record and presign attempt 1
    ///
    func testAPauseAndAResumeBeforeTheKeyIsKnownLetItStart() {
        var inspecting = makeMachine()
        _ = inspecting.transition(.start, context: context)
        XCTAssertEqual(describe(inspecting.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(describe(inspecting.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(inspecting.progress.state, .waiting)
        XCTAssertEqual(describe(inspecting.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(inspecting.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist waiting", "presign 1"])

        var resolving = makeMachine()
        _ = resolving.transition(.start, context: context)
        _ = resolving.transition(.fileInspected(attributes(size: 100)), context: context)
        XCTAssertEqual(describe(resolving.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(describe(resolving.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(resolving.progress.state, .waiting)
        XCTAssertEqual(describe(resolving.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist waiting", "presign 1"])
    }

    /// A key that fails to resolve fails the upload with the resolver's error, and nothing is saved.
    ///
    /// - Given: a machine whose key is resolving
    /// - When:
    ///    - the key fails to resolve with `.validation`, as an empty one does
    /// - Then:
    ///    - it finishes with `.validation`, asking to persist nothing, and shows failed
    ///
    func testAKeyThatFailsToResolveFailsTheUpload() {
        var machine = makeMachine()
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)

        let actions = machine.transition(.resolveFailed(S3Error.validation("The path is empty.", "Pass the object's key.")), context: context)

        XCTAssertEqual(describe(actions), ["finish validation"])
        XCTAssertEqual(machine.progress.state, .failed)
    }

    // MARK: - Pause and resume

    /// A pause of a running upload saves its paused record at once and cancels the task; a resume, once the cancel is
    /// through, saves a waiting record and presigns the next attempt, which sends the file again.
    ///
    /// - Given: a machine whose first task runs and has sent 40 bytes
    /// - When:
    ///    - it is paused, its task's pause is through, and it is resumed, and the new URL arrives
    /// - Then:
    ///    - the pause asks to persist a paused record and pause task 1; the resume asks to persist a waiting record and
    ///      presign attempt 2, whose task sends the same file; the 40 bytes stay counted
    ///
    func testAPauseCancelsTheTaskAndTheResumeStartsOver() throws {
        var machine = runningMachine()
        _ = machine.transition(.progress(tag(1), bytes: 40, total: 100), context: context)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused", "pause task 1"])
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .paused))
        XCTAssertEqual(describe(machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)), [])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 2"])
        let actions = machine.transition(.presigned(tag(2), url), context: context)

        guard case .startTask(_, .upload(_, let file))? = actions.first else {
            return XCTFail("Expected an upload task: \(describe(actions))")
        }
        XCTAssertEqual(file, local)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .waiting))
    }

    /// A resume that comes before the cancelled task's pause is through starts the next attempt once it is.
    ///
    /// - Given: a machine whose first task runs
    /// - When:
    ///    - it is paused, resumed, and then told its task's pause is through
    /// - Then:
    ///    - the resume asks for nothing and shows waiting; the pause's end asks to persist a waiting record and
    ///      presign attempt 2
    ///
    func testAResumeBeforeThePauseIsThroughStartsOnceItIs() {
        var machine = runningMachine()
        _ = machine.transition(.command(.pause), context: context)

        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(machine.progress.state, .waiting)

        let actions = machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)
        XCTAssertEqual(describe(actions), ["persist waiting", "presign 2"])
    }

    /// A paused task's own 2xx completion, which comes when it finished before the pause could cancel it, completes
    /// the upload (T7), whether the pause is through or not; another status doesn't.
    ///
    /// - Given: a machine paused while its task ran, and one whose pause is through
    /// - When:
    ///    - the first's task completes with 200; the second's with 503, then with 200
    /// - Then:
    ///    - the first finishes completed after saving its record; the second ignores the 503, then finishes completed
    ///
    func testAPausedTasksOwn2xxCompletesTheUpload() {
        var pausing = runningMachine()
        _ = pausing.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(pausing.transition(.completed(tag(1), uploaded()), context: context)), ["persist completed", "finish completed"])

        var paused = runningMachine()
        _ = paused.transition(.command(.pause), context: context)
        _ = paused.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)
        XCTAssertEqual(describe(paused.transition(.completed(tag(1), uploaded(503)), context: context)), [])
        XCTAssertEqual(paused.progress.state, .paused)
        XCTAssertEqual(describe(paused.transition(.completed(tag(1), uploaded()), context: context)), ["persist completed", "finish completed"])
        XCTAssertEqual(paused.progress, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed))
    }

    /// A paused task's late 2xx completes the upload whatever attempt a resume has started since (T7): S3 has the
    /// object, so the file isn't sent again, and the coordinator cancels the newer attempt's task.
    ///
    /// - Given: machines whose first task ran when they were paused, each resumed before that pause was through, with
    ///   attempt 2 presigning, being made, running, waiting to retry after a 503, pausing, and paused
    /// - When:
    ///    - attempt 1's 503, then its 200, arrive
    /// - Then:
    ///    - the 503 changes nothing; the 200 finishes each completed, after its record, with every byte counted
    ///
    func testAPausedTasksLate2xxCompletesALaterAttempt() {
        let running: [TransferEvent] = [.presigned(tag(2), url), .taskCreated(tag(2))]
        let phases: [(String, [TransferEvent])] = [
            ("presigning", []),
            ("starting", [.presigned(tag(2), url)]),
            ("running", running),
            ("backing off", running + [.completed(tag(2), uploaded(503))]),
            ("pausing", running + [.command(.pause)]),
            ("paused", running + [.command(.pause), .taskPaused(tag(2), resumeData: nil, eTag: nil)])
        ]

        for (phase, events) in phases {
            var machine = runningMachine()
            _ = machine.transition(.command(.pause), context: context)
            _ = machine.transition(.command(.resume), context: context)
            let resumed = machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)
            XCTAssertEqual(describe(resumed), ["persist waiting", "presign 2"], phase)
            for event in events {
                _ = machine.transition(event, context: context)
            }
            assertIgnored([.completed(tag(1), uploaded(503))], by: &machine)

            let actions = machine.transition(.completed(tag(1), uploaded(headers: ["ETag": "\"etag-1\""])), context: context)

            XCTAssertEqual(describe(actions), ["persist completed", "finish completed"], phase)
            XCTAssertEqual(machine.item?.eTag, "\"etag-1\"", phase)
            XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 100, totalBytes: 100, state: .completed), phase)
        }
    }

    /// A pause while the attempt's task is made is saved at once; that task is never resumed, and the resume presigns
    /// the next attempt.
    ///
    /// - Given: a machine whose first URL is presigned, so its task is being made
    /// - When:
    ///    - it is paused, its task is made, and it is resumed
    /// - Then:
    ///    - the pause asks to persist a paused record; the made task asks for nothing, and the upload stays paused; the
    ///      resume asks to persist a waiting record and presign attempt 2
    ///
    func testAPauseWhileTheTaskIsMadeLeavesItUnresumed() {
        var machine = makeMachine()
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused"])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: context)), [])
        XCTAssertEqual(machine.progress.state, .paused)
        XCTAssertNil(machine.deadline)

        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 2"])
    }

    /// A pause after a resume that came before the first pause was through keeps the upload paused once it is.
    ///
    /// - Given: a machine whose first task runs
    /// - When:
    ///    - it is paused, resumed and paused again, and then its task's pause is through; then it is resumed
    /// - Then:
    ///    - the resume and the second pause ask for nothing, and it shows paused; the pause's end asks for nothing and
    ///      leaves it paused; the last resume asks to persist a waiting record and presign attempt 2
    ///
    func testAPauseAfterAnEarlyResumeKeepsTheUploadPaused() {
        var machine = runningMachine()
        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused", "pause task 1"])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), [])
        XCTAssertEqual(machine.progress.state, .paused)

        XCTAssertEqual(describe(machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)), [])
        XCTAssertEqual(machine.progress.state, .paused)

        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 2"])
    }

    // MARK: - The watchdog

    /// The deadline is the stall watchdog's only while a task runs: armed when the task starts, moved by progress, gone
    /// while paused, presigning or starting; a backoff's deadline is its end; and the window's end is a stall.
    ///
    /// - Given: a machine with a 60 s stall timeout
    /// - When:
    ///    - it starts its first task at 0 s, which reports progress at 10 s; it is paused and resumed; its second task
    ///      starts at 100 s and gets a 503 at 120 s; the retry is due; its third task starts at 200 s, and the
    ///      watchdog's ends come at 250 s and 260 s
    /// - Then:
    ///    - there is no deadline until the first task runs; then 50 s, the interval less its 10 s window, then 60 s;
    ///      none while paused, or until the second task runs; then 150 s; 120.25 s for the backoff; 250 s for the third
    ///      task; at 250 s the window opens until 260 s, and at 260 s the upload fails with `.transfer`, reason
    ///      `.stall`, and has no deadline left
    ///
    func testTheWatchdogIsArmedOnlyWhileATaskRuns() throws {
        var machine = makeMachine(watchdog: StallWatchdog(timeout: 60))
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        _ = machine.transition(.presigned(tag(1), url), context: context)
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.taskCreated(tag(1)), context: at(0))
        XCTAssertEqual(machine.deadline, seconds(50))
        _ = machine.transition(.progress(tag(1), bytes: 10, total: 100), context: at(10))
        XCTAssertEqual(machine.deadline, seconds(60))

        _ = machine.transition(.command(.pause), context: at(20))
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: at(20))
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.command(.resume), context: at(30))
        _ = machine.transition(.presigned(tag(2), url), context: at(30))
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.taskCreated(tag(2)), context: at(100))
        XCTAssertEqual(machine.deadline, seconds(150))
        _ = machine.transition(.completed(tag(2), uploaded(503)), context: at(120))
        XCTAssertEqual(machine.deadline, seconds(120.25))
        XCTAssertEqual(describe(machine.transition(.due, context: at(120.25))), ["presign 3"])
        XCTAssertNil(machine.deadline)
        _ = machine.transition(.presigned(tag(3), url), context: at(200))
        _ = machine.transition(.taskCreated(tag(3)), context: at(200))
        XCTAssertEqual(machine.deadline, seconds(250))

        XCTAssertEqual(describe(machine.transition(.due, context: at(250))), [])
        XCTAssertEqual(machine.deadline, seconds(260))
        let stalled = machine.transition(.due, context: at(260))

        XCTAssertEqual(describe(stalled), ["persist failed", "finish transfer"])
        guard case .finish(.failure(let error))? = stalled.last else {
            return XCTFail("Expected a failure: \(describe(stalled))")
        }
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
        XCTAssertEqual(error.errorDescription, "The upload made no progress for 60 seconds, so it was stopped.")
        XCTAssertNil(machine.deadline)
    }

    // MARK: - Attempts

    /// Events of an earlier attempt whose task never ran change nothing (T5), each given in a phase that handles its
    /// kind, where only the attempt tells them apart. Only a task that ran when it was paused can still complete the
    /// upload.
    ///
    /// - Given: a machine walked through attempts 2 and 3, by pausing and resuming while attempt 1 presigned, and again
    ///   while attempt 2 ran
    /// - When:
    ///    - attempt 1's URL and presign failure arrive while attempt 2 presigns, its task and task failure while
    ///      attempt 2's task is made, its progress and completion while attempt 2 runs, its pause's end and its
    ///      completion while attempt 2 pauses, and its completion again while attempt 2 is paused and while attempt 3
    ///      presigns
    /// - Then:
    ///    - none asks for anything or changes the snapshot, and each current attempt then goes on as if they hadn't come
    ///
    func testEventsOfAnEarlierAttemptAreIgnored() {
        var machine = makeMachine()
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist waiting", "presign 1"])
        _ = machine.transition(.command(.pause), context: context)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 2"])
        assertIgnored([.presigned(tag(1), url), .presignFailed(tag(1), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.presigned(tag(2), url), context: context)), ["start task 2"])
        assertIgnored([.taskCreated(tag(1)), .taskFailed(tag(1), FixtureError())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(2)), context: context)), ["resume task 2"])
        assertIgnored([.progress(tag(1), bytes: 90, total: 100), .completed(tag(1), uploaded())], by: &machine)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused", "pause task 2"])
        assertIgnored([.taskPaused(tag(1), resumeData: nil, eTag: nil), .completed(tag(1), uploaded())], by: &machine)

        _ = machine.transition(.taskPaused(tag(2), resumeData: nil, eTag: nil), context: context)
        assertIgnored([.completed(tag(1), uploaded())], by: &machine)
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 3"])
        assertIgnored([.completed(tag(1), uploaded())], by: &machine)
        _ = machine.transition(.presigned(tag(3), url), context: context)
        _ = machine.transition(.taskCreated(tag(3)), context: context)
        XCTAssertEqual(describe(machine.transition(.completed(tag(3), uploaded()), context: context)), ["persist completed", "finish completed"])
    }

    /// A resume starts the retry count again: after a pause, an upload gets 1 + 3 attempts once more.
    ///
    /// - Given: a machine whose first three attempts each got a 503, and which is waiting to retry
    /// - When:
    ///    - it is paused and resumed, and its fourth attempt also gets a 503
    /// - Then:
    ///    - the resume asks to persist a waiting record and presign attempt 4; its 503 is retried after a backoff, as a
    ///      first failure is, instead of failing the upload
    ///
    func testAResumeStartsTheRetryCountAgain() throws {
        var machine = try machineRetryingAfterThree503s()
        XCTAssertEqual(machine.progress.state, .waiting)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused"])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), ["persist waiting", "presign 4"])
        _ = machine.transition(.presigned(tag(4), url), context: context)
        _ = machine.transition(.taskCreated(tag(4)), context: context)
        let actions = machine.transition(.completed(tag(4), uploaded(503)), context: context)

        XCTAssertEqual(describe(actions), [])
        XCTAssertEqual(machine.deadline, seconds(0.25))
        XCTAssertEqual(machine.progress.state, .waiting)
    }

    /// A resume that comes before the pause of a running task is through starts the retry count again too.
    ///
    /// - Given: a machine whose first three attempts each got a 503, and whose fourth attempt runs
    /// - When:
    ///    - it is paused and resumed before its task's pause is through, the pause is through, and the fifth attempt
    ///      gets a 503
    /// - Then:
    ///    - the pause's end asks to persist a waiting record and presign attempt 5; its 503 is retried after a backoff,
    ///      as a first failure is, instead of failing the upload
    ///
    func testAResumeBeforeThePauseIsThroughStartsTheRetryCountAgain() throws {
        var machine = try machineRetryingAfterThree503s()
        let due = at(TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000)
        XCTAssertEqual(describe(machine.transition(.due, context: due)), ["presign 4"])
        _ = machine.transition(.presigned(tag(4), url), context: context)
        _ = machine.transition(.taskCreated(tag(4)), context: context)

        XCTAssertEqual(describe(machine.transition(.command(.pause), context: context)), ["persist paused", "pause task 4"])
        XCTAssertEqual(describe(machine.transition(.command(.resume), context: context)), [])
        let resumed = machine.transition(.taskPaused(tag(4), resumeData: nil, eTag: nil), context: context)
        XCTAssertEqual(describe(resumed), ["persist waiting", "presign 5"])
        _ = machine.transition(.presigned(tag(5), url), context: context)
        _ = machine.transition(.taskCreated(tag(5)), context: context)
        let actions = machine.transition(.completed(tag(5), uploaded(503)), context: context)

        XCTAssertEqual(describe(actions), [])
        XCTAssertEqual(machine.deadline, seconds(0.25))
        XCTAssertEqual(machine.progress.state, .waiting)
    }

    /// Progress never decreases (T9): a resume sends the file again from its first byte, and the count stays until the
    /// new attempt passes it. The total is the file's size, or the bytes sent if they are more.
    ///
    /// - Given: a machine uploading a file of 100 bytes whose first task has sent 60
    /// - When:
    ///    - it is paused and resumed, and its second task reports 10, then 80 bytes, and then 120, as for a file that
    ///      grew
    /// - Then:
    ///    - the snapshots show 60 of 100 after the 10, then 80 of 100, then 120 of 120
    ///
    func testProgressNeverDecreases() {
        var machine = runningMachine()
        _ = machine.transition(.progress(tag(1), bytes: 60, total: 100), context: context)
        _ = machine.transition(.command(.pause), context: context)
        _ = machine.transition(.taskPaused(tag(1), resumeData: nil, eTag: nil), context: context)
        _ = machine.transition(.command(.resume), context: context)
        _ = machine.transition(.presigned(tag(2), url), context: context)
        _ = machine.transition(.taskCreated(tag(2)), context: context)

        _ = machine.transition(.progress(tag(2), bytes: 10, total: 100), context: context)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 60, totalBytes: 100, state: .inProgress))
        _ = machine.transition(.progress(tag(2), bytes: 80, total: 100), context: context)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 80, totalBytes: 100, state: .inProgress))
        _ = machine.transition(.progress(tag(2), bytes: 120, total: 120), context: context)
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: 120, totalBytes: 120, state: .inProgress))
    }

    /// The state is waiting until a task runs: while the file is inspected, the key resolves, the URL is presigned, the
    /// task is made, and a retry waits.
    ///
    /// - Given: a machine
    /// - When:
    ///    - it starts, is inspected, resolves, presigns and makes its task; the task gets a 503; the retry is due, and
    ///      its task runs
    /// - Then:
    ///    - it is waiting until its task runs, in progress while it runs, waiting until the retry's task runs, then in
    ///      progress
    ///
    func testTheStateIsWaitingUntilATaskRuns() throws {
        var machine = makeMachine()
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.start, context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.fileInspected(attributes(size: 100)), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.resolved(key: "public/photo.jpg"), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.presigned(tag(1), url), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.taskCreated(tag(1)), context: context)
        XCTAssertEqual(machine.progress.state, .inProgress)

        _ = machine.transition(.completed(tag(1), uploaded(503)), context: context)
        XCTAssertEqual(machine.progress.state, .waiting)
        let due = at(TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000)
        XCTAssertEqual(describe(machine.transition(.due, context: due)), ["presign 2"])
        XCTAssertEqual(machine.progress.state, .waiting)
        _ = machine.transition(.presigned(tag(2), url), context: due)
        _ = machine.transition(.taskCreated(tag(2)), context: due)
        XCTAssertEqual(machine.progress.state, .inProgress)
    }

    /// An error the mapper knows nothing of fails the upload at once, as `.unknown` naming the upload.
    ///
    /// - Given: a machine whose first task runs
    /// - When:
    ///    - its task fails with an error that is neither S3's, URLSession's nor the SDK's
    /// - Then:
    ///    - it asks to persist a failed record and finishes with `.unknown`, "The client could not upload the file.",
    ///      with the error underneath
    ///
    func testAnErrorTheMapperDoesntKnowNamesTheUpload() {
        var machine = runningMachine()

        let actions = machine.transition(.completed(tag(1), .failure(FixtureError())), context: context)

        XCTAssertEqual(describe(actions), ["persist failed", "finish unknown"])
        guard case .finish(.failure(let error))? = actions.last else {
            return XCTFail("Expected a failure: \(describe(actions))")
        }
        XCTAssertEqual(error.errorDescription, "The client could not upload the file.")
        XCTAssertTrue(error.underlyingError is FixtureError, "\(error)")
    }

    /// A finished machine absorbs every event (T1, T2): it asks for nothing more, and its snapshot stays final.
    ///
    /// - Given: a machine whose running upload was cancelled
    /// - When:
    ///    - it is given every kind of event, for its attempt
    /// - Then:
    ///    - the cancel was its one finish, after its record; nothing after it asks for anything, and the snapshot stays
    ///      cancelled
    ///
    func testAFinishedMachineAbsorbsEveryEvent() {
        var machine = runningMachine(watchdog: StallWatchdog(timeout: 60))
        XCTAssertEqual(describe(machine.transition(.command(.cancel), context: context)), ["persist cancelled", "finish cancelled"])
        let final = machine.progress

        let events: [TransferEvent] = [
            .start,
            .command(.pause),
            .command(.resume),
            .command(.cancel),
            .fileInspected(attributes(size: 10)),
            .inspectFailed(FixtureError()),
            .dataStaged(local),
            .stageFailed(FixtureError()),
            .resolved(key: "public/other.jpg"),
            .resolveFailed(FixtureError()),
            .presigned(tag(1), url),
            .presignFailed(tag(1), FixtureError()),
            .taskCreated(tag(1)),
            .taskFailed(tag(1), FixtureError()),
            .progress(tag(1), bytes: 90, total: 100),
            .completed(tag(1), uploaded()),
            .taskPaused(tag(1), resumeData: nil, eTag: nil),
            .fileRead(tag(1), Data([1])),
            .readFailed(tag(1), FixtureError()),
            .fileMoved(tag(1), size: 1),
            .moveFailed(tag(1), FixtureError()),
            .created(key: "public/photo.jpg", uploadId: "mpu-1"),
            .createFailed(FixtureError()),
            .slotGranted,
            .partSliced(tag(1), local),
            .sliceFailed(tag(1), FixtureError()),
            .uploadCompleted(eTag: "\"etag-1\"", versionId: nil),
            .completeFailed(FixtureError()),
            .due
        ]
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: at(1_000))), [], "\(event)")
        }

        XCTAssertEqual(final.state, .cancelled)
        XCTAssertEqual(machine.progress, final)
        XCTAssertNil(machine.deadline)
    }

    // MARK: - The records

    /// Its records hold what a relaunch needs: the key, the local file with its size and modification date, the content
    /// type, the metadata and acceleration, and no part size; the completed one adds the object's `ETag` and version
    /// ID, and a failed one its error.
    ///
    /// - Given: a machine uploading `/tmp/photo.jpg` of 100 bytes, modified 7 s after the reference date, as
    ///   `image/jpeg` with the metadata `camera: X100`, accelerated; and one whose upload fails with 403
    /// - When:
    ///    - the first runs to completion, with `ETag: "etag-1"` and `x-amz-version-id: version-1`
    /// - Then:
    ///    - its waiting and completed records are `uploadFile`s with those fields, the second has the object's; the
    ///      failed upload's terminal record has `.accessDenied` with S3's status and code
    ///
    func testItsRecordsHoldWhatARelaunchNeeds() throws {
        var machine = makeMachine(metadata: ["camera": "X100"], accelerate: true)
        _ = machine.transition(.start, context: context)
        _ = machine.transition(.fileInspected(attributes(size: 100, modified: 7)), context: context)
        let waiting = try XCTUnwrap(records(machine.transition(.resolved(key: "public/photo.jpg"), context: context)).first)
        _ = machine.transition(.presigned(tag(1), url), context: context)
        _ = machine.transition(.taskCreated(tag(1)), context: context)
        let response = uploaded(headers: ["ETag": "\"etag-1\"", "x-amz-version-id": "version-1"])
        let completed = try XCTUnwrap(records(machine.transition(.completed(tag(1), response), context: context)).first)

        for record in [waiting, completed] {
            XCTAssertEqual(record.id, TransferID("upload-1"))
            XCTAssertEqual(record.kind, .uploadFile)
            XCTAssertEqual(record.key, "public/photo.jpg")
            XCTAssertEqual(record.source, local)
            XCTAssertEqual(record.size, 100)
            XCTAssertEqual(record.sourceModificationDate, Date(timeIntervalSinceReferenceDate: 7))
            XCTAssertEqual(record.contentType, "image/jpeg")
            XCTAssertEqual(record.metadata, ["camera": "X100"])
            XCTAssertTrue(record.useAccelerateEndpoint)
            XCTAssertNil(record.serverSideEncryption)
            XCTAssertNil(record.partSize)
            XCTAssertNil(record.destination)
            XCTAssertNil(record.lastError)
        }
        XCTAssertEqual(waiting.state, .waiting)
        XCTAssertNil(waiting.eTag)
        XCTAssertNil(waiting.versionId)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.eTag, "\"etag-1\"")
        XCTAssertEqual(completed.versionId, "version-1")

        var failing = runningMachine()
        let denied = uploadFailed(403, code: "AccessDenied", message: "Access Denied")
        let failed = try XCTUnwrap(records(failing.transition(.completed(tag(1), denied), context: context)).first)
        XCTAssertEqual(failed.state, .failed)
        let error = try XCTUnwrap(failed.lastError?.error)
        XCTAssertEqual(error.caseName, "accessDenied")
        XCTAssertEqual(error.statusCode, 403)
        XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
    }

    // MARK: - Helpers

    private func makeMachine(
        local: URL? = nil,
        threshold: Int64 = 5 * 1_024 * 1_024,
        metadata: [String: String] = [:],
        contentType: String = "image/jpeg",
        accelerate: Bool = false,
        encryption: S3ServerSideEncryption? = nil,
        watchdog: StallWatchdog? = nil
    ) -> UploadMachine {
        UploadMachine(
            id: TransferID("upload-1"),
            path: .fromString("public/photo.jpg"),
            local: local ?? self.local,
            request: UploadMachine.Request(
                target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
                contentType: contentType,
                metadata: metadata,
                accelerate: accelerate,
                serverSideEncryption: encryption
            ),
            multipartUploadThreshold: threshold,
            multipartUploadPartSize: 5 * 1_024 * 1_024,
            watchdog: watchdog
        )
    }

    /// A machine whose first attempt's task runs, for a file of 100 bytes, having written its first record.
    private func runningMachine(watchdog: StallWatchdog? = nil) -> UploadMachine {
        var machine = makeMachine(watchdog: watchdog)
        XCTAssertEqual(describe(machine.transition(.start, context: context)), ["inspect file"])
        XCTAssertEqual(describe(machine.transition(.fileInspected(attributes(size: 100)), context: context)), ["resolve key"])
        XCTAssertEqual(describe(machine.transition(.resolved(key: "public/photo.jpg"), context: context)), ["persist waiting", "presign 1"])
        XCTAssertEqual(describe(machine.transition(.presigned(tag(1), url), context: context)), ["start task 1"])
        XCTAssertEqual(describe(machine.transition(.taskCreated(tag(1)), context: context)), ["resume task 1"])
        return machine
    }

    /// A machine whose first three attempts each got a 503, waiting out the backoff before its fourth.
    private func machineRetryingAfterThree503s() throws -> UploadMachine {
        var machine = runningMachine()
        for attempt in 1 ... 3 {
            _ = machine.transition(.completed(tag(attempt), uploaded(503)), context: context)
            guard attempt < 3 else {
                break
            }
            let due = at(TimeInterval(try XCTUnwrap(machine.deadline)) / 1_000_000_000)
            XCTAssertEqual(describe(machine.transition(.due, context: due)), ["presign \(attempt + 1)"])
            _ = machine.transition(.presigned(tag(attempt + 1), url), context: due)
            _ = machine.transition(.taskCreated(tag(attempt + 1)), context: due)
        }
        return machine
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

    /// Fails unless each of `events` asks `machine` for nothing and leaves its snapshot as it was.
    private func assertIgnored(
        _ events: [TransferEvent],
        by machine: inout UploadMachine,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let before = machine.progress
        for event in events {
            XCTAssertEqual(describe(machine.transition(event, context: context)), [], "\(event)", file: file, line: line)
            XCTAssertEqual(machine.progress, before, "\(event)", file: file, line: line)
        }
    }

    /// Each action as "inspect file", "stage data", "resolve key", "presign 1", "start task 1", "resume task 1",
    /// "pause task 1", "cancel task 1", "read file 1", "move file 1", "persist <state>", "finish completed" or
    /// "finish <S3Error case>"; a multipart upload's as "create", "slice 1.1" (part 1's attempt 1), "presign part 1.1",
    /// "stop task 1.1", "remove part-1.1", "complete 1,2", "abort mpu-1" or "persist part 1".
    private func describe(_ actions: [TransferAction]) -> [String] {
        actions.map { action in
            switch action {
            case .inspectFile:
                "inspect file"
            case .stageData:
                "stage data"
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
            case .createUpload:
                "create"
            case .slicePart(let tag, _):
                "slice \(tag.part).\(tag.attempt)"
            case .presignPart(let tag, _):
                "presign part \(tag.part).\(tag.attempt)"
            case .stopTask(let tag):
                "stop task \(tag.part).\(tag.attempt)"
            case .removeFile(let file):
                "remove \(file.lastPathComponent)"
            case .completeUpload(let request):
                "complete \(request.parts.map { String($0.number) }.joined(separator: ","))"
            case .abortUpload(let request):
                "abort \(request.uploadId)"
            case .persistPart(let part):
                "persist part \(part.number)"
            case .listParts:
                "list parts"
            case .headObject:
                "head object"
            }
        }
    }
}
