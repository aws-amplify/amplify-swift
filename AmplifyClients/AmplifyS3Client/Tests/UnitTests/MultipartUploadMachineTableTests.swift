//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The multipart upload machine's whole state × event table: each phase is given each kind of event, and each cell's
/// next phase and actions are checked. A cell the table leaves out must change nothing: no action, and the same phase,
/// snapshot, deadline, slots, parts, key, upload ID and Complete's budget.
final class MultipartUploadMachineTableTests: XCTestCase {
    private typealias Machine = MultipartUploadMachine
    private typealias Cell = (next: String, actions: [String])

    /// One of each kind of event, for the uploading fixture's parts: part 2's stopped task, part 4's running one, part
    /// 5's task being made, part 6's URL being presigned and part 7 being copied. A command, a Create result, a part's
    /// completion, a Complete's failure, HeadObject's object and `.due` each come more than one way.
    private let events: [(name: String, event: Machine.Event)] = [
        ("start", .start),
        ("pause", .command(.pause)),
        ("resume", .command(.resume)),
        ("resume at 30 s", .command(.resume)),
        ("cancel", .command(.cancel)),
        ("resolved", .resolved(key: MultipartFixture.key)),
        ("resolveFailed", .resolveFailed(S3Error.validation("The path is empty.", "Pass the object's key."))),
        ("created", .created(key: MultipartFixture.key, uploadId: MultipartFixture.uploadId)),
        ("created again", .created(key: MultipartFixture.key, uploadId: "mpu-3")),
        ("created elsewhere", .created(key: "public/other.mov", uploadId: "mpu-2")),
        ("createFailed", .createFailed(S3Error.service("S3 returned HTTP 500 InternalError.", "Retry the operation."))),
        ("slotGranted", .slotGranted),
        ("partSliced", .partSliced(MultipartFixture.tag(7), MultipartFixture.file(7))),
        ("sliceFailed", .sliceFailed(MultipartFixture.tag(7), UploadSource.Failure.missing)),
        ("presigned", .presigned(MultipartFixture.tag(6), MultipartFixture.url(6))),
        ("presignFailed", .presignFailed(MultipartFixture.tag(6), S3Error.credentials("No credentials.", "Sign in."))),
        ("presignFailed passing", .presignFailed(MultipartFixture.tag(6), S3ErrorMapper.credentials(URLError(.timedOut)))),
        ("taskCreated", .taskCreated(MultipartFixture.tag(5))),
        ("taskFailed", .taskFailed(MultipartFixture.tag(5), LiveSession.closing)),
        ("progress", .progress(MultipartFixture.tag(4), bytes: 1_048_576, total: 5_242_880)),
        ("completed", .completed(MultipartFixture.tag(4), MultipartFixture.uploaded(4))),
        ("completed 503", .completed(MultipartFixture.tag(4), .success(TaskResponse(statusCode: 503)))),
        ("completed failure", .completed(MultipartFixture.tag(4), .failure(URLError(.networkConnectionLost)))),
        ("stopped completed", .completed(MultipartFixture.tag(2), MultipartFixture.uploaded(2))),
        ("stopped cancelled", .completed(MultipartFixture.tag(2), .failure(URLError(.cancelled)))),
        ("uploadCompleted", .uploadCompleted(eTag: "\"etag-object-8\"", versionID: "version-1")),
        ("completeFailed", .completeFailed(S3Error.service("S3 returned HTTP 400 InvalidPart.", "Retry the operation."))),
        ("completeFailed 503", .completeSlowDown),
        ("completeFailed NoSuchUpload", .completeFailed(MultipartFixture.noSuchUpload)),
        ("objectHeaded", .objectHeaded(MultipartFixture.object(parts: 8, size: 8 * MultipartFixture.partSize))),
        ("objectHeaded other", .objectHeaded(MultipartFixture.object(parts: 8, size: 8 * MultipartFixture.partSize, eTag: "\"abc-13\""))),
        ("headFailed", .headFailed(FixtureError())),
        ("due", .due),
        ("due at 0.25 s", .due),
        ("due at 0.375 s", .due),
        ("due at 30 s", .due)
    ]

    /// When an event is given, in seconds on the clock, if not at 0 s: part 3's backoff ends at 0.25 s, a Complete's at
    /// 0.375 s, and the stopped tasks' time is up at 30 s.
    private let times: [String: TimeInterval] = [
        "resume at 30 s": 30, "due at 0.25 s": 0.25, "due at 0.375 s": 0.375, "due at 30 s": 30
    ]

    /// The cells that change something, by fixture, then by event.
    private let cells: [String: [String: Cell]] = [
        "idle": [
            "start": ("resolving", ["resolve key"]),
            "cancel": ("cancelled", ["finish cancelled"]),
            "created": ("idle", ["abort mpu-1"]),
            "created again": ("idle", ["abort mpu-3"]),
            "created elsewhere": ("idle", ["abort mpu-2"]),
            "partSliced": ("idle", ["remove part-7.1"])
        ],
        "resolving": [
            "pause": ("resolving paused", []),
            "cancel": ("cancelled", ["finish cancelled"]),
            "resolved": ("creating", ["persist waiting", "create"]),
            "resolveFailed": ("failed", ["finish validation"]),
            "created": ("resolving", ["abort mpu-1"]),
            "created again": ("resolving", ["abort mpu-3"]),
            "created elsewhere": ("resolving", ["abort mpu-2"]),
            "partSliced": ("resolving", ["remove part-7.1"])
        ],
        "resolving paused": [
            "resume": ("resolving", []),
            "resume at 30 s": ("resolving", []),
            "cancel": ("cancelled", ["finish cancelled"]),
            "resolved": ("paused", ["persist paused"]),
            "resolveFailed": ("failed", ["finish validation"]),
            "created": ("resolving paused", ["abort mpu-1"]),
            "created again": ("resolving paused", ["abort mpu-3"]),
            "created elsewhere": ("resolving paused", ["abort mpu-2"]),
            "partSliced": ("resolving paused", ["remove part-7.1"])
        ],
        "creating": [
            "pause": ("creating paused", ["persist paused"]),
            "cancel": ("aborting for the Create", ["persist cancelled"]),
            "created": ("uploading", ["persist waiting"]),
            "created again": ("uploading", ["persist waiting"]),
            "created elsewhere": ("uploading", ["persist waiting"]),
            "createFailed": ("failed", ["persist failed", "finish service"]),
            "partSliced": ("creating", ["remove part-7.1"])
        ],
        "creating paused": [
            "resume": ("creating", ["persist waiting"]),
            "resume at 30 s": ("creating", ["persist waiting"]),
            "cancel": ("aborting for the Create", ["persist cancelled"]),
            "created": ("paused", ["persist paused"]),
            "created again": ("paused", ["persist paused"]),
            "created elsewhere": ("paused", ["persist paused"]),
            "createFailed": ("failed", ["persist failed", "finish service"]),
            "partSliced": ("creating paused", ["remove part-7.1"])
        ],
        "paused before the Create": [
            "resume": ("creating", ["persist waiting", "create"]),
            "resume at 30 s": ("creating", ["persist waiting", "create"]),
            "cancel": ("cancelled", ["persist cancelled", "finish cancelled"]),
            "created": ("paused", ["abort mpu-1"]),
            "created again": ("paused", ["abort mpu-3"]),
            "created elsewhere": ("paused", ["abort mpu-2"]),
            "partSliced": ("paused", ["remove part-7.1"])
        ],
        "uploading": [
            "pause": ("paused", ["persist paused", "stop task 4.1", "remove part-5.1", "remove part-6.1"]),
            "cancel": ("aborting", ["persist cancelled", "stop task 4.1", "remove part-5.1", "remove part-6.1"]),
            "created again": ("uploading", ["abort mpu-3"]),
            "created elsewhere": ("uploading", ["abort mpu-2"]),
            "slotGranted": ("uploading", ["slice 8.1"]),
            "partSliced": ("uploading", ["presign 7.1"]),
            "sliceFailed": ("aborting", ["persist failed", "stop task 4.1", "remove part-5.1", "remove part-6.1"]),
            "presigned": ("uploading", ["start task 6.1"]),
            "presignFailed": ("aborting", ["persist failed", "stop task 4.1", "remove part-5.1", "remove part-6.1"]),
            "presignFailed passing": ("uploading", ["remove part-6.1"]),
            "taskCreated": ("uploading", ["resume task 5.1"]),
            "taskFailed": ("uploading", ["remove part-5.1"]),
            "progress": ("uploading", []),
            "completed": ("uploading", ["persist part 4", "remove part-4.1"]),
            "completed 503": ("uploading", ["remove part-4.1"]),
            "completed failure": ("uploading", ["remove part-4.1"]),
            "stopped completed": ("uploading", ["persist part 2", "remove part-2.1"]),
            "stopped cancelled": ("uploading", ["remove part-2.1"]),
            "due at 0.25 s": ("uploading", []),
            "due at 0.375 s": ("uploading", []),
            "due at 30 s": ("uploading", ["remove part-2.1"])
        ],
        "paused": [
            "resume": ("uploading", ["persist waiting"]),
            "resume at 30 s": ("uploading", ["persist waiting", "remove part-2.1", "remove part-4.1"]),
            "cancel": ("aborting", ["persist cancelled"]),
            "created again": ("paused", ["abort mpu-3"]),
            "created elsewhere": ("paused", ["abort mpu-2"]),
            "partSliced": ("paused", ["remove part-7.1"]),
            "completed": ("paused", ["persist part 4", "remove part-4.1"]),
            "completed 503": ("paused", ["remove part-4.1"]),
            "completed failure": ("paused", ["remove part-4.1"]),
            "stopped completed": ("paused", ["persist part 2", "remove part-2.1"]),
            "stopped cancelled": ("paused", ["remove part-2.1"]),
            "due at 30 s": ("paused", ["remove part-2.1", "remove part-4.1"])
        ],
        "completing": [
            "cancel": ("completing cancelled", ["persist cancelled"]),
            "created again": ("completing", ["abort mpu-3"]),
            "created elsewhere": ("completing", ["abort mpu-2"]),
            "partSliced": ("completing", ["remove part-7.1"]),
            "uploadCompleted": ("completed", ["persist completed", "finish completed"]),
            "completeFailed": ("failed", ["persist failed", "abort mpu-1", "finish service"]),
            "completeFailed 503": ("completing backoff", []),
            "completeFailed NoSuchUpload": ("confirming", ["head object"])
        ],
        "completing cancelled": [
            "created again": ("completing cancelled", ["abort mpu-3"]),
            "created elsewhere": ("completing cancelled", ["abort mpu-2"]),
            "partSliced": ("completing cancelled", ["remove part-7.1"]),
            "uploadCompleted": ("completed", ["persist completed", "finish completed"]),
            "completeFailed": ("cancelled", ["persist cancelled", "abort mpu-1", "finish cancelled"]),
            "completeFailed 503": ("cancelled", ["persist cancelled", "abort mpu-1", "finish cancelled"]),
            "completeFailed NoSuchUpload": ("confirming cancelled", ["head object"])
        ],
        "completing backoff": [
            "cancel": ("cancelled", ["persist cancelled", "abort mpu-1", "finish cancelled"]),
            "created again": ("completing backoff", ["abort mpu-3"]),
            "created elsewhere": ("completing backoff", ["abort mpu-2"]),
            "partSliced": ("completing backoff", ["remove part-7.1"]),
            "due at 0.375 s": ("completing", ["complete 1,2,3,4,5,6,7,8"]),
            "due at 30 s": ("completing", ["complete 1,2,3,4,5,6,7,8"])
        ],
        "confirming": [
            "pause": ("confirming paused", []),
            "cancel": ("confirming cancelled", []),
            "created again": ("confirming", ["abort mpu-3"]),
            "created elsewhere": ("confirming", ["abort mpu-2"]),
            "partSliced": ("confirming", ["remove part-7.1"]),
            "objectHeaded": ("completed", ["persist completed", "finish completed"]),
            "objectHeaded other": ("failed", ["persist failed", "finish notFound"]),
            "headFailed": ("failed", ["persist failed", "finish notFound"])
        ],
        "confirming paused": [
            "resume": ("confirming", []),
            "resume at 30 s": ("confirming", []),
            "cancel": ("confirming cancelled", []),
            "created again": ("confirming paused", ["abort mpu-3"]),
            "created elsewhere": ("confirming paused", ["abort mpu-2"]),
            "partSliced": ("confirming paused", ["remove part-7.1"]),
            "objectHeaded": ("completed", ["persist completed", "finish completed"]),
            "objectHeaded other": ("failed", ["persist failed", "finish notFound"]),
            "headFailed": ("failed", ["persist failed", "finish notFound"])
        ],
        "confirming cancelled": [
            "created again": ("confirming cancelled", ["abort mpu-3"]),
            "created elsewhere": ("confirming cancelled", ["abort mpu-2"]),
            "partSliced": ("confirming cancelled", ["remove part-7.1"]),
            "objectHeaded": ("completed", ["persist completed", "finish completed"]),
            "objectHeaded other": ("cancelled", ["persist cancelled", "finish cancelled"]),
            "headFailed": ("cancelled", ["persist cancelled", "finish cancelled"])
        ],
        "aborting for the Create": [
            "created": ("cancelled", ["persist cancelled", "abort mpu-1", "finish cancelled"]),
            "created again": ("cancelled", ["persist cancelled", "abort mpu-3", "finish cancelled"]),
            "created elsewhere": ("cancelled", ["persist cancelled", "abort mpu-2", "finish cancelled"]),
            "createFailed": ("cancelled", ["persist cancelled", "finish cancelled"]),
            "partSliced": ("aborting for the Create", ["remove part-7.1"])
        ],
        "aborting": [
            "created again": ("aborting", ["abort mpu-3"]),
            "created elsewhere": ("aborting", ["abort mpu-2"]),
            "partSliced": ("aborting", ["remove part-7.1"]),
            "completed": ("aborting", ["remove part-4.1"]),
            "completed 503": ("aborting", ["remove part-4.1"]),
            "completed failure": ("aborting", ["remove part-4.1"]),
            "stopped completed": ("aborting", ["remove part-2.1"]),
            "stopped cancelled": ("aborting", ["remove part-2.1"]),
            "due at 30 s": ("cancelled", ["remove part-2.1", "remove part-4.1", "persist cancelled", "abort mpu-1", "finish cancelled"])
        ],
        "completed": [:],
        "failed": [:],
        "cancelled": [:]
    ]

    // MARK: - The table

    /// Every phase before the upload exists answers every kind of event as the table says.
    ///
    /// - Given: machines idle, resolving, resolving while paused, creating, creating while paused, and paused while
    ///   resolving, so before the Create
    /// - When:
    ///    - each, afresh, is given each kind of event
    /// - Then:
    ///    - each cell has the table's next phase and actions, and each cell the table leaves out changes nothing
    ///
    func testThePhasesBeforeTheUploadExists() {
        assertTable(["idle", "resolving", "resolving paused", "creating", "creating paused", "paused before the Create"])
    }

    /// The phases with an upload answer every kind of event as the table says.
    ///
    /// - Given: a machine uploading with a part in each state, one paused while it was, one completing, one cancelled
    ///   while completing, one whose Complete waits to be sent again, and one whose Complete S3 answered with
    ///   `NoSuchUpload`, waiting for HeadObject, paused while it waits, or cancelled
    /// - When:
    ///    - each, afresh, is given each kind of event
    /// - Then:
    ///    - the uploading machine's parts are in the eight states; each cell has the table's next phase and actions,
    ///      and each cell the table leaves out changes nothing
    ///
    func testThePhasesWithAnUpload() {
        let tag = MultipartFixture.tag
        let file = MultipartFixture.file
        XCTAssertEqual((1 ... 8).map { uploading().parts[$0]?.state }, [
            .uploaded(eTag: "\"etag-1\""),
            .stopping(tag(2, 1), file: file(2, 1), until: seconds(30)),
            .backingOff(until: seconds(0.25)),
            .running(tag(4, 1), file: file(4, 1), sent: 0),
            .starting(tag(5, 1), file: file(5, 1)),
            .presigning(tag(6, 1), file: file(6, 1)),
            .slicing(tag(7, 1)),
            .pending
        ])
        assertTable([
            "uploading", "paused", "completing", "completing cancelled", "completing backoff", "confirming", "confirming paused",
            "confirming cancelled"
        ])
    }

    /// The aborting phases answer every kind of event as the table says.
    ///
    /// - Given: a machine cancelled while creating, and one cancelled while uploading, waiting for its two stopped tasks
    /// - When:
    ///    - each, afresh, is given each kind of event
    /// - Then:
    ///    - each cell has the table's next phase and actions, and each cell the table leaves out changes nothing
    ///
    func testTheAbortingPhases() {
        assertTable(["aborting for the Create", "aborting"])
    }

    // MARK: - T2, T7 and T8

    /// A finished machine absorbs every event (T2): none asks for anything or changes its phase, snapshot or deadline.
    ///
    /// - Given: a completed, a failed and a cancelled machine
    /// - When:
    ///    - each, afresh, is given each kind of event, then the whole list again, an hour later
    /// - Then:
    ///    - nothing asks for anything, and each machine's phase, snapshot and deadline stay as they were
    ///
    func testAFinishedMachineAbsorbsEveryEvent() {
        assertTable(["completed", "failed", "cancelled"])
        for name in ["completed", "failed", "cancelled"] {
            var machine = fixture(name)
            let snapshot = machine.progress
            for (event, input) in events {
                XCTAssertEqual(describe(machine.give([input], at: 3_600)), [], "\(name) × \(event)")
            }
            XCTAssertEqual(machine.phase.name, name)
            XCTAssertEqual(machine.progress, snapshot, name)
            XCTAssertNil(machine.deadline, name)
        }
    }

    /// A pause while completing is a no-op (T7): the Complete in flight can't be stopped, and its result completes the
    /// upload.
    ///
    /// - Given: a machine whose eight parts S3 has, which sent CompleteMultipartUpload
    /// - When:
    ///    - it is paused and resumed, then the Complete returns
    /// - Then:
    ///    - the pause and the resume ask for nothing and it stays completing, in progress with every byte counted, and no
    ///      deadline; the Complete's result completes it
    ///
    func testAPauseWhileCompletingIsANoOp() {
        var machine = fixture("completing")
        let total = MultipartFixture.partSize * 8

        XCTAssertEqual(describe(machine.give([.command(.pause)])), [])
        XCTAssertEqual(machine.phase, .completing(cancelRequested: false))
        XCTAssertEqual(machine.progress, S3TransferProgress(transferredBytes: total, totalBytes: total, state: .inProgress))
        XCTAssertEqual(describe(machine.give([.command(.resume)])), [])
        XCTAssertEqual(machine.phase, .completing(cancelRequested: false))
        XCTAssertNil(machine.deadline)

        let actions = machine.give([.uploadCompleted(eTag: "\"etag-object-8\"", versionID: nil)])
        XCTAssertEqual(describe(actions), ["persist completed", "finish completed"])
    }

    /// A Create result outside `creating` becomes an abort (T8), of the upload it names, in every phase that isn't
    /// finished. While creating, and while a cancel waits for the Create, the result is the upload's own, whatever key
    /// it names, since only one Create is in flight. A result with the upload's own ID is aborted before the upload
    /// exists, and ignored once it does, since that abort would end the upload.
    ///
    /// - Given: a machine in each phase that isn't finished
    /// - When:
    ///    - each, afresh, is given a Create result for the upload's key and ID, one for its key and another ID, and one
    ///      for another key and ID
    /// - Then:
    ///    - while the Create is awaited, each result's ID becomes the upload's, and a cancel's abort names it with the
    ///      upload's key; in every other phase each result is aborted, with its key, the upload's bucket and its ID,
    ///      and the phase is kept, but the upload's own once it exists, which asks for nothing
    ///
    func testACreateResultOutsideCreatingBecomesAnAbort() {
        let results = [
            (key: MultipartFixture.key, uploadId: MultipartFixture.uploadId),
            (key: MultipartFixture.key, uploadId: "mpu-3"),
            (key: "public/other.mov", uploadId: "mpu-2")
        ]
        let withUpload = [
            "uploading", "paused", "completing", "completing cancelled", "completing backoff", "confirming", "confirming paused",
            "confirming cancelled", "aborting"
        ]
        for name in ["creating", "creating paused", "aborting for the Create"] {
            for result in results {
                var machine = fixture(name)
                let actions = machine.give([.created(key: result.key, uploadId: result.uploadId)])
                XCTAssertEqual(machine.uploadId, result.uploadId, "\(name) × \(result.uploadId)")
                let abort = Machine.AbortRequest(key: MultipartFixture.key, target: MultipartFixture.target, uploadId: result.uploadId)
                XCTAssertEqual(aborts(actions), name == "aborting for the Create" ? [abort] : [], "\(name) × \(result.uploadId)")
            }
        }
        for name in ["idle", "resolving", "resolving paused", "paused before the Create"] + withUpload {
            for result in results {
                var machine = fixture(name)
                let actions = machine.give([.created(key: result.key, uploadId: result.uploadId)])
                XCTAssertEqual(machine.phase.name, phase(of: name), "\(name) × \(result.uploadId)")
                if withUpload.contains(name), result.uploadId == MultipartFixture.uploadId {
                    XCTAssertEqual(describe(actions), [], "\(name): its own result again")
                    continue
                }
                let abort = Machine.AbortRequest(key: result.key, target: MultipartFixture.target, uploadId: result.uploadId)
                XCTAssertEqual(describe(actions), ["abort \(result.uploadId)"], "\(name) × \(result.uploadId)")
                XCTAssertEqual(aborts(actions), [abort], "\(name) × \(result.uploadId)")
            }
        }
    }

    // MARK: - Helpers

    /// Checks every cell of each fixture in `fixtures`.
    private func assertTable(_ fixtures: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Set(times.keys).subtracting(events.map(\.name)), [], "times for no event", file: file, line: line)
        for name in fixtures {
            guard let expected = cells[name] else {
                XCTFail("No table for \(name)", file: file, line: line)
                continue
            }
            XCTAssertEqual(fixture(name).phase.name, phase(of: name), "the fixture \(name)", file: file, line: line)
            let unknown = Set(expected.keys).subtracting(events.map(\.name))
            XCTAssertEqual(unknown, [], "\(name): cells for no event", file: file, line: line)
            for (event, input) in events {
                var machine = fixture(name)
                let before = machine
                let actions = describe(machine.transition(input, context: MultipartFixture.at(times[event] ?? 0)))
                let cell = expected[event]
                let label = "\(name) × \(event)"
                XCTAssertEqual(actions, cell?.actions ?? [], label, file: file, line: line)
                XCTAssertEqual(machine.phase.name, cell?.next ?? phase(of: name), label, file: file, line: line)
                if cell == nil {
                    XCTAssertEqual(machine.progress, before.progress, label, file: file, line: line)
                    XCTAssertEqual(machine.deadline, before.deadline, label, file: file, line: line)
                    XCTAssertEqual(machine.partSlots, before.partSlots, label, file: file, line: line)
                    XCTAssertEqual(machine.parts, before.parts, label, file: file, line: line)
                    XCTAssertEqual(machine.key, before.key, label, file: file, line: line)
                    XCTAssertEqual(machine.uploadId, before.uploadId, label, file: file, line: line)
                    XCTAssertEqual(machine.completeBudget, before.completeBudget, label, file: file, line: line)
                }
            }
        }
    }

    /// The phase the fixture `name` is in: its name, but for the upload paused before the Create, which is paused.
    private func phase(of name: String) -> String {
        name == "paused before the Create" ? "paused" : name
    }

    /// The machine the fixture `name` names, built from the events a machine there would have had.
    private func fixture(_ name: String) -> Machine {
        var machine = MultipartFixture.machine(parts: 8)
        switch name {
        case "idle":
            break
        case "resolving":
            machine.give([.start])
        case "resolving paused":
            machine.give([.start, .command(.pause)])
        case "creating":
            machine.give([.start, .resolved(key: MultipartFixture.key)])
        case "creating paused":
            machine.give([.start, .resolved(key: MultipartFixture.key), .command(.pause)])
        case "paused before the Create":
            machine.give([.start, .command(.pause), .resolved(key: MultipartFixture.key)])
        case "uploading":
            machine = uploading()
        case "paused":
            machine = uploading()
            machine.give([.command(.pause)])
        case "completing":
            machine.create()
            machine.uploadEveryPart()
        case "completing cancelled":
            machine = fixture("completing")
            machine.give([.command(.cancel)])
        case "completing backoff":
            machine = fixture("completing")
            machine.give([.completeSlowDown])
        case "confirming":
            machine.create()
            machine.uploadEveryPart(hexETags: true)
            machine.give([.completeFailed(MultipartFixture.noSuchUpload)])
        case "confirming paused":
            machine = fixture("confirming")
            machine.give([.command(.pause)])
        case "confirming cancelled":
            machine = fixture("confirming")
            machine.give([.command(.cancel)])
        case "aborting for the Create":
            machine.give([.start, .resolved(key: MultipartFixture.key), .command(.cancel)])
        case "aborting":
            machine = uploading()
            machine.give([.command(.cancel)])
        case "completed":
            machine = fixture("completing")
            machine.give([.uploadCompleted(eTag: "\"etag-object-8\"", versionID: nil)])
        case "failed":
            machine = fixture("creating")
            machine.give([.createFailed(S3Error.service("S3 returned HTTP 500 InternalError.", "Retry the operation."))])
        case "cancelled":
            machine.give([.start, .command(.cancel)])
        default:
            XCTFail("No fixture for \(name)")
        }
        return machine
    }

    /// Eight parts, one in each state: 1 uploaded; 2 stopped by a pause and a resume, its task not yet ended, until
    /// 30 s; 3 backing off after a 503, until 0.25 s; 4 running; 5's task being made; 6's URL being presigned; 7 being
    /// copied; and 8 pending.
    private func uploading() -> Machine {
        var machine = MultipartFixture.machine(parts: 8)
        machine.create()
        machine.run(1)
        machine.run(2)
        machine.give([.command(.pause), .completed(MultipartFixture.tag(1), MultipartFixture.uploaded(1)), .command(.resume)])
        machine.run(3)
        machine.give([.completed(MultipartFixture.tag(3), .success(TaskResponse(statusCode: 503)))])
        machine.run(4)
        machine.give([.slotGranted, .partSliced(MultipartFixture.tag(5), MultipartFixture.file(5)), .presigned(MultipartFixture.tag(5), MultipartFixture.url(5))])
        machine.give([.slotGranted, .partSliced(MultipartFixture.tag(6), MultipartFixture.file(6)), .slotGranted])
        return machine
    }
}

private extension MultipartUploadMachine.Event {
    /// A Complete's 503 `SlowDown`, as the Complete's effect maps it.
    static var completeSlowDown: Self {
        .completeFailed(S3ErrorMapper.map(
            TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown"),
            action: "complete the multipart upload"
        ))
    }
}
