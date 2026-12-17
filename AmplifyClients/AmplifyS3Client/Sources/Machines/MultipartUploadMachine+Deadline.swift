//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The deadline

extension MultipartUploadMachine {
    /// While parts upload, the earliest of the watchdog's deadline, a backoff's end and a stopped task's bound; while
    /// paused or aborting, the stopped tasks' bounds (T6); while the Complete waits to be sent again, its backoff's
    /// end. While ListParts checks the parts, the end of its own backoff, if it failed, and those of uploading, or of
    /// being paused once paused.
    var deadline: UInt64? {
        switch phase {
        case .uploading:
            [watchdog?.deadline, parts.deadline].compactMap { $0 }.min()
        case .paused, .aborting(awaitingCreate: false):
            parts.deadline
        case .completingBackoff(let until):
            until
        case .reconciling(let paused):
            [reattached?.listPartsRetryAt, paused ? nil : watchdog?.deadline, parts.deadline].compactMap { $0 }.min()
        case .idle, .resolving, .creating, .completing, .confirming, .aborting, .finished, .reattaching:
            nil
        }
    }

    /// When a request that failed for a reason that may pass is sent again: while parts upload, the earliest end of a
    /// part's backoff, after which that part starts again once it has a part slot; while the Complete waits to be sent
    /// again, its backoff's end; while ListParts checks the parts, the end of its own backoff, if it failed. Never the
    /// watchdog's deadline or a stopped task's bound, which `deadline` also has.
    var retryDeadline: UInt64? {
        switch phase {
        case .uploading:
            parts.retryDeadline
        case .completingBackoff(let until):
            until
        case .reconciling:
            reattached?.listPartsRetryAt
        case .idle, .resolving, .creating, .paused, .completing, .confirming, .aborting, .finished, .reattaching:
            nil
        }
    }

    /// The deadline has passed: a stall ends the upload, a backoff that ended lets its part start again, a stopped
    /// task past its bound is taken as ended (T6), and a Complete or ListParts whose backoff ended is sent again.
    mutating func due(_ context: TransferMachineContext) -> [Action] {
        switch phase {
        case .uploading, .reconciling(paused: false):
            if watchdog?.check(now: context.now) == true, let interval = watchdog?.interval {
                return end(with: .stalled(after: TimeInterval(interval) / 1_000_000_000), context)
            }
            wakeBackoffs(context)
            return expireStops(context) + reconcilingDue(context)
        case .paused, .reconciling(paused: true):
            // So that a stopped task that never reports its end doesn't hold its part slot while paused.
            return expireStops(context) + reconcilingDue(context)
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
