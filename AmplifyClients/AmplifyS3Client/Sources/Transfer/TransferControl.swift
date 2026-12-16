//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Where a `TransferHandle` sends its commands and its release. The coordinator yields both into its inbox.
///
/// Both calls are synchronous and non-blocking, and neither may call back into the handle: `send` runs under the
/// handle's lock.
protocol TransferControl: Sendable {
    /// Called in the order the handle's controls were called, and never after the transfer's terminal state. The control
    /// may keep `handle`, the sender, until the command is applied, so a handle outlives the commands it sent; it never
    /// calls into it.
    func send(_ command: TransferCommand, for id: TransferID, from handle: any AnyObject & Sendable)

    /// Called once, from the handle's `deinit`.
    func handleReleased(_ id: TransferID)
}

/// Drops everything: the control of a handle that starts finished.
struct NoOpTransferControl: TransferControl {
    func send(_ command: TransferCommand, for id: TransferID, from handle: any AnyObject & Sendable) {}

    func handleReleased(_ id: TransferID) {}
}
