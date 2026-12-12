//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension ClientCore {
    /// Starts a download to `destination` on its bucket's coordinator, and returns its operation at once: the transfer
    /// behind `downloadData` and `downloadFile`. A bucket that is not valid fails the operation before it returns, with
    /// no coordinator; the download checks everything else itself.
    func download<Value: TransferResultValue>(
        _ path: S3Path,
        bucket: S3Bucket?,
        useAccelerateEndpoint: Bool?,
        range: ClosedRange<Int64>?,
        to destination: DownloadMachine.Destination
    ) -> S3Operation<Value> {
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
        return withCoordinator(for: TransferScope(bucket: target.bucketName, region: target.region)) { coordinator in
            let handle = TransferHandle<Value>(id: machine.id, initial: machine.progress, control: coordinator.control)
            let operation = S3Operation(handle: handle)
            let request = TransferRequest(
                id: machine.id,
                machine: machine,
                handle: handle,
                operation: operation,
                context: context,
                isPersisted: machine.isPersisted
            )
            coordinator.inbox.yield(.submit(request))
            return operation
        }
    }
}
