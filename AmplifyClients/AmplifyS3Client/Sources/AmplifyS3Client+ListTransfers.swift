//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Returns a bucket's uploads and file downloads that haven't finished, those of earlier launches of the app
    /// included, and the finished ones whose result reached no operation or progress stream, each with an operation
    /// onto it.
    ///
    /// - It lists every `uploadFile`, `uploadData` and `downloadFile` transfer of the bucket, oldest first: those of
    ///   this launch, from any client of the bucket, and those saved in the bucket's transfer store, by an earlier
    ///   launch or by this one once the bucket's clients let go of them, whichever client started them. `downloadData`
    ///   transfers are never listed: their result is in memory. A transfer is listed once its object key is known, so
    ///   one that has just started may not be yet.
    /// - A transfer whose `S3Operation` is still held comes back as that same instance; one whose operation was released
    ///   comes back with a new one, which works as the first did, and calls made at the same time agree on it.
    /// - A finished transfer whose result reached no operation or progress stream, since the app released its operation
    ///   and every progress stream of it before it ended, or wasn't running then, is listed by one call only, with an
    ///   operation whose `value` holds its result at once. Its record is then removed, so handle or keep what each call
    ///   returns. Of a result saved by an earlier launch, an error keeps its case, its texts and S3's status and code,
    ///   but not the error underneath. The bucket keeps at most 1,000 such results in memory for the list, those read
    ///   from its store included; past that, a result waits in the store, for a later launch, or for a client of the
    ///   bucket created once the bucket's store has closed, as `close()` describes. A result no call has listed is kept
    ///   for 7 days after it was last saved: once the store is read again after that, it is removed, and never listed.
    /// - The first call, or transfer, for a bucket in a launch reads the bucket's store and opens its transfer
    ///   URLSession, which on iOS, tvOS and watchOS is a background one that may have kept the earlier launch's tasks
    ///   running. The call returns once the tasks are matched to their transfers. A transfer that was running goes on
    ///   with its task, or starts its attempt again if the task is gone: an upload with one PUT sends its file from the
    ///   first byte; a download asks for its bytes again from the first, with `If-Match` on the version it was pinned
    ///   to if it was paused before, and otherwise for the object as it is now; and a multipart upload sends the parts
    ///   S3 doesn't have. Any other task of the session is cancelled.
    /// - A paused transfer stays paused until its operation's `resume()`, but a paused upload whose file is missing or
    ///   changed fails, as below, and a paused multipart upload of an earlier launch is still checked, as the next item
    ///   says: it completes if S3 has every part, and if S3 no longer has the upload, it completes or fails as the
    ///   HeadObject decides.
    /// - A multipart upload of an earlier launch is first checked against S3 with ListParts, which needs
    ///   `s3:ListMultipartUploadParts`; without it, or if the check fails, the parts saved in the store stand. If S3 no
    ///   longer has the upload, a HeadObject tells whether it completed: an object whose ETag names as many parts, of
    ///   the file's size, which S3 made no earlier than 15 minutes before the upload started by the device's clock, is
    ///   taken as the upload's result; otherwise the upload fails with `S3Error.notFound`.
    /// - A transfer found in the store takes, the first time it needs credentials, those of the first open client of
    ///   the bucket bound to its transfers in this launch, one that used the bucket or was created while its transfers
    ///   ran, else of the first open client created for the bucket; never a closed or released client's. Until there is
    ///   one, its requests wait. It keeps them for its later requests, retries and abort, even once that client is
    ///   closed, and an upload takes that client's `progressStallTimeout`, since its own isn't saved. An upload that
    ///   goes on with its earlier task takes them as soon as there is such a client, so that timeout watches the task.
    /// - An upload found in the store whose local file, or `uploadData`'s staged copy, is missing, or has another size
    ///   or modification date than when the upload started, fails with `S3Error.localFile`, paused or not: as the store
    ///   is cleaned up, below, or when it next reads the file, if that comes first. But a multipart upload that S3 has
    ///   every part of, as the check with ListParts above finds, completes, unless a part's earlier task still runs
    ///   once both checks are through, and one S3 no longer has completes or fails as the HeadObject decides: neither
    ///   reads the file again. A file the app can't reach then, as one in a folder it may not search, fails the upload
    ///   only when it reads the file; one the device's lock keeps closed is still checked by its size and modification
    ///   date.
    /// - A transfer found in the store that isn't paused, has no task left to go on with, and was last saved more than 7
    ///   days before fails with `S3Error.transfer` instead of starting again, and AbortMultipartUpload is sent for a
    ///   multipart upload's parts, as for a cancel. A transfer is saved as it starts, pauses, resumes, starts again
    ///   after a restart, and ends, and a multipart upload also as S3 takes each part. A paused transfer, one whose task
    ///   still runs, and a multipart upload whose every part's ETag was saved are never failed for their age.
    /// - Once the tasks are matched and an open client of the bucket gives its credentials, the store is cleaned up,
    ///   once each time it is read. AbortMultipartUpload is sent, at most 4 at a time, for each failed or cancelled
    ///   multipart upload whose record the store held as it was read, which needs `s3:AbortMultipartUpload`, and a
    ///   record that waits only for its abort then goes; one whose abort fails stays, for the next time. A multipart
    ///   upload that fails for its file or its age has its abort sent as for a cancel, outside that limit. The client's
    ///   staged files that no transfer needs, as those an ended launch left, are deleted, unless another process of the
    ///   app, as a second copy of a Mac app, uses the bucket's staging directory then.
    /// - The store is the process's: if another process has it open, as a second copy of a Mac app may, or it can't be
    ///   read, only this launch's transfers are listed, and nothing is cleaned up.
    ///
    /// An earlier launch's transfers go on once this launch first calls `listTransfers`, or starts a transfer, for their
    /// bucket, so call it at launch for each bucket the app transfers in, and handle the finished transfers it returns.
    /// A client of the bucket created later also lists the transfers a closed client left, and can resume them: to keep
    /// one user's transfers from the next, cancel them before closing the client.
    ///
    /// - Parameter options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: The transfers, each with its kind and operation, its object key as `path`, its bucket and region, its
    ///   local file, `nil` for `uploadData`, and when it started.
    /// - Throws: `S3Error.configuration` after `close()`, before anything else is checked, or in an app extension, which
    ///   runs no transfer; `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, or a
    ///   `fromBucketInfo` bucket whose name or region is empty or contains whitespace; `CancellationError` if the task
    ///   is cancelled before the transfers are listed, when a finished one stays for the next call.
    func listTransfers(options: S3ListTransfersOptions = S3ListTransfersOptions()) async throws -> [S3Transfer] {
        try core.checkOpen()
        let target = try core.context.target(for: options.bucket)
        // The call's own lease, so a `close()` meanwhile can't let the bucket's coordinator drain under it.
        guard let lease = core.leaseForCall(TransferScope(bucket: target.bucketName, region: target.region)) else {
            throw ClientLifecycle.closedClient
        }
        defer { lease.release() }
        return try await lease.coordinator.listTransfers()
    }
}
