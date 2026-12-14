//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A minimal transfer machine for coordinator tests, shaped like a single-part upload of `total` bytes: one task at a
/// time, retried by the coordinator's `RetryPolicy`, with a stall watchdog armed only while a task runs. Each attempt
/// is a new task tagged with its number, presigned first when `presigns` is set. It writes its record on start and on
/// finishing when `persists` is set, and logs every event it is given.
///
/// For tests of the coordinator's safety nets it can also break its own habits: start no task (`startsTask`), leave
/// its running task to the coordinator when it finishes (`cancelsItsTasks`), or ignore `.due` (`ignoresDue`).
struct TestTransferMachine: TransferMachine {
    enum Phase: Equatable {
        case waiting
        case presigning
        case starting
        case running
        case backingOff(until: UInt64)
        case paused
        case finished(S3TransferState)
    }

    let id: TransferID
    let total: Int64
    let stallTimeout: TimeInterval?
    let persists: Bool
    let presigns: Bool
    let startsTask: Bool
    let cancelsItsTasks: Bool
    let ignoresDue: Bool
    let log: MachineLog
    private(set) var phase = Phase.waiting
    private(set) var attempt = 0
    private(set) var bytes: Int64 = 0
    private var budget = RetryBudget()
    private var watchdog: StallWatchdog?

    init(
        id: TransferID = .new(),
        total: Int64 = 100,
        stallTimeout: TimeInterval? = nil,
        persists: Bool = false,
        presigns: Bool = false,
        startsTask: Bool = true,
        cancelsItsTasks: Bool = true,
        ignoresDue: Bool = false,
        log: MachineLog
    ) {
        self.id = id
        self.total = total
        self.stallTimeout = stallTimeout
        self.persists = persists
        self.presigns = presigns
        self.startsTask = startsTask
        self.cancelsItsTasks = cancelsItsTasks
        self.ignoresDue = ignoresDue
        self.log = log
        self.watchdog = stallTimeout.flatMap { StallWatchdog(timeout: $0) }
    }

    var progress: S3TransferProgress {
        let state: S3TransferState = switch phase {
        case .waiting: .waiting
        case .presigning, .starting, .running, .backingOff: .inProgress
        case .paused: .paused
        case .finished(let final): final
        }
        return S3TransferProgress(transferredBytes: bytes, totalBytes: total, state: state)
    }

    var deadline: UInt64? {
        switch phase {
        case .backingOff(let until): until
        case .running: watchdog?.deadline
        default: nil
        }
    }

    var retryDeadline: UInt64? {
        guard case .backingOff(let until) = phase else {
            return nil
        }
        return until
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        log.append(id, Self.describe(event))
        if case .finished = phase {
            return []
        }
        switch event {
        case .start:
            let write: [TransferAction] = persists ? [.persist(record(.inProgress))] : []
            return startsTask ? write + beginAttempt() : write
        case .command(let command):
            return apply(command)
        case .presigned(let tag, let url):
            guard phase == .presigning, tag == currentTag else {
                return []
            }
            phase = .starting
            return [.startTask(tag, Self.upload(url))]
        case .presignFailed(let tag, let error):
            guard phase == .presigning, tag == currentTag else {
                return []
            }
            return finish(.failure(Self.map(error)))
        case .taskCreated(let tag):
            guard phase == .starting, tag == currentTag else {
                return []
            }
            phase = .running
            watchdog?.arm(now: context.now)
            return [.resumeTask(tag)]
        case .taskFailed(let tag, let error):
            guard phase == .starting, tag == currentTag else {
                return []
            }
            return finish(.failure(Self.map(error)))
        case .progress(let tag, let moved, _):
            if phase == .running, tag == currentTag {
                bytes = max(bytes, moved)
                watchdog?.arm(now: context.now)
            }
            return []
        case .completed(let tag, let result):
            guard phase == .running, tag == currentTag else {
                return []
            }
            return completed(result, context: context)
        case .due:
            return ignoresDue ? [] : due(context)
        case .fileInspected, .inspectFailed, .dataStaged, .stageFailed, .resolved, .resolveFailed, .taskPaused, .fileRead,
             .readFailed, .fileMoved, .moveFailed, .created, .createFailed, .slotGranted, .partSliced, .sliceFailed,
             .uploadCompleted, .completeFailed, .linked, .partsListed, .listPartsFailed, .objectHeaded, .headFailed, .fail:
            // It has a fixed key and size, never pauses for resume data, never stages, reads or moves a file, has one
            // part, and is never loaded from a store.
            return []
        }
    }

    var currentTag: TaskTag {
        TaskTag(transfer: id, part: 0, attempt: attempt)
    }

    /// What its presigns ask for: a PUT of its key in `.test`'s bucket.
    static let presignRequest = PresignRequest(
        method: .put,
        key: "public/test.txt",
        target: BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"),
        accelerate: false
    )

    /// Starts the next attempt: its presign, or its task with a fixed URL.
    private mutating func beginAttempt() -> [TransferAction] {
        attempt += 1
        guard presigns else {
            phase = .starting
            let url = URL(string: "https://my-app-bucket.s3.amazonaws.com/public/test.txt?attempt=\(attempt)")!
            return [.startTask(currentTag, Self.upload(url))]
        }
        phase = .presigning
        return [.presign(currentTag, Self.presignRequest)]
    }

    private static func upload(_ url: URL) -> TransportRequest {
        .upload(URLRequest(url: url), file: URL(fileURLWithPath: "/dev/null"))
    }

    private mutating func apply(_ command: TransferCommand) -> [TransferAction] {
        switch command {
        case .pause:
            guard phase != .paused else {
                return []
            }
            let running = phase == .running
            phase = .paused
            watchdog?.disarm()
            return running ? [.cancelTask(currentTag)] : []
        case .resume:
            guard phase == .paused else {
                return []
            }
            budget = RetryBudget()
            return beginAttempt()
        case .cancel:
            let running = phase == .running
            watchdog?.disarm()
            let cancelled = S3Error.cancelled("The transfer was cancelled.", "Start it again to transfer the file.")
            return (running && cancelsItsTasks ? [.cancelTask(currentTag)] : []) + finish(.failure(cancelled))
        }
    }

    private mutating func completed(_ result: Result<TaskResponse, any Error>, context: TransferMachineContext) -> [TransferAction] {
        switch result {
        case .success(let response) where (200 ..< 300).contains(response.statusCode):
            bytes = total
            watchdog?.disarm()
            return finish(.success(.upload(S3UploadResult(item: S3Item(path: "public/test.txt", size: total)))))
        case .success(let response):
            let failure = TransferResponseFailure(statusCode: response.statusCode, header: response.header, body: response.body)
            return failed(failure, context: context)
        case .failure(let error):
            return failed(error, context: context)
        }
    }

    private mutating func failed(_ error: Error, context: TransferMachineContext) -> [TransferAction] {
        watchdog?.disarm()
        switch context.retryPolicy.decision(after: error, budget: &budget) {
        case .represign:
            return beginAttempt()
        case .retry(let delay):
            phase = .backingOff(until: context.now.adding(saturating: delay.nanoseconds))
            return []
        case .fail(let last):
            return finish(.failure(Self.map(last)))
        }
    }

    private mutating func due(_ context: TransferMachineContext) -> [TransferAction] {
        switch phase {
        case .backingOff(let until) where context.now >= until:
            return beginAttempt()
        case .running:
            guard watchdog?.check(now: context.now) == true, let stallTimeout else {
                return []
            }
            return (cancelsItsTasks ? [.cancelTask(currentTag)] : []) + finish(.failure(.stalled(after: stallTimeout)))
        default:
            return []
        }
    }

    private mutating func finish(_ outcome: TransferOutcome) -> [TransferAction] {
        let state: S3TransferState = switch outcome {
        case .success: .completed
        case .failure(.cancelled): .cancelled
        case .failure: .failed
        }
        phase = .finished(state)
        return (persists ? [.persist(record(state))] : []) + [.finish(outcome)]
    }

    private func record(_ state: S3TransferState) -> TransferRecord {
        var record = TransferRecord.make(id.stringValue, state: state, key: "public/test.txt")
        record.size = total
        return record
    }

    private static func map(_ error: Error) -> S3Error {
        S3ErrorMapper.map(error, action: "upload the file") as? S3Error
            ?? .unknown("The upload failed.", "Retry the upload.", error)
    }

    /// "start", "pause", "resume", "cancel", "presigned 1", "presign failed 1", "created 1", "failed 1",
    /// "progress 1 40", "completed 1 200", "completed 1 error -1001" or "due".
    private static func describe(_ event: TransferEvent) -> String {
        switch event {
        case .start:
            "start"
        case .command(let command):
            "\(command)"
        case .presigned(let tag, _):
            "presigned \(tag.attempt)"
        case .presignFailed(let tag, _):
            "presign failed \(tag.attempt)"
        case .taskCreated(let tag):
            "created \(tag.attempt)"
        case .taskFailed(let tag, _):
            "failed \(tag.attempt)"
        case .progress(let tag, let bytes, _):
            "progress \(tag.attempt) \(bytes)"
        case .completed(let tag, .success(let response)):
            "completed \(tag.attempt) \(response.statusCode)"
        case .completed(let tag, .failure(let error)):
            "completed \(tag.attempt) error \((error as NSError).code)"
        case .due:
            "due"
        case .fileInspected, .inspectFailed, .dataStaged, .stageFailed, .resolved, .resolveFailed, .taskPaused, .fileRead,
             .readFailed, .fileMoved, .moveFailed, .created, .createFailed, .slotGranted, .partSliced, .sliceFailed,
             .uploadCompleted, .completeFailed, .linked, .partsListed, .listPartsFailed, .objectHeaded, .headFailed, .fail:
            "unexpected \(event)"
        }
    }
}

/// The events test machines were given, by transfer, in order.
///
/// - Note: `@unchecked Sendable`: `lines` is only touched while holding `lock`.
final class MachineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [TransferID: [String]] = [:]

    func append(_ id: TransferID, _ line: String) {
        lock.lock()
        lines[id, default: []].append(line)
        lock.unlock()
    }

    func lines(for id: TransferID) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines[id] ?? []
    }
}
