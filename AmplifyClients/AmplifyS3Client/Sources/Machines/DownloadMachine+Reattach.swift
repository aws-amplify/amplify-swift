//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - After a relaunch

extension DownloadMachine {
    /// A download to a local file that an earlier launch saved unfinished as `record`, to go on with in `target`'s
    /// bucket: with its key, local file, range, acceleration and pinned `ETag`. A paused one stays paused, with its resume
    /// data; any other waits for its earlier launch's tasks. `nil` for a record of anything else.
    init?(reattaching record: TransferRecord, target: BucketTarget) {
        guard record.kind == .downloadFile, !record.isTerminal, let destination = record.destination else {
            return nil
        }
        self.init(
            id: record.id,
            path: .fromString(record.key),
            target: target,
            accelerate: record.useAccelerateEndpoint,
            range: record.bytesRange,
            destination: .file(destination)
        )
        key = record.key
        eTag = record.eTag
        if record.state == .paused {
            resumeData = record.resumeData
            phase = .paused
        } else {
            phase = .reattaching(paused: false)
        }
    }

    /// Adopts the task of the latest attempt if the session still has it, or reported its end; otherwise starts the next
    /// attempt, past every one seen, from its first byte with `If-Match` on the pinned `ETag`, and saves the record, so
    /// startup cleanup counts its age from this launch. A pause meanwhile then applies. A paused download with resume
    /// data adopts nothing. One without adopts that task only to pause it again: its pause may have found the task
    /// finished, or not reached it before the app went away, so a 2xx the task reports completes the download (T7), and
    /// a task still running gives its resume data.
    mutating func linked(_ tasks: LinkedTasks, context: TransferMachineContext) -> [TransferAction] {
        attempt = max(attempt, tasks.lastAttempts[0] ?? 0)
        if phase == .paused, resumeData == nil, let tag = tasks.current(ofPart: 0) {
            phase = .pausing(tag, resumes: false)
            return [.resumeTask(tag), .pauseTask(tag)]
        }
        guard case .reattaching(let paused) = phase else {
            return []
        }
        var actions: [TransferAction]
        if let tag = tasks.current(ofPart: 0) {
            // It may have been made from resume data, so its response is checked as such a task's is.
            phase = .running(tag, fromResumeData: eTag != nil)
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

    /// Startup cleanup ends the download with `error`, as a cancel ends it: at once, but while its staged file is moved,
    /// which ends it as the move does.
    mutating func end(with error: S3Error) -> [TransferAction] {
        if case .moving = phase {
            return []
        }
        // The coordinator cancels the transfer's tasks.
        return finish(.failure(error))
    }
}
