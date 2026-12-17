//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The deadline

extension MultipartUploadMachine {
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

    /// The deadline has passed: a stall ends the upload, a backoff that ended lets its part start again, a stopped
    /// task past its bound is taken as ended (T6), and a Complete whose backoff ended is sent again.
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
