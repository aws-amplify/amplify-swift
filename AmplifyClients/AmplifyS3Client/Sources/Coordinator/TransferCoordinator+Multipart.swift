//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// What the coordinator does for multipart uploads beyond what every transfer gets, and the guard on every upload's
/// staged files.
///
/// - **Part slots.** One cap, `partSlotLimit`, holds across the coordinator's multipart uploads: a part holds a slot
///   from its copy until its task ends, and `settle` grants the free ones after every input, visiting only the uploads
///   that may want or hold one (`partSlotUsers`).
/// - **Stopped tasks.** A task the machine stops still reports its end to it, whatever it is (T6).
/// - **Staged files.** A part's copy is staged in the scope's staging directory, as are `uploadData`'s bytes. Either,
///   once an upload task is being made from it, is removed only after every task being made from it is made or
///   refused: a background session raises for an upload of a missing file.
/// - **The abort (T4).** See `TransferCoordinator+Abort.swift`.
extension TransferCoordinator {
    // MARK: - Actions

    /// Carries out a multipart upload's action that launches no effect; a part's write is dated `date`.
    func carryOutMultipart(_ action: TransferAction, for id: TransferID, date: Date) {
        switch action {
        case .stopTask(let tag):
            stopTask(tag)
        case .removeFile(let file):
            removeFile(file)
        case .persistPart(let part):
            persistPart(part, for: id, date: date)
        case .abortUpload(let request):
            requestAbort(request, for: id)
        default:
            // `carryOut` carries out the rest.
            break
        }
    }

    /// Launches the multipart upload's effect that `action`, of transfer `id`, asks for.
    func launchMultipartEffect(of action: TransferAction, for id: TransferID) {
        switch action {
        case .createUpload(let request):
            // A cancel waits for its result (T8); one that comes before it is sent ends the upload at once.
            launch(for: id, ifCancelled: .multipart(.createFailed(id, MultipartUploadMachine.cancelled))) {
                .multipart(.create(id, request, $0))
            }
        case .slicePart(let tag, let slice):
            launch(.multipart(.slice(tag, slice, staging)))
        case .presignPart(let tag, let request):
            launch(for: id) { .multipart(.presignPart(tag, request, $0)) }
        case .completeUpload(let request):
            launch(for: id) { .multipart(.complete(id, request, $0)) }
        case .listParts(let request):
            launch(for: id) { .multipart(.listParts(id, request, $0)) }
        case .headObject(let request):
            // It follows a Complete, ListParts or part presign that took the context, so it never waits for one.
            launch(for: id) { .multipart(.head(id, request, $0)) }
        default:
            // `launchEffect` launches the rest.
            break
        }
    }

    /// Cancels `tag`'s running task and keeps it as stopping, so its completion, whatever it is, reaches the machine.
    private func stopTask(_ tag: TaskTag) {
        guard let task = transfers[tag.transfer]?.liveTasks.removeValue(forKey: tag) else {
            return
        }
        transfers[tag.transfer]?.stoppingTasks[tag] = task
        task.cancel()
    }

    /// Deletes a staged file, a part's copy or `uploadData`'s bytes, on the blocking-I/O queue, or once every task being
    /// made from it is made or refused.
    func removeFile(_ file: URL) {
        guard !startingUploadFiles.values.contains(file) else {
            deferredRemovals.insert(file)
            return
        }
        blockingIO.remove(file)
    }

    /// Whether the copy of `tag`'s part is still wanted: its transfer hasn't ended, and its machine still waits for it.
    func wantsCopy(for tag: TaskTag) -> Bool {
        guard let entry = transfers[tag.transfer], entry.outcome == nil, entry.machine.wantsCopy(for: tag) else {
            return false
        }
        wantedCopySteps += 1
        return true
    }

    /// Forgets the file of the upload task `outcome` made or refused, and returns it if its removal waited for its tasks
    /// and this was the last one being made from it.
    func releaseStartingFile(of outcome: EffectOutcome) -> URL? {
        let tag: TaskTag
        switch outcome {
        case .taskCreated(let made, _):
            tag = made
        case .taskFailed(let refused, _):
            tag = refused
        default:
            return nil
        }
        guard let file = startingUploadFiles.removeValue(forKey: tag), !startingUploadFiles.values.contains(file) else {
            return nil
        }
        return deferredRemovals.remove(file)
    }

    /// Enqueues a write of `part` at the transfer's next revision, which dates the transfer's record `date`, as startup
    /// cleanup reads a record's age, unless the transfer isn't persisted or the coordinator is draining.
    private func persistPart(_ part: PartRecord, for id: TransferID, date: Date) {
        guard part.transferID == id, let entry = transfers[id], entry.isPersisted, phase == .live else {
            return
        }
        let revision = entry.revision + 1
        if enqueue(.part(part, revision: revision, updatedAt: date), of: id) {
            transfers[id]?.revision = revision
            transfers[id]?.record?.updatedAt = date
        }
    }

    // MARK: - Part slots

    /// Grants each free part slot to the upload that wants one and holds fewest, then the earliest taken in, until the
    /// coordinator's uploads hold `partSlotLimit`. A lone upload so runs that many parts, and as parts end, the slots
    /// even out between uploads.
    func grantPartSlots() {
        guard phase == .live else {
            return
        }
        partSlotUsers = partSlotUsers.filter { transfers[$0].map { $0.outcome == nil } ?? false }
        while partSlotsHeld < Self.partSlotLimit, let id = nextPartSlotHolder() {
            let held = transfers[id]?.machine.partSlots ?? 0
            step(.slotGranted, for: id, now: environment.clock.now())
            if let entry = transfers[id], entry.outcome == nil, entry.machine.partSlots <= held {
                // A machine that wants a slot starts a part with it; one that didn't would be granted slots for ever.
                log("transfer \(id.stringValue) took no part slot it wanted.")
                return
            }
        }
    }

    /// The part slots the coordinator's unfinished uploads hold, a paused one's included.
    var partSlotsHeld: Int {
        partSlotUsers.reduce(0) { held, id in
            guard let entry = transfers[id], entry.outcome == nil else {
                return held
            }
            return held + entry.machine.partSlots
        }
    }

    private func nextPartSlotHolder() -> TransferID? {
        var next: (order: (slots: Int, sequence: UInt64), id: TransferID)?
        for id in partSlotUsers {
            partSlotVisits += 1
            guard let entry = transfers[id], entry.outcome == nil, entry.machine.wantsPartSlot else {
                continue
            }
            let order = (slots: entry.machine.partSlots, sequence: entry.sequence)
            if next.map({ order < $0.order }) ?? true {
                next = (order, entry.id)
            }
        }
        return next?.id
    }

    // MARK: - Effects

    /// Runs `effect` off the actor and returns its one result.
    nonisolated static func perform(_ effect: MultipartEffect, on coordinator: TransferCoordinator) async -> EffectOutcome {
        switch effect {
        case .create(let id, let request, let context):
            await create(request, for: id, with: context)
        case .slice(let tag, let slice, let staging):
            await copy(slice, for: tag, into: staging, on: coordinator)
        case .presignPart(let tag, let request, let context):
            await presignPart(request, for: tag, with: context)
        case .complete(let id, let request, let context):
            await complete(request, for: id, with: context)
        case .abort(let request, let context):
            await abort(request, with: context)
        case .listParts(let id, let request, let context):
            await listParts(request, for: id, with: context)
        case .head(let id, let request, let context):
            await head(request, for: id, with: context)
        }
    }

    private nonisolated static func create(
        _ request: MultipartUploadMachine.CreateRequest,
        for id: TransferID,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            let output = try await ClientCore.perform(MultipartEffect.createAction) {
                try await context.client(for: request.target).createMultipartUpload(input: request.input)
            }
            guard let uploadId = output.uploadId, !uploadId.isEmpty else {
                return .multipart(.createFailed(id, MultipartEffect.missingUploadId))
            }
            // The request's key, not S3's answer's: the abort of a Create result outside `creating` names it.
            return .multipart(.created(id, key: request.key, uploadId: uploadId))
        } catch {
            return .multipart(.createFailed(id, error))
        }
    }

    /// Copies the part to its attempt's file on the blocking-I/O queue, a step at a time, so the bucket's other file work
    /// runs between steps. Before each step it asks whether the machine still wants the copy, and one it no longer
    /// wants stops there: its outcome is stale. The last step checks the source's attributes. A copy that fails or
    /// stops leaves no file.
    private nonisolated static func copy(
        _ slice: MultipartUploadMachine.PartSlice,
        for tag: TaskTag,
        into staging: StagingDirectory,
        on coordinator: TransferCoordinator
    ) async -> EffectOutcome {
        let file = staging.partFile(for: tag)
        var copied: Int64 = 0
        do {
            repeat {
                guard await coordinator.wantsCopy(for: tag) else {
                    coordinator.blockingIO.remove(file)
                    return .multipart(.sliceFailed(tag, MultipartUploadMachine.cancelled))
                }
                let start = copied
                copied = try await coordinator.blockingIO.run {
                    if start == 0 {
                        try UploadSource.staged { try staging.create() }
                    }
                    return try UploadSource.copyStep(of: slice, from: start, to: file)
                }
            } while copied < slice.length
            return .multipart(.sliced(tag, file))
        } catch {
            return .multipart(.sliceFailed(tag, error))
        }
    }

    private nonisolated static func presignPart(
        _ request: MultipartUploadMachine.PartRequest,
        for tag: TaskTag,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            let url = try await ClientCore.perform("presign the transfer request") {
                try await context.presigner.partURL(for: request, seconds: presignedURLLifetime)
            }
            return .presigned(tag, url)
        } catch {
            return .presignFailed(tag, error)
        }
    }

    private nonisolated static func complete(
        _ request: MultipartUploadMachine.CompleteRequest,
        for id: TransferID,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            let output = try await ClientCore.perform(MultipartEffect.completeAction) {
                try await MultipartEffect.completed(context.client(for: request.target).completeMultipartUpload(input: request.input))
            }
            return .multipart(.completed(id, eTag: output.eTag, versionID: output.versionId))
        } catch {
            return .multipart(.completeFailed(id, error))
        }
    }

    /// Aborts the upload. Any `.notFound`, S3's `NoSuchUpload` or `NoSuchBucket` or a 404 without a code, means S3 has
    /// no such upload, aborted or completed already, which clears the abort too.
    private nonisolated static func abort(
        _ request: MultipartUploadMachine.AbortRequest,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            _ = try await ClientCore.perform(MultipartEffect.abortAction) {
                try await context.client(for: request.target).abortMultipartUpload(input: request.input)
            }
            return .multipart(.aborted(uploadId: request.uploadId))
        } catch {
            if case .notFound = error as? S3Error {
                return .multipart(.aborted(uploadId: request.uploadId))
            }
            return .multipart(.abortFailed(uploadId: request.uploadId, error))
        }
    }

    /// Reads the headers of the object the upload would have made. The size is the response's own Content-Length, as
    /// getProperties reads it: the SDK's `Int` loses 2 GiB or more on arm64_32.
    private nonisolated static func head(
        _ request: MultipartUploadMachine.HeadRequest,
        for id: TransferID,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            let recorder = HeadObjectRecorder()
            let output = try await ClientCore.perform(MultipartEffect.headAction) {
                try await HeadObjectRecorder.$current.withValue(recorder) {
                    try await context.client(for: request.target).headObject(input: request.input)
                }
            }
            // A service client that runs no interceptor, such as a test's, records nothing; its output is used then.
            let size = if let recorded = recorder.headers { recorded.size } else { output.contentLength.map(Int64.init) }
            let object = MultipartUploadMachine.HeadedObject(
                eTag: output.eTag,
                versionID: output.versionId,
                size: size,
                lastModified: output.lastModified
            )
            return .multipart(.headed(id, object))
        } catch {
            return .multipart(.headFailed(id, error))
        }
    }
}
