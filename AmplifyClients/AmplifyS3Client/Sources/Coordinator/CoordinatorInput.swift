//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Everything that reaches a coordinator. Its pump applies each in the order it was yielded, one at a time.
enum CoordinatorInput: Sendable {
    /// A transfer API's new transfer.
    case submit(TransferRequest)
    /// A client leased the scope: credentials for transfers no client submitted, such as those found after a relaunch.
    case bind(ServiceContext)
    /// A handle's pause, resume or cancel, in the order the app called them. It holds `sender`, the handle, until it is
    /// applied, so the handle's weak slot can't empty while a command it sent waits, and no drain is decided ahead of it.
    case command(TransferID, TransferCommand, sender: any AnyObject & Sendable)
    /// What the scope's session reported.
    case session(SessionEvent)
    /// An effect's one result.
    case effect(EffectResult)
    /// The store writer finished a write, saved or not.
    case persisted(StoreToken)
    /// The wake task armed as `generation` woke at `now`; any other generation's tick is stale.
    case tick(generation: UInt64, now: UInt64)
    /// A transfer's handle deinitialized.
    case handleReleased(TransferID)
    /// The scope's last lease went at `generation`; a lease since then makes it stale.
    case drain(generation: UInt64)
    /// Runs `body` once every input yielded before it has been applied.
    case barrier(@Sendable () -> Void)
}

/// A new transfer, as a transfer API submits it.
struct TransferRequest: Sendable {
    let id: TransferID
    let machine: any TransferMachine
    /// Held strongly until the coordinator takes the transfer in, and weakly from then on.
    let handle: any TransferHandleRef
    /// The `S3Operation` around the handle, also held weakly once taken in.
    let operation: (any AnyObject & Sendable)?
    /// The client that submitted it; the transfer runs with its credentials, even after the client is released.
    let context: ServiceContext
    /// Whether its records are written to the store; `downloadData` transfers' are not.
    let isPersisted: Bool
}

/// Identifies one effect in the coordinator's effects map.
struct EffectID: Hashable, Sendable {
    let rawValue: UInt64
}

/// Work that suspends. It runs off the actor in a task of its own, reaches the coordinator only through its async
/// methods, and yields one result.
enum TransferEffect: Sendable {
    /// Presigns `request` with `context`, the credentials and SDK configurations of the client that submitted the
    /// transfer.
    case presign(TaskTag, PresignRequest, ServiceContext)
    /// Opens the session if it is not open, then makes a suspended task for `request`.
    case startTask(TaskTag, TransportRequest)

    /// The result of an effect refused because the coordinator is draining.
    func refused(with error: Error) -> EffectOutcome {
        switch self {
        case .presign(let tag, _, _):
            .presignFailed(tag, error)
        case .startTask(let tag, _):
            .taskFailed(tag, error)
        }
    }
}

/// An effect's result.
struct EffectResult: Sendable {
    let id: EffectID
    let outcome: EffectOutcome
}

/// What an effect came back with.
enum EffectOutcome: Sendable {
    /// The URL presigned for `tag`.
    case presigned(TaskTag, URL)
    /// No URL could be presigned for `tag`; the error is an `S3Error`.
    case presignFailed(TaskTag, any Error)
    /// The task for `tag`, suspended.
    case taskCreated(TaskTag, any TransferTask)
    /// No task could be made for `tag`.
    case taskFailed(TaskTag, any Error)
}

/// Identifies a store write in its acknowledgement.
struct StoreToken: Hashable, Sendable {
    /// The transfer written.
    let transfer: TransferID
    /// The write's number; a coordinator numbers its writes from 1.
    let write: UInt64
}
