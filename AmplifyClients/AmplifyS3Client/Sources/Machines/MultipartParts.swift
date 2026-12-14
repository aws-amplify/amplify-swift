//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A multipart upload's parts, each with its state, its attempts and its retry budget. It indexes the parts in flight,
/// and counts the parts S3 has and the bytes sent as the parts change, so nothing its machine reads after every event
/// takes a pass over every part: an upload can have 10,000, and each one's progress reports reach the machine.
struct MultipartParts: Sendable, Equatable {
    /// Where one part is.
    enum State: Sendable, Equatable {
        /// Not uploaded, and not being uploaded: it starts once the upload has a part slot for it.
        case pending
        /// Waiting until `until` for its next attempt, after a failed one.
        case backingOff(until: UInt64)
        /// Its bytes are being copied to a staged file of its own, for `tag`'s attempt.
        case slicing(TaskTag)
        /// `tag`'s URL is being presigned, to send `file`.
        case presigning(TaskTag, file: URL)
        /// `tag`'s task is being made.
        case starting(TaskTag, file: URL)
        /// `tag`'s task runs, and has sent `sent` bytes.
        case running(TaskTag, file: URL, sent: Int64)
        /// `tag`'s task was stopped, and hasn't reported its end; at `until` it is taken as ended (T6).
        case stopping(TaskTag, file: URL, until: UInt64)
        /// S3 has it.
        case uploaded(eTag: String)

        /// Whether it holds one of the coordinator's part slots: from its slot until it stops, or its task ends.
        var holdsSlot: Bool {
            switch self {
            case .slicing, .presigning, .starting, .running, .stopping:
                true
            case .pending, .backingOff, .uploaded:
                false
            }
        }

        /// The staged file it holds.
        var file: URL? {
            switch self {
            case .presigning(_, let file), .starting(_, let file), .running(_, let file, _), .stopping(_, let file, _):
                file
            case .pending, .backingOff, .slicing, .uploaded:
                nil
            }
        }

        /// When it wants `.due`.
        var deadline: UInt64? {
            switch self {
            case .backingOff(let until), .stopping(_, _, let until):
                until
            case .pending, .slicing, .presigning, .starting, .running, .uploaded:
                nil
            }
        }

        /// When its backoff ends, while it backs off; its next attempt starts once it then has a part slot.
        var retryDeadline: UInt64? {
            guard case .backingOff(let until) = self else {
                return nil
            }
            return until
        }
    }

    /// One part.
    struct Part: Sendable, Equatable {
        /// From 1.
        let number: Int
        /// Where its bytes start in the file.
        let offset: Int64
        let size: Int64
        fileprivate(set) var state = State.pending
        /// The attempts it has started.
        fileprivate(set) var attempt = 0
        fileprivate(set) var budget = RetryBudget()
    }

    private var parts: [Part]
    /// The parts neither pending nor uploaded, by number.
    private(set) var unsettled: Set<Int> = []
    /// Every part from this number on is pending, and has never started.
    private var nextUnstarted = 1
    /// The pending parts below `nextUnstarted`, which have started before.
    private var pendingAgain: Set<Int> = []
    private(set) var uploadedCount = 0
    /// The bytes of the parts S3 has.
    private(set) var uploadedBytes: Int64 = 0
    /// The bytes the running parts' tasks have sent.
    private(set) var sentBytes: Int64 = 0

    /// The parts `plan` splits a file into, all pending; none without a plan.
    init(plan: PartPlan?) {
        guard let plan else {
            self.parts = []
            return
        }
        self.parts = (1 ... plan.count).compactMap { number in
            plan.bytes(ofPart: number).map { Part(number: number, offset: $0.offset, size: $0.length) }
        }
    }

    var count: Int {
        parts.count
    }

    subscript(number: Int) -> Part? {
        number >= 1 && number <= parts.count ? parts[number - 1] : nil
    }

    /// The lowest-numbered pending part.
    var firstPending: Int? {
        pendingAgain.min() ?? (nextUnstarted <= parts.count ? nextUnstarted : nil)
    }

    /// Whether S3 has every part.
    var allUploaded: Bool {
        !parts.isEmpty && uploadedCount == parts.count
    }

    /// How many hold a part slot.
    var slotsHeld: Int {
        unsettled.reduce(0) { $0 + (parts[$1 - 1].state.holdsSlot ? 1 : 0) }
    }

    var isRunning: Bool {
        unsettled.contains { number in
            if case .running = parts[number - 1].state {
                return true
            }
            return false
        }
    }

    /// Whether a running part's task is partway through its body, as its progress reports, or the link to an earlier
    /// launch's task, count it.
    var isSending: Bool {
        unsettled.contains { number in
            if case .running(_, _, let sent) = parts[number - 1].state {
                return sent > 0 && sent < parts[number - 1].size
            }
            return false
        }
    }

    var isStopping: Bool {
        unsettled.contains { number in
            if case .stopping = parts[number - 1].state {
                return true
            }
            return false
        }
    }

    /// The earliest of the parts' deadlines: their backoffs' ends and their stopped tasks' bounds.
    var deadline: UInt64? {
        unsettled.compactMap { parts[$0 - 1].state.deadline }.min()
    }

    /// The earliest end of a part's backoff.
    var retryDeadline: UInt64? {
        unsettled.compactMap { parts[$0 - 1].state.retryDeadline }.min()
    }

    /// The parts S3 has, in number order, as CompleteMultipartUpload names them.
    var uploadedParts: [MultipartUploadMachine.CompletedPart] {
        parts.compactMap { part in
            guard case .uploaded(let eTag) = part.state else {
                return nil
            }
            return MultipartUploadMachine.CompletedPart(number: part.number, eTag: eTag)
        }
    }

    mutating func set(_ state: State, of number: Int) {
        guard number >= 1, number <= parts.count else {
            return
        }
        leave(parts[number - 1].state, number)
        parts[number - 1].state = state
        enter(state, number)
    }

    /// The tag of part `number`'s next attempt, which it counts (T5); `nil` for no such part.
    mutating func beginAttempt(of number: Int, transfer: TransferID) -> TaskTag? {
        guard number >= 1, number <= parts.count else {
            return nil
        }
        parts[number - 1].attempt += 1
        return TaskTag(transfer: transfer, part: number, attempt: parts[number - 1].attempt)
    }

    /// Makes part `number`'s next attempt come after `attempt`, one an earlier launch made (T5).
    mutating func raiseAttempt(of number: Int, to attempt: Int) {
        guard number >= 1, number <= parts.count else {
            return
        }
        parts[number - 1].attempt = max(parts[number - 1].attempt, attempt)
    }

    /// What `context`'s retry policy says after an attempt of part `number` failed with `error`, given whether it
    /// outlived its URL, counted in that part's own budget.
    mutating func decision(after error: Error, ofPart number: Int, context: TransferMachineContext) -> RetryDecision? {
        guard number >= 1, number <= parts.count else {
            return nil
        }
        return context.retryDecision(after: error, budget: &parts[number - 1].budget)
    }

    /// What `policy` says after the presign of part `number`'s attempt failed with `error`, counted in that part's own
    /// budget; `nil` for no such part.
    mutating func decision(afterSDKCallError error: Error, ofPart number: Int, policy: RetryPolicy) -> RetryDecision? {
        guard number >= 1, number <= parts.count else {
            return nil
        }
        return policy.decision(afterSDKCallError: error, budget: &parts[number - 1].budget)
    }

    /// What `policy` says after the session refused part `number`'s task with `error`, counted in that part's own
    /// budget; `nil` for no such part.
    mutating func decision(afterRefusal error: Error, ofPart number: Int, policy: RetryPolicy) -> RetryDecision? {
        guard number >= 1, number <= parts.count else {
            return nil
        }
        return policy.decision(afterRefusal: error, budget: &parts[number - 1].budget)
    }

    /// Gives every part a full budget again, as a resume does.
    mutating func resetBudgets() {
        for index in parts.indices {
            parts[index].budget = RetryBudget()
        }
    }

    private mutating func leave(_ state: State, _ number: Int) {
        switch state {
        case .pending:
            if number >= nextUnstarted {
                // Any part it skips stays pending.
                pendingAgain.formUnion(nextUnstarted ..< number)
                nextUnstarted = number + 1
            } else {
                pendingAgain.remove(number)
            }
        case .uploaded:
            uploadedCount -= 1
            uploadedBytes -= parts[number - 1].size
        case .running(_, _, let sent):
            sentBytes -= sent
            unsettled.remove(number)
        case .backingOff, .slicing, .presigning, .starting, .stopping:
            unsettled.remove(number)
        }
    }

    private mutating func enter(_ state: State, _ number: Int) {
        switch state {
        case .pending:
            if number < nextUnstarted {
                pendingAgain.insert(number)
            }
        case .uploaded:
            uploadedCount += 1
            uploadedBytes += parts[number - 1].size
        case .running(_, _, let sent):
            sentBytes += sent
            unsettled.insert(number)
        case .backingOff, .slicing, .presigning, .starting, .stopping:
            unsettled.insert(number)
        }
    }
}
