//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension ClientCore {
    /// Starts a download to `destination` on its bucket's coordinator, and returns its operation at once: the transfer
    /// behind `downloadData` and `downloadFile`. A closed client, then a bucket that is not valid, fails the operation
    /// before it returns, with no coordinator; the download checks everything else itself.
    func download<Value: TransferResultValue>(
        _ path: S3Path,
        bucket: S3Bucket?,
        useAccelerateEndpoint: Bool?,
        range: ClosedRange<Int64>?,
        to destination: DownloadMachine.Destination
    ) -> S3Operation<Value> {
        let closed = { S3Operation<Value>(failedWith: ClientLifecycle.closedClient) }
        guard !lifecycle.isClosed else {
            return closed()
        }
        let target: BucketTarget
        do {
            target = try context.target(for: bucket)
        } catch {
            return S3Operation(failedWith: DownloadMachine.map(error))
        }
        let machine = DownloadMachine(
            path: path,
            target: target,
            accelerate: useAccelerateEndpoint ?? context.settings.useAccelerateEndpoint,
            range: range,
            destination: destination
        )
        // `nil` if `close()` came after the check above.
        return submit(machine, id: machine.id, to: target, isPersisted: machine.isPersisted) ?? closed()
    }
}
