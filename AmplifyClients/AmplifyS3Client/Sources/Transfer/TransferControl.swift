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
    /// Called in the order the handle's controls were called, and never after the transfer's terminal state.
    func send(_ command: TransferCommand, for id: TransferID)

    /// Called once, from the handle's `deinit`.
    func handleReleased(_ id: TransferID)
}

/// Drops everything: the control of a handle that starts finished.
struct NoOpTransferControl: TransferControl {
    func send(_ command: TransferCommand, for id: TransferID) {}

    func handleReleased(_ id: TransferID) {}
}
