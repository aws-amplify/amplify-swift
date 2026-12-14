//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - After a relaunch

extension UploadMachine {
    /// An upload that an earlier launch saved unfinished in `stored`, to go on with in `target`'s bucket: an
    /// `uploadFile`'s of the app's file, or an `uploadData`'s of the client's staged copy, which it still owns. Its key,
    /// request and the file's size and modification date are the record's. Since the upload's stall timeout isn't
    /// saved, it has no stall watchdog until it takes a client's context, with that client's. A record with a part size
    /// is a multipart upload's, which `multipart` goes on with. Otherwise a paused one stays paused, and any other waits
    /// for its earlier launch's tasks; either checks the file against the record before its next attempt. `nil` for a
    /// record of anything else, or without its file's attributes.
    init?(reattaching stored: StoredTransfer, target: BucketTarget) {
        let record = stored.record
        guard record.kind == .uploadFile || record.kind == .uploadData, !record.isTerminal, let source = record.source,
              let size = record.size, let modified = record.sourceModificationDate else {
            return nil
        }
        let attributes = UploadSource.Attributes(size: size, modificationDate: modified)
        let request = Request(
            target: target,
            contentType: record.contentType ?? Self.defaultContentType,
            metadata: record.metadata,
            accelerate: record.useAccelerateEndpoint,
            serverSideEncryption: record.serverSideEncryption
        )
        // The record has the route, so the threshold and the part size that chose it are not read again.
        self.init(
            id: record.id,
            path: .fromString(record.key),
            local: source,
            request: request,
            kind: record.kind,
            multipartUploadThreshold: size,
            multipartUploadPartSize: record.partSize ?? PartPlan.minimumPartSize
        )
        self.attributes = attributes
        key = record.key
        if let partSize = record.partSize {
            guard let multipart = MultipartUploadMachine(
                reattaching: stored,
                local: source,
                attributes: attributes,
                request: request,
                partSize: partSize
            ) else {
                return nil
            }
            self.multipart = multipart
            phase = .multipart
        } else {
            needsSourceCheck = true
            phase = record.state == .paused ? .paused : .reattaching(paused: false)
        }
    }

    /// Adopts the task of the latest attempt if the session still has it, or reported its end; otherwise starts the next
    /// attempt, past every one seen, with the check of the local file, and saves the record, so startup cleanup counts
    /// its age from this launch. A pause meanwhile then applies. A paused upload adopts nothing.
    mutating func linked(_ tasks: LinkedTasks, context: TransferMachineContext) -> [TransferAction] {
        attempt = max(attempt, tasks.lastAttempts[0] ?? 0)
        guard case .reattaching(let paused) = phase else {
            return []
        }
        var actions: [TransferAction]
        if let tag = tasks.current(ofPart: 0) {
            phase = .running(tag)
            watchdog?.arm(now: context.now)
            actions = [.resumeTask(tag)]
        } else {
            // A pause meanwhile saves the record itself.
            actions = paused ? beginAttempt() : beginAttemptAndPersist()
        }
        if paused {
            actions += transition(.command(.pause), context: context)
        }
        return actions
    }

    /// Takes the stall watchdog of the client whose context it took, armed if its task, or a part's, runs; an upload
    /// with one keeps it.
    mutating func takeStallWatchdog(_ taken: StallWatchdog, now: UInt64) {
        guard multipart == nil else {
            multipart?.takeStallWatchdog(taken, now: now)
            return
        }
        guard watchdog == nil else {
            return
        }
        watchdog = taken
        if case .running = phase {
            watchdog?.arm(now: now)
        }
    }

    /// The check of the local file: the attempt goes on if it has the record's attributes; the upload fails with
    /// `S3Error.localFile` if it changed, or failed its checks, as one that is missing does.
    mutating func verify(_ event: TransferEvent) -> [TransferAction] {
        switch event {
        case .fileInspected(let attributes) where attributes == self.attributes:
            needsSourceCheck = false
            return beginAttempt()
        case .fileInspected:
            return finish(.failure(UploadSource.failure(UploadSource.Failure.changed, of: kind)))
        case .inspectFailed(let error):
            return finish(.failure(UploadSource.failure(error, of: kind)))
        default:
            // No path is resolved while it checks.
            return []
        }
    }
}
