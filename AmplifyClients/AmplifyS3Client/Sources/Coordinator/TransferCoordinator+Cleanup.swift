//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Startup cleanup (§5.9): once per coordinator, what earlier launches, or earlier coordinators of the scope, left in a
/// store that holds its file. It never fails, for its age, a transfer that is paused, runs a task or has an upload ID:
/// ListParts, HeadObject and the file check decide such an upload (Q18). It fails one for its file only if the file
/// changed, or is missing and the upload isn't a paused `uploadFile` one, which its resume checks again, and never a
/// multipart upload that ListParts finds S3 has every part of, or, if ListParts fails, whose every part's ETag is
/// stored, unless a part's adopted task still runs once ListParts has answered and the file check has failed.
///
/// - **At the link.** A loaded transfer that isn't paused, has no upload ID, adopts no task and was last written more
///   than `staleAge` ago fails with `S3Error.transfer` instead of starting over. It has no upload in S3, so nothing is
///   aborted. On a session that keeps an earlier launch's tasks, whose end of such a task may come only after it has
///   stopped listing it, only a multipart upload fails so: any other starts over, and that task's late end is dropped.
///   A transfer that starts over after a relaunch writes its record; one that only goes on with an adopted task writes
///   nothing.
/// - **Once a client's context is available** after the link, as `context(for:)` takes one, it starts:
///   1. A finished multipart upload's record that is still to be aborted, delivered or not, has its upload aborted, at
///      most one abort per upload ID (T4) and `cleanupAbortLimit` at once. Once the abort clears, S3 has no such
///      upload, or S3 refuses it with `AccessDenied`, as without `s3:AbortMultipartUpload`, a delivered record goes and
///      an undelivered one loses its upload ID, `undelivered`'s entry with it. An abort that fails otherwise leaves the
///      record as it is, for a later launch, unless it was last written more than `staleAge` ago: it is then settled
///      too, and the bucket's lifecycle rule is left to remove the parts.
///   2. A finished record no handle got, last written more than `staleAge` ago, goes, after its abort if it has one, and
///      `listTransfers` no longer returns it.
///   3. Each loaded upload's local file, a paused one's included, is checked on the blocking-I/O queue: an upload whose
///      file is missing, is another file, or has another size or modification date than its record, fails with
///      `S3Error.localFile`, as its own check would when it next read the file. A paused `uploadFile` upload whose file
///      is missing stays paused: its resume fails it if the file is still missing then. A multipart upload whose
///      ListParts is in flight waits for its answer: one S3 no longer has is left to HeadObject, and any other
///      completes, which needs no file, if S3 lists every part, or, if ListParts fails, every part's ETag is stored,
///      and no part's adopted task still runs. One whose Complete or HeadObject is in flight is left to it.
///   4. The scope's staging directory, and no other, is listed on the blocking-I/O queue, and its lock is checked once
///      the listing is through: while another coordinator holds it, as one of another process may, nothing is deleted.
///      Otherwise each entry is deleted but the files of the transfers that are live, checked once the listing is
///      through, so a transfer submitted meanwhile keeps its file, and the files a task being made sends. A result kept
///      in `undelivered` needs none: its own file went as it was delivered. An entry whose name isn't a staged file's
///      is deleted too, and so, beside each loaded download's local file, is the copy across volumes a killed download
///      left (`DownloadDestination.crossVolumeCopy(of:beside:)`), a file only.
/// - Its logs give counts only. A store write that fails is the writer's to log; it fails nothing.
///
/// A memory-only store and an app extension's coordinator skip it, as they skip reattach, and a store that can't be
/// read skips it until a later read gives its records. It runs once: a coordinator that lives on past `staleAge`
/// doesn't run it again, and its successor runs its own.
extension TransferCoordinator {
    /// How far startup cleanup has come.
    enum Cleanup {
        /// Not due: the store's records aren't applied yet, or there was nothing to reattach to.
        case idle
        /// Due once the session's tasks are linked and a client's context is available.
        case due(CleanupWork)
        /// Started; the staging directory's sweep, which also deletes `leftoverCopies`, is still to come.
        case started(leftoverCopies: [URL])
        /// Its sweep is through. It doesn't run again.
        case done
    }

    /// What startup cleanup acts on besides the transfers the coordinator runs: what the store held when it was read.
    struct CleanupWork {
        /// The finished records: those `undelivered` keeps, and those it doesn't, as a delivered one still to be
        /// aborted, one past `undeliveredLimit` or one without a result to give.
        var finished: [FinishedRecord] = []
        /// The loaded uploads, whose local files it checks.
        var uploads: [TransferID] = []
        /// Where each loaded download, finished or not, makes its copy across volumes, which a killed one leaves.
        var leftoverCopies: [URL] = []
    }

    /// A finished record the store held.
    struct FinishedRecord {
        let record: TransferRecord
        /// Whether `undelivered` keeps it for `listTransfers`.
        let isKept: Bool
    }

    /// A finished record whose multipart upload startup cleanup aborts.
    struct FinishedAbort {
        let record: TransferRecord
        /// Whether `undelivered` keeps it, until a list hands it out.
        let isKept: Bool
        /// Whether the record goes once the abort clears; otherwise it loses its upload ID.
        let removes: Bool
    }

    /// An abort of startup cleanup's that waits its turn.
    struct QueuedAbort {
        let request: MultipartUploadMachine.AbortRequest
        let context: ServiceContext
    }

    /// How many days a record may go unwritten before startup cleanup takes it as stale (Q18).
    static let staleDays = 7

    /// `staleDays` in seconds, by `TransferClock.date()`: a record last written longer ago is stale, and one written
    /// exactly this long ago isn't.
    static let staleAge = TimeInterval(staleDays * 86_400)

    /// How many of startup cleanup's aborts are in flight at once, at most; the rest wait their turn, so a store full of
    /// them doesn't hold up the client's other requests.
    static let cleanupAbortLimit = 4

    // MARK: - At the load and at the link

    /// Keeps what startup cleanup acts on of `records`, the store's, each unfinished one `reattach(_:)` couldn't
    /// rebuild as its failed copy, once `reattach(_:)` has applied them; but for the records of `takenIn`, the
    /// transfers taken in before the load, which those transfers settle.
    func prepareCleanup(_ records: [TransferRecord], skipping takenIn: Set<TransferID>) {
        var work = CleanupWork()
        for record in records where !takenIn.contains(record.id) {
            if record.kind == .downloadFile, let destination = record.destination {
                work.leftoverCopies.append(DownloadDestination.crossVolumeCopy(of: record.id, beside: destination))
            }
            if awaitingLink.contains(record.id) {
                if record.kind != .downloadFile {
                    work.uploads.append(record.id)
                }
                continue
            }
            // Nothing reads a finished record's staged copy again, so the sweep deletes it.
            if record.isTerminal {
                work.finished.append(FinishedRecord(record: record, isKept: undelivered[record.id] != nil))
            }
        }
        cleanup = .due(work)
    }

    /// The error loaded transfer `id` fails with in place of `.linked(tasks)`: a stale one's, which isn't paused, has
    /// no upload ID, adopts none of `tasks` and was last written more than `staleAge` ago; `nil` for any other, which
    /// links. A task that ended while the app was gone counts only if the session listed it, or reported its end before
    /// the listing, an order Apple doesn't document; a stale transfer's later end is dropped. On a session that
    /// `keepsEarlierLaunchesTasks`, whose earlier task may end only after the listing, only a multipart upload can be
    /// stale: any other starts over.
    func staleFailure(of id: TransferID, linking tasks: LinkedTasks, keepsEarlierLaunchesTasks: Bool) -> S3Error? {
        // A multipart upload S3 may still hold is left to ListParts and the file check.
        guard let entry = transfers[id], let record = entry.record, record.state != .paused, record.uploadId == nil,
              !keepsEarlierLaunchesTasks || record.partSize != nil else {
            return nil
        }
        let context = TransferMachineContext(now: environment.clock.now(), date: environment.clock.date(), retryPolicy: environment.retryPolicy)
        guard context.date.timeIntervalSince(record.updatedAt) > Self.staleAge, !entry.machine.adopts(tasks, context: context) else {
            return nil
        }
        return Self.staleFailure(of: record)
    }

    /// `S3Error.transfer` for stale `record`'s transfer, which has nothing in S3 to resume or abort.
    static func staleFailure(of record: TransferRecord) -> S3Error {
        let kind = record.kind == .downloadFile ? "download" : "upload"
        return .transfer("The \(kind) had not run for more than \(staleDays) days, so it was stopped.", "Start the \(kind) again.")
    }

    // MARK: - Once a client's context is available

    /// Starts startup cleanup, once, if it is due, the session's tasks are linked and a client's context is available:
    /// at the link, or at the bind it waits for.
    func startCleanupIfDue() {
        guard phase == .live, reattach == .done, case .due(let work) = cleanup, let context = availableContext else {
            return
        }
        cleanup = .started(leftoverCopies: work.leftoverCopies)
        let now = environment.clock.date()
        var aborts = 0
        var removals = 0
        for finished in work.finished {
            let cleaned = clean(finished, now: now, with: context)
            aborts += cleaned.aborts ? 1 : 0
            removals += cleaned.removes ? 1 : 0
        }
        launchCleanupAborts()
        let sources = work.uploads.compactMap(checkedSource(of:))
        if !sources.isEmpty {
            launch(.cleanup(.checkSources(sources)))
        }
        launch(.cleanup(.listStaging(environment.stagingDirectory(scope), stagingLock)))
        log("starts its cleanup: \(aborts) finished transfers' multipart uploads to abort, \(removals) finished transfers no list "
            + "had for more than \(Self.staleDays) days to remove, and \(sources.count) uploads' local files to check.")
    }

    /// Aborts `finished`'s multipart upload if it is still to be aborted, and removes the record if it went undelivered
    /// for more than `staleAge`, after the abort, and at once from `undelivered`. A kept one a list has handed out since
    /// is delivered: the list removed its record, or marked it delivered to wait for its abort.
    private func clean(_ finished: FinishedRecord, now: Date, with context: ServiceContext) -> (aborts: Bool, removes: Bool) {
        let id = finished.record.id
        let kept = undelivered[id]
        let isDelivered = finished.record.delivered || (finished.isKept && kept == nil)
        let record = kept?.record ?? finished.record
        let isStale = !isDelivered && now.timeIntervalSince(record.updatedAt) > Self.staleAge
        if isStale {
            undelivered[id] = nil
        }
        guard record.hasPendingAbort else {
            if isStale {
                _ = enqueue(.delete, of: id)
            }
            return (false, isStale)
        }
        abortUpload(of: FinishedAbort(record: record, isKept: kept != nil && !isStale, removes: isDelivered || isStale), with: context)
        return (true, isStale)
    }

    /// Queues the abort of `finished`'s upload with `context`, unless an earlier record has (T4); the record waits for
    /// it either way.
    private func abortUpload(of finished: FinishedAbort, with context: ServiceContext) {
        guard let uploadId = finished.record.uploadId else {
            return
        }
        if cleanupAborts[uploadId] == nil {
            let request = MultipartUploadMachine.AbortRequest(key: finished.record.key, target: scope.target, uploadId: uploadId)
            queuedCleanupAborts.append(QueuedAbort(request: request, context: context))
        }
        cleanupAborts[uploadId, default: []].append(finished)
    }

    /// Sends the queued aborts, in order, while fewer than `cleanupAbortLimit` of startup cleanup's are in flight. One
    /// whose records an abort a transfer sent has settled is dropped, and one a transfer has in flight isn't sent again
    /// (T4): its records wait for that one.
    private func launchCleanupAborts() {
        while cleanupAbortsInFlight.count < Self.cleanupAbortLimit, let next = queuedCleanupAborts.popFirst() {
            let uploadId = next.request.uploadId
            guard cleanupAborts[uploadId] != nil, abortsInFlight.insert(uploadId).inserted else {
                continue
            }
            cleanupAbortsInFlight.insert(uploadId)
            launch(.multipart(.abort(next.request, next.context)))
        }
    }

    /// Settles the finished records whose upload's abort ended with `answer`, after sending the next queued abort if it
    /// was one of startup cleanup's: all of them once it clears or S3 refuses it, and once it fails otherwise, those
    /// last written more than `staleAge` ago, whose abort it gives up on; the rest stay as they are, upload ID and all,
    /// for a later launch.
    func cleanupAbortEnded(_ uploadId: String, _ answer: AbortAnswer) {
        if cleanupAbortsInFlight.remove(uploadId) != nil {
            launchCleanupAborts()
        }
        guard let ended = cleanupAborts.removeValue(forKey: uploadId) else {
            return
        }
        let now = environment.clock.date()
        let settled = answer == .failed ? ended.filter { now.timeIntervalSince($0.record.updatedAt) > Self.staleAge } : ended
        settled.forEach(settle)
        if answer == .failed, !settled.isEmpty {
            warn("gives up on the abort of a multipart upload that has failed for more than \(Self.staleDays) days, which "
                + "\(settled.count) records named; its parts stay until the bucket's lifecycle rule removes them.")
        }
    }

    /// Lets `finished`'s record go of its upload. One that `removes` goes, and so does a kept one a list has handed out
    /// since; any other loses its upload ID, and a kept one's entry is written with it, so a list's write follows it.
    private func settle(_ finished: FinishedAbort) {
        let id = finished.record.id
        let kept = undelivered[id]
        if finished.removes || (finished.isKept && kept == nil) {
            _ = enqueue(.delete, of: id)
        } else if finished.isKept, let kept {
            let record = writeWithoutUploadId(kept.record, after: kept.revision)
            undelivered[id] = UndeliveredTransfer(
                record: record,
                outcome: kept.outcome,
                final: kept.final,
                revision: record.revision,
                sequence: kept.sequence
            )
        } else {
            _ = writeWithoutUploadId(finished.record, after: finished.record.revision)
        }
    }

    /// Writes `record` again without its upload ID at the revision after `revision`, and returns what it wrote.
    private func writeWithoutUploadId(_ record: TransferRecord, after revision: Int64) -> TransferRecord {
        var record = record
        record.uploadId = nil
        record.revision = revision + 1
        record.updatedAt = environment.clock.date()
        _ = enqueue(.upsert(record), of: record.id)
        return record
    }

    /// The check of loaded upload `id`'s local file against its record; `nil` once it has finished.
    private func checkedSource(of id: TransferID) -> CheckedSource? {
        guard let entry = transfers[id], entry.outcome == nil, let record = entry.record, let file = record.source,
              let size = record.size, let modified = record.sourceModificationDate, let inode = record.sourceInode else {
            return nil
        }
        let attributes = UploadSource.Attributes(size: size, modificationDate: modified, inode: inode)
        let waitsForResume = record.state == .paused && record.kind == .uploadFile
        return CheckedSource(transfer: id, kind: record.kind, file: file, attributes: attributes, waitsForResume: waitsForResume)
    }

    // MARK: - The file work's results

    /// Applies what startup cleanup's file work found.
    func applyCleanup(_ outcome: CleanupOutcome) {
        switch outcome {
        case .sourcesChecked(let failures):
            var found = 0
            // A transfer that is gone, or has finished, has nothing to fail.
            for failure in failures where transfers[failure.transfer].map({ $0.outcome == nil }) ?? false {
                step(.fail(failure.error), for: failure.transfer, now: environment.clock.now())
                // As after a cancel, a CreateMultipartUpload that waits for a context is never sent.
                cancelEffectsWaitingForContext(of: failure.transfer)
                found += 1
            }
            log("found \(found) unfinished uploads of its store whose local file is missing or changed.")
        case .stagingListed(let names, let isShared):
            sweep(names, isShared: isShared)
        }
    }

    /// Deletes each entry of the staging directory, of `names`, that no transfer needs, checked against the transfers as
    /// they stand now, after the listing; none if `isShared`, since another coordinator may be using them, or the lock
    /// that tells couldn't be taken.
    private func sweep(_ names: [String], isShared: Bool) {
        guard case .started(let leftoverCopies) = cleanup else {
            return
        }
        cleanup = .done
        guard !isShared else {
            log("leaves the \(names.count) entries of its staging directory alone: another coordinator of its bucket, as one of "
                + "another process, may be using them, or the directory could not be locked.")
            return
        }
        let staging = environment.stagingDirectory(scope)
        // A task being made from one of them sends it; its removal waits for the task.
        let sending = Set(startingUploadFiles.values.map(\.lastPathComponent))
        var deleted = 0
        for name in names where !sending.contains(name) {
            if let id = StagingDirectory.transfer(ofFileNamed: name), transfers[id] != nil {
                continue
            }
            blockingIO.remove(staging.url.appendingPathComponent(name, isDirectory: false))
            deleted += 1
        }
        // The queue runs a download's copy across volumes as one step, so this never cuts a live one.
        leftoverCopies.forEach(blockingIO.removeFile)
        log("deleted \(deleted) of the \(names.count) entries of its staging directory, which no transfer needs, and any copy "
            + "across volumes a killed download left beside the local file of \(leftoverCopies.count) loaded downloads.")
    }

    // MARK: - The file work

    /// Runs startup cleanup's `effect` on `blockingIO`, off the cooperative pool, and returns its one result.
    nonisolated static func perform(_ effect: CleanupEffect, on blockingIO: BlockingIO) async -> EffectOutcome {
        switch effect {
        case .checkSources(let sources):
            let failures = (try? await blockingIO.run { sources.compactMap { $0.check() } }) ?? []
            return .cleanup(.sourcesChecked(failures))
        case .listStaging(let staging, let lock):
            let listed = try? await blockingIO.run { () -> CleanupOutcome in
                let names = staging.entries()
                // Only now: a coordinator that staged a listed file holds the lock from before it did.
                return .stagingListed(names, isShared: !lock.isSoleHolder())
            }
            return .cleanup(listed ?? effect.nothingFound)
        }
    }
}
