//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - After a relaunch

/// A multipart upload an earlier launch saved, going on from its record (§5.9):
///
/// 1. It is rebuilt with the parts whose ETags were saved, and waits for its earlier launch's tasks (`.linked`).
/// 2. With no upload ID, it was creating the upload, and sends CreateMultipartUpload again, or stays paused.
/// 3. Otherwise it adopts its parts' latest tasks, if the session still has them, which run on, and checks its parts
///    against S3's with ListParts, which waits for a client's credentials. S3's ETags win, for parts the store lacks or
///    has with another ETag, and stored parts S3 lacks are sent again; a part whose own task brought its ETag meanwhile
///    keeps it. No new part attempt starts before. A paused upload stays paused, but completes if S3 has every part.
///    A ListParts that fails is a check skipped: the stored parts stand.
/// 4. If S3 has no such upload, the adopted parts' tasks are stopped, since S3 has nothing to take their parts, and
///    HeadObject tells whether it completed, as after a Complete's `NoSuchUpload` (`+Confirm`): an object the upload
///    made completes it with that ETag and version ID, paused or not; otherwise the upload fails with S3's
///    `NoSuchUpload`, or is cancelled if a cancel came meanwhile. No abort is sent either way.
extension MultipartUploadMachine {
    /// The ListParts of an upload found in the store.
    struct ListPartsRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let uploadId: String
    }

    /// A part S3 has, as ListParts lists it.
    struct ListedPart: Sendable, Equatable {
        let number: Int
        let eTag: String
        /// `nil` when S3 didn't give it.
        let size: Int64?
    }

    /// What only an upload found in the store keeps.
    struct Reattached: Sendable {
        /// The parts whose own task brought S3's ETag while ListParts was in flight: its answer, which S3 may have made
        /// before then, doesn't override them.
        var uploadedWhileListing: Set<Int> = []
    }

    /// The upload of `local`, with `attributes` and `request`, that an earlier launch saved in `stored` with
    /// `partSize`, the part size its plan chose, which gives the same plan again. `nil` if it doesn't.
    init?(
        reattaching stored: StoredTransfer,
        local: URL,
        attributes: UploadSource.Attributes,
        request: UploadMachine.Request,
        partSize: Int64
    ) {
        let record = stored.record
        self.init(
            id: record.id,
            path: .fromString(record.key),
            local: local,
            attributes: attributes,
            request: request,
            kind: record.kind,
            partSize: partSize
        )
        guard plan?.partSize == partSize else {
            return nil
        }
        key = record.key
        uploadId = record.uploadId
        startedAt = record.createdAt
        reattached = Reattached()
        for part in stored.parts {
            if let eTag = part.eTag, parts[part.number]?.size == part.size {
                parts.set(.uploaded(eTag: eTag), of: part.number)
            }
        }
        countProgress()
        phase = .reattaching(paused: record.state == .paused)
    }

    /// Whether it waits, after a relaunch, for its earlier launch's tasks or ListParts.
    var isReattaching: Bool {
        switch phase {
        case .reattaching, .reconciling:
            true
        case .idle, .resolving, .creating, .uploading, .paused, .completing, .completingBackoff, .confirming, .aborting,
             .finished:
            false
        }
    }

    /// Takes the stall watchdog of the client whose context the upload found in the store took, armed if a part's task
    /// runs; an upload with one keeps it.
    mutating func takeStallWatchdog(_ taken: StallWatchdog, now: UInt64) {
        guard watchdog == nil else {
            return
        }
        watchdog = taken
        if parts.isRunning {
            watchdog?.arm(now: now)
        }
    }

    /// A command while it reattaches. A pause waits for the link, and stops the adopted parts' tasks and the watchdog
    /// while ListParts is in flight; a resume undoes it. A cancel aborts the upload once its parts' tasks end (T6).
    /// HeadObject, which a cancel lets decide, takes commands as after a Complete (`apply`).
    mutating func reattachCommand(_ command: TransferCommand, context: TransferMachineContext) -> [Action] {
        switch (command, phase) {
        case (.pause, .reattaching):
            phase = .reattaching(paused: true)
            return []
        case (.pause, .reconciling(paused: false)):
            watchdog?.disarm()
            phase = .reconciling(paused: true)
            return persist() + stopParts(context)
        case (.resume, .reattaching(paused: true)):
            phase = .reattaching(paused: false)
            return []
        case (.resume, .reconciling(paused: true)):
            // The parts start once ListParts is through.
            parts.resetBudgets()
            phase = .reconciling(paused: false)
            return persist() + expireStops(context)
        case (.cancel, _):
            return end(with: Self.cancelled, context)
        case (.pause, _), (.resume, _):
            return []
        }
    }

    /// The events only an upload found in the store gets.
    mutating func reattachEvent(_ event: Event, context: TransferMachineContext) -> [Action] {
        switch event {
        case .linked(let tasks):
            linked(tasks)
        case .partsListed(let listed):
            partsListed(listed)
        case .listPartsFailed(let error):
            listPartsFailed(error, context)
        default:
            // `transition` handles the rest.
            []
        }
    }
}

private extension MultipartUploadMachine {
    /// Steps 2 and 3: every part's next attempt goes past the ones seen, and a part S3 doesn't have yet adopts its
    /// latest task, unless the upload is paused.
    mutating func linked(_ tasks: LinkedTasks) -> [Action] {
        for (number, attempt) in tasks.lastAttempts {
            parts.raiseAttempt(of: number, to: attempt)
        }
        guard case .reattaching(let paused) = phase, let key else {
            return []
        }
        guard let uploadId else {
            guard !paused else {
                phase = .paused
                return []
            }
            phase = .creating(paused: false)
            return [.createUpload(createRequest(for: key))]
        }
        var actions: [Action] = []
        if !paused {
            for tag in tasks.tags.sorted(by: { $0.part < $1.part }) where tasks.current(ofPart: tag.part) == tag {
                guard parts[tag.part]?.state == .pending, let file = tasks.partFiles[tag] else {
                    continue
                }
                parts.set(.running(tag, file: file, sent: 0), of: tag.part)
                actions.append(.resumeTask(tag))
            }
        }
        phase = .reconciling(paused: paused)
        return actions + [.listParts(ListPartsRequest(key: key, target: request.target, uploadId: uploadId))]
    }

    /// Step 3's check. A part in flight is left to its task's end, and one whose task brought its ETag meanwhile keeps
    /// it: S3 may have made its answer before.
    mutating func partsListed(_ listed: [ListedPart]) -> [Action] {
        guard case .reconciling(let paused) = phase else {
            return []
        }
        let held = Dictionary(listed.map { ($0.number, $0) }, uniquingKeysWith: { _, last in last })
        let ownEnds = reattached?.uploadedWhileListing ?? []
        reattached?.uploadedWhileListing = []
        var actions: [Action] = []
        for number in 1 ... max(parts.count, 1) where !ownEnds.contains(number) {
            guard let part = parts[number] else {
                continue
            }
            // A part of another size isn't this plan's.
            let listedPart = held[number].flatMap { $0.size == nil || $0.size == part.size ? $0 : nil }
            switch (part.state, listedPart?.eTag) {
            case (.pending, let eTag?):
                parts.set(.uploaded(eTag: eTag), of: number)
                actions += persistPart(number, eTag: eTag)
            case (.uploaded(let stored), let eTag?) where eTag != stored:
                // The Complete must name S3's.
                parts.set(.uploaded(eTag: eTag), of: number)
                actions += persistPart(number, eTag: eTag)
            case (.uploaded, nil):
                parts.set(.pending, of: number)
            default:
                break
            }
        }
        countProgress()
        return actions + reconciled(paused: paused)
    }

    /// ListParts failed. S3's `NoSuchUpload` leads to step 4, whose stopped parts' ends then count for nothing; any other
    /// failure skips the check.
    mutating func listPartsFailed(_ error: Error, _ context: TransferMachineContext) -> [Action] {
        guard case .reconciling(let paused) = phase, let key else {
            return []
        }
        reattached?.uploadedWhileListing = []
        guard (error as? S3Error)?.s3ErrorCode == "NoSuchUpload" else {
            return reconciled(paused: paused)
        }
        ending = UploadMachine.map(error)
        phase = .confirming(paused: paused, cancelRequested: false)
        return stopParts(context) + [.headObject(HeadRequest(key: key, target: request.target))]
    }

    /// The check is through: the upload completes if S3 has every part, and otherwise uploads its parts, or stays paused.
    mutating func reconciled(paused: Bool) -> [Action] {
        guard !parts.allUploaded else {
            return complete()
        }
        phase = paused ? .paused : .uploading
        return []
    }
}
