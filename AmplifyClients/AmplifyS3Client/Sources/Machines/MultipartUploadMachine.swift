//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A multipart upload of a local file, as a pure and total state machine. It has `TransferMachine`'s shape, with events
/// and actions of its own for the steps only a multipart upload takes.
///
/// - It starts from the file's attributes, which the upload's route already inspected, and splits the file as
///   `PartPlan` says. Its path resolves once; then CreateMultipartUpload asks for the upload, with the content type,
///   the metadata and the server-side encryption, which no part carries (D19).
/// - A part starts only when the coordinator gives the upload one of its part slots, so that one cap holds across the
///   coordinator's uploads. The part's bytes are copied to a staged file of its own, again for each counted attempt,
///   and each attempt presigns an UploadPart of that file. Each part has its own `RetryBudget`, which counts its failed
///   tasks, its presigns that fail for a reason that may pass and the tasks the session refuses it; a resume starts
///   every count again.
/// - Once S3 has every part, CompleteMultipartUpload names each by its number, with its ETag. A Complete that fails
///   for a reason that may pass is sent again from a budget of its own (`RetryPolicy.completeDecision`), after a
///   backoff that a pause doesn't stop and a cancel ends. One that S3 answers with `NoSuchUpload` may have completed
///   with its answer lost, so HeadObject decides, and nothing is aborted (`+Confirm`).
/// - A pause stops the running parts' tasks; one whose task finished first keeps its ETag. It drops the copies in
///   flight too, which stop before their next step, so a paused upload holds only its stopped tasks' slots, each until
///   the task reports its end or for 30 s (T6). Once S3 has every part, the upload completes, and a pause is then a
///   no-op (T7).
/// - A cancel, a stall or a failure stops the running parts' tasks too, and the upload is aborted once each has
///   reported its end, or after 30 s (T6); the coordinator sees the abort through (T4). A cancel while the Create is in
///   flight waits for its result: a Create result outside `creating` becomes an abort (T8). A cancel while completing
///   lets the Complete, which can't be stopped, decide: the upload completes if it succeeds, and is cancelled and
///   aborted if it fails. The cancel is saved at once, so that a relaunch meanwhile aborts the upload.
/// - A finished machine absorbs every event (T2), and progress never decreases (T9).
/// - Its record is written once its key is known, with the upload ID once created, when it pauses and resumes, once an
///   abort is decided or a cancel comes while completing, and when it ends; a part's is written once S3 has it.
/// - After a relaunch it goes on from its record and its parts' records, checked against S3's
///   (`MultipartUploadMachine+Reattach.swift`).
struct MultipartUploadMachine: Sendable {
    enum Phase: Sendable, Equatable {
        /// Not submitted yet.
        case idle
        /// Waiting for the key; `paused` once paused meanwhile.
        case resolving(paused: Bool)
        /// Waiting for CreateMultipartUpload; `paused` once paused meanwhile.
        case creating(paused: Bool)
        /// Uploading its parts, each as its state says.
        case uploading
        /// No part starts until a resume; meanwhile the stopped tasks report their ends, or are taken as ended after
        /// 30 s (T6), and the copies the pause dropped come back stale. Before the Create if there's no `uploadId`.
        case paused
        /// Waiting for CompleteMultipartUpload; `cancelRequested` once cancelled meanwhile, which a failed Complete
        /// then ends the upload with, so a failure that may pass sends it again only when there was none.
        case completing(cancelRequested: Bool)
        /// Waiting until `until` to send CompleteMultipartUpload again.
        case completingBackoff(until: UInt64)
        /// Waiting for HeadObject after the Complete's `NoSuchUpload`, or, after a relaunch, ListParts': an object the
        /// upload made means it completed. `paused` once paused; `cancelRequested` once cancelled meanwhile, which
        /// HeadObject then decides.
        case confirming(paused: Bool, cancelRequested: Bool)
        /// Ending with `ending` once the Create in flight comes back (`awaitingCreate`, T8), or once every stopped
        /// part's task has reported its end or run out of time (T6).
        case aborting(awaitingCreate: Bool)
        case finished(S3TransferState)
        /// Loaded from the store unfinished, waiting for its earlier launch's tasks (`.linked`); `paused` if it was
        /// saved paused, or is paused meanwhile.
        case reattaching(paused: Bool)
        /// Waiting for ListParts, after a relaunch, to check its parts against S3's; no part starts meanwhile, and the
        /// tasks it adopted run on, under the stall watchdog. `paused` once paused.
        case reconciling(paused: Bool)
    }

    /// How long a stopped part's task has to report its end before it is taken as ended, in nanoseconds (T6).
    static let stopTimeout: UInt64 = 30_000_000_000

    let id: TransferID
    let path: S3Path
    /// The file to upload.
    let local: URL
    /// The file's attributes when the upload started: a part's copy fails if the file no longer has them.
    let attributes: UploadSource.Attributes
    let request: UploadMachine.Request
    /// The API it came from, which its records name.
    let kind: TransferKind
    /// `nil` if 10,000 parts of 5 GiB can't hold the file.
    let plan: PartPlan?
    // Its state, which only its own handlers change, here and in its `+Parts`, `+Ending`, `+Confirm` and `+Reattach`
    // files.
    var phase = Phase.idle
    /// The resolved key, once known.
    var key: String?
    /// S3's ID for the upload, once created.
    var uploadId: String?
    var parts: MultipartParts
    /// The Complete's attempts, counted apart from the parts'.
    var completeBudget = RetryBudget()
    /// When it started, by the wall clock: the object HeadObject finds must be no older, give or take
    /// `clockSkewAllowance`.
    var startedAt: Date?
    /// The error the upload ends with, once an abort decides it, or once HeadObject is to tell whether the upload
    /// completed.
    var ending: S3Error?
    /// Armed only while a running part's task is partway through its body; `nil` for an upload with no stall timeout.
    var watchdog: StallWatchdog?
    /// The uploaded object, once S3 has made it.
    var item: S3Item?
    var transferred: Int64 = 0
    /// What only an upload found in the store keeps (`+Reattach`); `nil` for one this launch submitted.
    var reattached: Reattached?

    /// - Parameter partSize: The configured part size, which `PartPlan` starts from.
    init(
        id: TransferID = .new(),
        path: S3Path,
        local: URL,
        attributes: UploadSource.Attributes,
        request: UploadMachine.Request,
        kind: TransferKind = .uploadFile,
        partSize: Int64,
        watchdog: StallWatchdog? = nil
    ) {
        let plan = PartPlan(size: attributes.size, configuredPartSize: partSize)
        self.id = id
        self.path = path
        self.local = local
        self.attributes = attributes
        self.request = request
        self.kind = kind
        self.plan = plan
        self.parts = MultipartParts(plan: plan)
        self.watchdog = watchdog
    }

    /// The bytes S3 has, and those the running parts have sent, never fewer than before (T9), of the file's size.
    var progress: S3TransferProgress {
        S3TransferProgress(transferredBytes: transferred, totalBytes: attributes.size, state: state)
    }

    /// While parts upload, or ListParts runs unpaused, the earliest of the watchdog's deadline, a backoff's end and a
    /// stopped task's bound; while paused or aborting, the stopped tasks' bounds (T6); while the Complete waits to be
    /// sent again, its backoff's end.
    var deadline: UInt64? {
        switch phase {
        case .uploading, .reconciling(paused: false):
            [watchdog?.deadline, parts.deadline].compactMap { $0 }.min()
        case .paused, .aborting(awaitingCreate: false):
            parts.deadline
        case .completingBackoff(let until):
            until
        case .idle, .resolving, .creating, .completing, .confirming, .aborting, .finished, .reattaching, .reconciling:
            nil
        }
    }

    /// How many of the coordinator's part slots the upload holds: one per part from its slot until it stops, or its
    /// task ends.
    var partSlots: Int {
        parts.slotsHeld
    }

    /// Whether the upload has a part to start. Given a slot then, it always starts one.
    var wantsPartSlot: Bool {
        phase == .uploading && parts.firstPending != nil
    }

    private var state: S3TransferState {
        switch phase {
        case .resolving(paused: true), .creating(paused: true), .paused, .reattaching(paused: true), .reconciling(paused: true),
             .confirming(paused: true, cancelRequested: _):
            .paused
        case .uploading, .reconciling:
            // Waiting, when no part's task runs: for a slot, a copy, a URL, a task or a retry.
            parts.isRunning ? .inProgress : .waiting
        case .completing:
            // Every byte is sent, and S3 makes the object.
            .inProgress
        case .idle, .resolving, .creating, .completingBackoff, .confirming, .aborting, .reattaching:
            .waiting
        case .finished(let state):
            state
        }
    }

    mutating func transition(_ event: Event, context: TransferMachineContext) -> [Action] {
        if case .finished = phase {
            return []
        }
        switch event {
        case .start:
            return start(context)
        case .command(let command):
            return isReattaching ? reattachCommand(command, context: context) : apply(command, context: context)
        case .resolved, .resolveFailed, .created, .createFailed, .uploadCompleted, .completeFailed, .objectHeaded, .headFailed:
            return uploadEvent(event, context: context)
        case .due:
            return due(context)
        case .slotGranted, .partSliced, .sliceFailed, .presigned, .presignFailed:
            return attemptEvent(event, context: context)
        case .taskCreated, .taskFailed, .progress, .completed:
            return taskEvent(event, context: context)
        case .linked, .partsListed, .listPartsFailed:
            return reattachEvent(event, context: context)
        }
    }
}

// MARK: - Commands

private extension MultipartUploadMachine {
    mutating func start(_ context: TransferMachineContext) -> [Action] {
        guard phase == .idle else {
            return []
        }
        guard plan != nil else {
            return finish(.failure(Self.tooLarge))
        }
        startedAt = context.date
        phase = .resolving(paused: false)
        return [.resolveKey(path)]
    }

    mutating func apply(_ command: TransferCommand, context: TransferMachineContext) -> [Action] {
        switch command {
        case .pause:
            pause(context)
        case .resume:
            resume(context)
        case .cancel:
            cancel(context)
        }
    }

    mutating func pause(_ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .resolving:
            phase = .resolving(paused: true)
            return []
        case .creating(paused: false):
            // The Create can't be stopped; the upload stays paused once it is made.
            phase = .creating(paused: true)
            return persist()
        case .uploading:
            watchdog?.disarm()
            phase = .paused
            return persist() + stopParts(context)
        case .confirming(paused: false, cancelRequested: false):
            // HeadObject can't be stopped, and decides.
            phase = .confirming(paused: true, cancelRequested: false)
            return []
        case .idle, .creating(paused: true), .paused, .completing, .completingBackoff, .confirming, .aborting, .finished,
             .reattaching, .reconciling:
            // A pause can't stop a Complete in flight or due (T7), nor an abort; `reattachCommand` has the last two.
            return []
        }
    }

    mutating func resume(_ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .resolving(paused: true):
            phase = .resolving(paused: false)
            return []
        case .creating(paused: true):
            phase = .creating(paused: false)
            return persist()
        case .paused:
            guard uploadId != nil else {
                // Paused before the Create: the key is known, since it resolved while paused.
                guard let key else {
                    return []
                }
                phase = .creating(paused: false)
                return persist() + [.createUpload(createRequest(for: key))]
            }
            parts.resetBudgets()
            phase = .uploading
            return persist() + expireStops(context)
        case .confirming(paused: true, cancelRequested: false):
            phase = .confirming(paused: false, cancelRequested: false)
            return []
        case .idle, .resolving, .creating, .uploading, .completing, .completingBackoff, .confirming, .aborting, .finished,
             .reattaching, .reconciling:
            return []
        }
    }

    mutating func cancel(_ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .idle, .resolving:
            return finish(.failure(Self.cancelled))
        case .creating:
            // The Create in flight makes an upload, which its result then aborts (T8).
            ending = Self.cancelled
            phase = .aborting(awaitingCreate: true)
            return persist(state: .cancelled, error: Self.cancelled)
        case .uploading, .paused, .completingBackoff:
            // No Complete is in flight while it waits to be sent again.
            return end(with: Self.cancelled, context)
        case .completing(cancelRequested: false):
            // The Complete in flight decides; the saved cancel makes a relaunch meanwhile abort the upload.
            phase = .completing(cancelRequested: true)
            return persist(state: .cancelled, error: Self.cancelled)
        case .confirming:
            // As for a Complete in flight: the upload is cancelled only if HeadObject finds no object it made.
            phase = .confirming(paused: false, cancelRequested: true)
            return []
        case .completing(cancelRequested: true), .aborting, .finished, .reattaching, .reconciling:
            return []
        }
    }
}

// MARK: - The path, the Create and the Complete

private extension MultipartUploadMachine {
    mutating func uploadEvent(_ event: Event, context: TransferMachineContext) -> [Action] {
        switch event {
        case .resolved(let key):
            resolved(key)
        case .resolveFailed(let error):
            resolveFailed(error)
        case .created(let key, let uploadId):
            created(key: key, uploadId: uploadId)
        case .createFailed(let error):
            createFailed(error)
        case .uploadCompleted(let eTag, let versionID):
            uploadCompleted(eTag: eTag, versionID: versionID)
        case .completeFailed(let error):
            completeFailed(error, context: context)
        case .objectHeaded(let object):
            objectHeaded(object)
        case .headFailed(let error):
            headFailed(error)
        default:
            // `transition` handles the rest.
            []
        }
    }

    mutating func resolved(_ key: String) -> [Action] {
        guard case .resolving(let paused) = phase else {
            return []
        }
        // The key is known, so the first record can be written.
        self.key = key
        guard !paused else {
            phase = .paused
            return persist()
        }
        phase = .creating(paused: false)
        return persist() + [.createUpload(createRequest(for: key))]
    }

    mutating func resolveFailed(_ error: Error) -> [Action] {
        guard case .resolving = phase else {
            return []
        }
        return finish(.failure(UploadMachine.map(error)))
    }

    /// While creating, and while a cancel waits for the Create, the result is the upload's own, whatever key it names:
    /// only one Create is in flight. Any other is aborted (T8), but a repeat of the upload's own, which an abort would
    /// destroy.
    mutating func created(key createdKey: String, uploadId createdID: String) -> [Action] {
        switch phase {
        case .creating(let paused):
            uploadId = createdID
            phase = paused ? .paused : .uploading
            return persist()
        case .aborting(awaitingCreate: true):
            uploadId = createdID
            return finish(.failure(ending ?? Self.cancelled))
        default:
            guard createdID != uploadId else {
                return []
            }
            return [.abortUpload(AbortRequest(key: createdKey, target: request.target, uploadId: createdID))]
        }
    }

    mutating func createFailed(_ error: Error) -> [Action] {
        switch phase {
        case .creating:
            return finish(.failure(UploadMachine.map(error)))
        case .aborting(awaitingCreate: true):
            // No upload was made, so none is aborted.
            return finish(.failure(ending ?? Self.cancelled))
        default:
            return []
        }
    }

    mutating func due(_ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .uploading, .reconciling(paused: false):
            if watchdog?.check(now: context.now) == true, let interval = watchdog?.interval {
                return end(with: .stalled(after: TimeInterval(interval) / 1_000_000_000), context)
            }
            wakeBackoffs(context)
            return expireStops(context)
        case .paused:
            // So that a stopped task that never reports its end doesn't hold its part slot while paused.
            return expireStops(context)
        case .aborting(awaitingCreate: false):
            let expired = expireStops(context)
            return parts.isStopping ? expired : expired + finish(.failure(ending ?? Self.cancelled))
        case .completingBackoff(let until):
            return context.now >= until ? complete() : []
        case .idle, .resolving, .creating, .completing, .confirming, .aborting, .finished, .reattaching, .reconciling:
            return []
        }
    }
}
