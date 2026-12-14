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
///    HeadObject tells whether it completed: an object the upload made completes it with that ETag and version ID,
///    paused or not; otherwise the upload fails with S3's `NoSuchUpload`, or is cancelled if a cancel came meanwhile.
///    No abort is sent either way.
/// 5. Startup cleanup may end it with an error (`.fail`), in place of the link or later, as a cancel would. One that
///    comes while ListParts is in flight waits for its answer: the upload then completes if S3 has every part, as
///    step 3 finds, and no part's adopted task still runs, goes to step 4 if S3 no longer has the upload, and ends
///    with the error otherwise.
extension MultipartUploadMachine {
    /// The ListParts of an upload found in the store.
    struct ListPartsRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let uploadId: String
    }

    /// The HeadObject of the object an upload S3 no longer has would have made.
    struct HeadRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
    }

    /// A part S3 has, as ListParts lists it.
    struct ListedPart: Sendable, Equatable {
        let number: Int
        let eTag: String
        /// `nil` when S3 didn't give it.
        let size: Int64?
    }

    /// The object HeadObject read; each field `nil` when S3 didn't give it.
    struct HeadedObject: Sendable, Equatable {
        let eTag: String?
        let versionId: String?
        let size: Int64?
        let lastModified: Date?
    }

    /// What only an upload found in the store keeps.
    struct Reattached: Sendable {
        /// When the upload started, from its record.
        let createdAt: Date
        /// The parts whose own task brought S3's ETag while ListParts was in flight: its answer, which S3 may have made
        /// before then, doesn't override them.
        var uploadedWhileListing: Set<Int> = []
    }

    /// How much earlier than the upload's start, by the device's clock, S3 may date the object the upload made: the
    /// clock skew S3 allows a signed request.
    static let clockSkewAllowance: TimeInterval = 15 * 60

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
        reattached = Reattached(createdAt: record.createdAt)
        for part in stored.parts {
            if let eTag = part.eTag, parts[part.number]?.size == part.size {
                parts.set(.uploaded(eTag: eTag), of: part.number)
            }
        }
        countProgress()
        phase = .reattaching(paused: record.state == .paused)
    }

    /// Whether it waits, after a relaunch, for its earlier launch's tasks, ListParts or HeadObject.
    var isReattaching: Bool {
        switch phase {
        case .reattaching, .reconciling, .confirming:
            true
        case .idle, .resolving, .creating, .uploading, .paused, .completing, .aborting, .finished:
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

    /// A command while it reattaches. A pause waits for the link, stops the adopted parts' tasks and the watchdog while
    /// ListParts is in flight, and can't stop HeadObject, which decides; a resume undoes it. A cancel aborts an upload S3
    /// has once its parts' tasks end (T6), and lets HeadObject decide for one S3 no longer has, as a Complete decides a
    /// cancel while completing: the upload completes if S3 has its object, and is cancelled otherwise.
    mutating func reattachCommand(_ command: TransferCommand, context: TransferMachineContext) -> [Action] {
        switch (command, phase) {
        case (.pause, .reattaching):
            phase = .reattaching(paused: true)
            return []
        case (.pause, .reconciling(paused: false)):
            watchdog?.disarm()
            phase = .reconciling(paused: true)
            return persist() + stopParts(context, keepingCopies: true)
        case (.pause, .confirming(paused: false, cancelRequested: false)):
            phase = .confirming(paused: true, cancelRequested: false)
            return []
        case (.resume, .reattaching(paused: true)):
            phase = .reattaching(paused: false)
            return []
        case (.resume, .reconciling(paused: true)):
            // The parts start once ListParts is through.
            parts.resetBudgets()
            phase = .reconciling(paused: false)
            return persist() + expireStops(context)
        case (.resume, .confirming(paused: true, cancelRequested: false)):
            phase = .confirming(paused: false, cancelRequested: false)
            return []
        case (.cancel, .confirming):
            phase = .confirming(paused: false, cancelRequested: true)
            return []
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
            partsListed(listed, context)
        case .listPartsFailed(let error):
            listPartsFailed(error, context)
        case .objectHeaded(let object):
            objectHeaded(object)
        case .headFailed(let error):
            headFailed(error)
        case .fail(let error):
            fail(with: error, context)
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
    mutating func partsListed(_ listed: [ListedPart], _ context: TransferMachineContext) -> [Action] {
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
        return actions + reconciled(paused: paused, context)
    }

    /// ListParts failed. S3's `NoSuchUpload` leads to step 4, whose stopped parts' ends then count for nothing; any other
    /// failure skips the check.
    mutating func listPartsFailed(_ error: Error, _ context: TransferMachineContext) -> [Action] {
        guard case .reconciling(let paused) = phase, let key else {
            return []
        }
        reattached?.uploadedWhileListing = []
        guard (error as? S3Error)?.s3ErrorCode == "NoSuchUpload" else {
            return reconciled(paused: paused, context)
        }
        // HeadObject decides, as for a `.fail` while confirming, so S3's error replaces one startup cleanup gave.
        ending = UploadMachine.map(error)
        phase = .confirming(paused: paused, cancelRequested: false)
        return stopParts(context) + [.headObject(HeadRequest(key: key, target: request.target))]
    }

    /// The check is through: the upload completes if S3 has every part, and otherwise ends with the error startup
    /// cleanup gave meanwhile, stays paused, or uploads its parts and saves the record, so startup cleanup counts its
    /// age from this launch.
    mutating func reconciled(paused: Bool, _ context: TransferMachineContext) -> [Action] {
        guard !parts.allUploaded else {
            return complete()
        }
        if let ending {
            return end(with: ending, context)
        }
        guard !paused else {
            phase = .paused
            return []
        }
        phase = .uploading
        return persist()
    }

    /// Step 4. S3 has no such upload, so none is aborted.
    mutating func objectHeaded(_ object: HeadedObject) -> [Action] {
        guard case .confirming(_, let cancelRequested) = phase, let key else {
            return []
        }
        uploadId = nil
        guard made(object) else {
            return finish(.failure(cancelRequested ? Self.cancelled : ending ?? Self.cancelled))
        }
        transferred = max(transferred, attributes.size)
        let item = S3Item(
            path: key,
            size: attributes.size,
            eTag: object.eTag,
            contentType: request.contentType,
            metadata: request.metadata,
            versionId: object.versionId
        )
        self.item = item
        return finish(.success(.upload(S3UploadResult(item: item))))
    }

    /// Whether the upload made `object`: its ETag names as many parts, it has the file's size, and S3 made it no earlier
    /// than the upload started, give or take `clockSkewAllowance`. Another upload of the key, such as an earlier one of
    /// as many parts, isn't taken for it.
    func made(_ object: HeadedObject) -> Bool {
        guard let eTag = object.eTag, eTag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).hasSuffix("-\(parts.count)"),
              object.size == attributes.size, let lastModified = object.lastModified, let reattached else {
            return false
        }
        return lastModified >= reattached.createdAt.addingTimeInterval(-Self.clockSkewAllowance)
    }

    /// HeadObject failed, so whether the upload completed isn't known: it fails with S3's `NoSuchUpload`, or is
    /// cancelled if a cancel came meanwhile.
    mutating func headFailed(_ error: Error) -> [Action] {
        guard case .confirming(_, let cancelRequested) = phase else {
            return []
        }
        uploadId = nil
        return finish(.failure(cancelRequested ? Self.cancelled : ending ?? UploadMachine.map(error)))
    }

    /// Startup cleanup ends the upload with `error` as a cancel would: with its abort, once its parts' tasks have ended
    /// (T6), or once the Create in flight comes back (T8). While ListParts is in flight, `error` waits for its answer,
    /// which decides as `reconciled(paused:_:)` says, so an upload S3 has every part of, as step 3 finds, completes
    /// whichever comes first, unless a part's adopted task still runs when the later one comes. A Complete or a
    /// HeadObject in flight decides instead, since S3 then has every part or no upload, and an upload already ending
    /// keeps its own error.
    mutating func fail(with error: S3Error, _ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .idle, .resolving:
            return finish(.failure(error))
        case .creating:
            ending = error
            phase = .aborting(awaitingCreate: true)
            return persist(state: .failed, error: error)
        case .reconciling:
            ending = error
            return []
        case .uploading, .paused, .reattaching:
            return end(with: error, context)
        case .completing, .confirming, .aborting, .finished:
            return []
        }
    }
}
