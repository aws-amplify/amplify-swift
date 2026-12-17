//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A handle onto one transfer. Any number of tasks can await `value` and iterate `progress`. While this handle is alive,
/// `listTransfers` returns this same instance for an `uploadFile`, `uploadData` or `downloadFile` transfer, from when
/// its key is known until its result is delivered.
@_spi(AmplifyExperimental)
public final class S3Operation<Value: Sendable>: Sendable {
    /// Identifies the transfer; stable across app launches.
    public let transferID: String

    let handle: TransferHandle<Value>

    /// The transfer's one result. Once it is known, every read returns it at once.
    ///
    /// Throws the transfer's `S3Error`, `S3Error.cancelled` if `cancel()` stops it before it finishes, or
    /// `CancellationError` if the awaiting task is cancelled before the result arrives; the transfer itself then
    /// continues, unless nothing else holds this operation or one of its progress streams: a `downloadData`, as in
    /// `try await client.downloadData(path:).value`, is then cancelled with its awaiting task, since nothing could get
    /// its result.
    public var value: Value {
        get async throws {
            try await handle.value
        }
    }

    /// A new stream on each access: the latest snapshot, then every update, finishing after the terminal one. A stream
    /// holds only the newest snapshot its consumer has not read yet, so a slow consumer skips ahead, but it always gets
    /// the terminal one, which may come after `value` has returned. After the transfer finishes, a new stream holds
    /// just the terminal snapshot.
    ///
    /// A stream keeps getting updates after this operation is released, until it ends or its consumer lets go of it; it
    /// doesn't keep this operation alive, so `listTransfers` may then return a new `S3Operation` for the transfer. A
    /// stream doesn't carry the result, so keep this operation to read `value`: a result that arrives while no
    /// `S3Operation` of the transfer is held waits for `listTransfers`, which returns it once, for an `uploadFile`,
    /// `uploadData` or `downloadFile` transfer; a `downloadData` result is lost.
    ///
    /// Before iOS 15.4, macOS 12.3 and tvOS 15.4, a stream that is dropped or broken out of stays attached until the
    /// transfer ends, as if its consumer still read it. Until then the transfer's state stays in memory; a
    /// `downloadData` whose operation is released isn't cancelled, so it downloads to the end and its bytes are
    /// dropped; and a paused transfer keeps its transfer store and URLSession open, which a paused `downloadData` whose
    /// operation is released does for as long as the process runs. There, a stream goes sooner only if the task
    /// iterating it is cancelled and its loop then waits for, or is already waiting for, a snapshot; a loop left with
    /// `break` or a throw keeps its stream attached. So call `cancel()` before releasing the operation of a transfer
    /// you no longer want.
    public var progress: AsyncStream<S3TransferProgress> {
        handle.progress()
    }

    /// The state of the latest snapshot.
    public var state: S3TransferState {
        handle.snapshot.state
    }

    /// Asks the transfer to pause and returns at once; `state` and `progress` show `.paused` once it has. One that is
    /// already completing may not pause at all, and one whose request had already finished can show `.paused` and then
    /// complete on its own, without `resume()`. Idempotent; calls apply in order. After the transfer finishes it does
    /// nothing.
    public func pause() {
        handle.send(.pause)
    }

    /// Asks a paused transfer to resume and returns at once; `state` and `progress` leave `.paused` once it has.
    /// Idempotent; calls apply in order. After the transfer finishes it does nothing.
    public func resume() {
        handle.send(.resume)
    }

    /// Asks the transfer to cancel and returns at once; unless it finishes first, `value` then throws
    /// `S3Error.cancelled`. Idempotent; calls apply in order. After a result it does nothing.
    public func cancel() {
        handle.send(.cancel)
    }

    init(handle: TransferHandle<Value>) {
        self.transferID = handle.id.stringValue
        self.handle = handle
    }

    // A handle that has already failed with `error`, at 0 of `totalBytes`: a transfer that can't start, one from a
    // closed client or one whose bucket is not valid.
    convenience init(failedWith error: S3Error, totalBytes: Int64? = nil) {
        let failed = S3TransferProgress(transferredBytes: 0, totalBytes: totalBytes, state: .failed)
        let handle = TransferHandle<Value>(id: .new(), initial: failed, control: NoOpTransferControl())
        handle.finish(.failure(error), final: failed)
        self.init(handle: handle)
    }
}
