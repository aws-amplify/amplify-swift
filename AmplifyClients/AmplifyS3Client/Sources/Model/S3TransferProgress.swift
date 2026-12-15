//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Where a transfer is in its life. May gain cases in a minor release: switch with `@unknown default`.
@_spi(AmplifyExperimental)
public enum S3TransferState: Sendable, Hashable {
    /// Waiting to hand a request to URLSession: for its turn, its local file, the identity ID, credentials, a URL, an
    /// S3 call or a retry, or, after a relaunch, to find the earlier launch's task. A request that URLSession holds
    /// back, as a background session does while the device is offline, is `.inProgress`: neither state tells whether
    /// the device is online.
    case waiting
    /// A request of the transfer is with URLSession, which may hold it back before any byte moves; or every byte has
    /// moved, and the transfer is finishing.
    case inProgress
    /// Paused by `S3Operation.pause()`.
    case paused
    /// Finished with a result.
    case completed
    /// Finished with an error.
    case failed
    /// Stopped by `S3Operation.cancel()`.
    case cancelled
}

/// A snapshot of a transfer's progress.
@_spi(AmplifyExperimental)
public struct S3TransferProgress: Sendable, Equatable {
    public let transferredBytes: Int64
    /// `nil` while the total is unknown.
    public let totalBytes: Int64?
    public let state: S3TransferState

    /// 1 once the transfer has completed, as an empty one does at 0 of 0 bytes; before that, `nil` while the total is
    /// unknown or 0, and clamped to 1.
    public var fractionCompleted: Double? {
        guard state != .completed else {
            return 1
        }
        guard let totalBytes, totalBytes > 0 else {
            return nil
        }
        return min(1, Double(transferredBytes) / Double(totalBytes))
    }

    public init(transferredBytes: Int64, totalBytes: Int64?, state: S3TransferState) {
        self.transferredBytes = transferredBytes
        self.totalBytes = totalBytes
        self.state = state
    }
}
