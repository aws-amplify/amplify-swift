//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A handle onto one transfer. Any number of tasks can await `value` and iterate `progress`;
/// while this handle is alive, `listTransfers` returns this same instance.
@_spi(AmplifyExperimental)
public final class S3Operation<Value: Sendable>: Sendable {
    /// Identifies the transfer; stable across app launches.
    public let transferId: String

    private let failure: S3Error

    /// The transfer's one result.
    ///
    /// Throws the transfer's `S3Error`, `S3Error.cancelled` after `cancel()`, or `CancellationError` if the awaiting task
    /// is cancelled; the transfer itself then continues.
    public var value: Value {
        get async throws {
            throw failure
        }
    }

    /// A new stream on each access: the latest snapshot, then every update, finishing after the terminal one.
    public var progress: AsyncStream<S3TransferProgress> {
        AsyncStream { continuation in
            continuation.yield(S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .failed))
            continuation.finish()
        }
    }

    /// The latest state this handle has seen.
    public var state: S3TransferState {
        .failed
    }

    /// Pauses the transfer. Synchronous and idempotent; calls apply in order.
    public func pause() {}

    /// Resumes a paused transfer. Synchronous and idempotent; calls apply in order.
    public func resume() {}

    /// Cancels the transfer if it has not finished; `value` then throws `S3Error.cancelled`. After a result it does nothing.
    /// Synchronous and idempotent; calls apply in order.
    public func cancel() {}

    // An already-failed handle, until the transfer engine lands.
    init(failedWith error: S3Error) {
        self.transferId = UUID().uuidString
        self.failure = error
    }
}
