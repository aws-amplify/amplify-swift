//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The client's context a transfer found in the store runs with (§5.9).
///
/// A loaded transfer takes a client's context the first time an effect of it needs credentials: the first open client
/// bound to the coordinator, then the first registered for the scope; never a closed or released client's. It keeps
/// that context, as a transfer a client started keeps its client's (D16). Until there is one, those effects wait and an
/// upload has no stall watchdog; then it takes that client's stall timeout, since the upload's own isn't saved. An
/// upload that runs a task it adopted takes one at once, at the link or the next bind, so the watchdog watches that task
/// once it has sent bytes.
extension TransferCoordinator {
    /// An effect of a transfer that waits for a client's context.
    struct ContextWait: Sendable {
        let transfer: TransferID
        /// Whether it still runs once the transfer has finished, as an abort does.
        let outlivesTransfer: Bool
        /// What the machine hears in its place if a cancel comes first, for an effect whose result the cancel waits
        /// for; `nil` for any other, which the cancel's finish drops.
        let ifCancelled: EffectOutcome?
        let make: @Sendable (ServiceContext) -> TransferEffect
    }

    /// The context transfer `id` runs with: its client's, or for one loaded from the store, the first open one bound to
    /// the coordinator, else registered for its scope, which it then keeps, with its client's stall timeout; `nil` until
    /// there is one.
    func context(for id: TransferID) -> ServiceContext? {
        guard let entry = transfers[id] else {
            return nil
        }
        if let context = entry.context {
            return context
        }
        guard let available = availableContext else {
            return nil
        }
        transfers[id]?.context = available
        if let watchdog = StallWatchdog(clientTimeout: available.settings.progressStallTimeout, uploadTimeout: nil) {
            transfers[id]?.machine.takeStallWatchdog(watchdog, now: environment.clock.now())
            settleOutsideStep(id)
        }
        return available
    }

    /// After a change to transfer `id`'s machine outside `step`, as it is rebuilt or takes a stall watchdog: arms the
    /// wake for its deadline, and keeps it among the part slots' users if it wants or holds one, as `step` does.
    func settleOutsideStep(_ id: TransferID) {
        if let deadline = transfers[id]?.activeDeadline {
            armWake(for: deadline)
        }
        if let machine = transfers[id]?.machine, machine.wantsPartSlot || machine.partSlots > 0 {
            partSlotUsers.insert(id)
        }
    }

    /// The first open context bound to the coordinator, then the first registered for its scope. A client bound by a
    /// lease, or registered while the coordinator runs, is bound; one released or closed is skipped.
    var availableContext: ServiceContext? {
        if let bound = boundContexts.lazy.compactMap(\.context).first(where: { !$0.isClosed }) {
            return bound
        }
        return registry.contexts(for: scope).first { !$0.isClosed }
    }

    /// Keeps `wait` until a context comes.
    func waitForContext(_ wait: ContextWait) {
        if !awaitingContext.contains(where: { $0.transfer == wait.transfer }) {
            log("transfer \(wait.transfer.stringValue) waits for an open client of its bucket, for credentials.")
        }
        awaitingContext.append(wait)
    }

    /// Launches, in order, the effects that waited for a context, once there is one, unless the coordinator drains.
    func launchEffectsWaitingForContext() {
        guard phase == .live, !awaitingContext.isEmpty, availableContext != nil else {
            return
        }
        let waiting = awaitingContext
        awaitingContext = []
        for wait in waiting {
            launch(for: wait.transfer, outlivesTransfer: wait.outlivesTransfer, ifCancelled: wait.ifCancelled, wait.make)
        }
    }

    /// Drops transfer `id`'s effects that wait for a context, but those that outlive it, as it finishes.
    func dropEffectsWaitingForContext(of id: TransferID) {
        awaitingContext.removeAll { $0.transfer == id && !$0.outlivesTransfer }
    }

    /// After transfer `id`'s cancel, or startup cleanup's `.fail`: drops each effect of it that waits for a context and
    /// whose result the cancel waits for, never sent, and gives the machine what it would hear in its place. So a
    /// multipart upload whose CreateMultipartUpload waits for a context ends at once, with no upload to abort.
    func cancelEffectsWaitingForContext(of id: TransferID) {
        let cancelled = awaitingContext.filter { $0.transfer == id && $0.ifCancelled != nil }
        guard !cancelled.isEmpty else {
            return
        }
        awaitingContext.removeAll { $0.transfer == id && $0.ifCancelled != nil }
        for routed in cancelled.compactMap({ $0.ifCancelled?.routed }) {
            step(routed.event, for: routed.transfer, now: environment.clock.now())
        }
    }
}
