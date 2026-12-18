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
    /// included, and the finished ones whose result reached no operation, each with an operation onto it. It lists only
    /// the transfers of clients with this client's `cacheIdentifier`, or with none if it has none.
    ///
    /// - It lists every `uploadFile`, `uploadData` and `downloadFile` transfer of the bucket and this client's
    ///   `cacheIdentifier`, oldest first: those of this launch, from any client of the bucket with that identifier, and
    ///   those saved in their transfer store, by an earlier launch or by this one once those clients let go of them,
    ///   whichever of them started them. A client with another identifier, such as another user's, lists those of its
    ///   own. `downloadData` transfers are never listed: their result is in memory. A transfer is listed once its
    ///   object key is known, so one that has just started may not be yet.
    /// - A transfer whose `S3Operation` is still held comes back as that same instance; one whose operation was released
    ///   comes back with a new one, which works as the first did, and calls made at the same time agree on it.
    /// - A finished transfer whose result reached no operation, since the app released its operation before it ended,
    ///   even if it kept a progress stream of it, or wasn't running then, is listed by one call only, with an operation
    ///   whose `value` holds its result at once. Its record is then removed, so handle or keep what each call returns.
    ///   Of a result saved by an earlier launch, an error keeps its case, its texts and S3's status and code, but not
    ///   the error underneath. The bucket keeps at most 1,000 such results in memory for the list, those read from its
    ///   store included; past that, a result waits in the store, for a later launch, or for a client of the bucket
    ///   created once the bucket's store has closed, as `close()` describes. A result no call has listed is kept for 7
    ///   days after it was last saved: once the store is read again after that, it is removed, and never listed.
    /// - The first call, transfer, or `AmplifyS3Client.handleBackgroundEvents(identifier:)` call for a bucket in a
    ///   launch reads the bucket's store and opens its transfer URLSession, which on iOS, tvOS and watchOS is a
    ///   background one that may have kept the earlier launch's tasks running. The call returns once the tasks are
    ///   matched to their transfers. A transfer that was running goes on with its task, or starts its attempt again if
    ///   the task is gone: an upload with one PUT sends its file from the first byte; a download asks for its bytes
    ///   again from the first, with `If-Match` on the version it was pinned to if it was paused before, and otherwise
    ///   for the object as it is now; and a multipart upload sends the parts S3 doesn't have. Any other task of the
    ///   session is cancelled.
    /// - A paused transfer stays paused until its operation's `resume()`, but a paused upload whose file changed, or
    ///   whose `uploadData` copy is missing, fails, as below, and a paused multipart upload of an earlier launch is
    ///   still checked, as the next item says: it completes if S3 has every part, and if S3 no longer has the upload,
    ///   it completes or fails as the HeadObject decides. A paused upload, or a paused download saved without resume
    ///   data, whose earlier task finished before the pause could stop it completes with that task's result, as within
    ///   a launch.
    /// - A multipart upload of an earlier launch is first checked against S3 with ListParts, which needs
    ///   `s3:ListMultipartUploadParts`. A ListParts that fails for a reason that may pass, such as a lost network
    ///   connection, is sent again after a backoff, and then every 10 to 20 seconds, until S3 answers, so the upload
    ///   waits meanwhile; without the permission, or after another refusal, the parts saved in the store stand. If S3
    ///   no longer has the upload, as ListParts, or then a part's request or the CompleteMultipartUpload, finds, a
    ///   HeadObject, which needs `s3:GetObject`, tells whether it completed: an object of the file's size whose ETag is
    ///   the one S3 makes from the part ETags saved in the store, which needs every part's, and which S3 made no
    ///   earlier than 15 minutes before the upload started by the device's clock, is taken as the upload's result;
    ///   otherwise the upload fails with `S3Error.notFound`. No AbortMultipartUpload is sent then, since S3 has no
    ///   upload to abort.
    /// - A transfer found in the store takes, the first time it needs credentials, those of the first open client of
    ///   the bucket with its `cacheIdentifier` bound to its transfers in this launch, one that used the bucket or was
    ///   created while its transfers ran, else of the first open such client created; never a client's with another
    ///   identifier, nor a closed or released one's. Until there is one, its requests wait. It keeps them, and that
    ///   client's SDK configuration from `configureClient`, such as its endpoint settings, for its later requests,
    ///   retries and abort, even once that client is closed, and an upload takes that client's `progressStallTimeout`,
    ///   since its own isn't saved. An upload that goes on with its earlier task takes them as soon as there is such a
    ///   client, so that timeout watches the task once it has started sending, before the relaunch or since.
    /// - An upload found in the store whose local file, or `uploadData`'s staged copy, is missing, is another file, or
    ///   has another size or modification date than when the upload started, fails with `S3Error.localFile`, paused or
    ///   not: as the store is cleaned up, below, or when it next reads the file, if that comes first. A paused
    ///   `uploadFile` upload whose file is missing stays paused, though, as one on a drive that isn't connected may
    ///   come back: `resume()` fails it, and aborts its multipart upload, if the file is still missing then. But a
    ///   multipart upload that S3 has every part of, as the check with ListParts above finds, completes, unless a
    ///   part's earlier task still runs once both checks are through, and one S3 no longer has completes or fails as
    ///   the HeadObject decides: neither reads the file again. A file the app can't reach then, as one in a folder it
    ///   may not search, fails the upload only when it reads the file; one the device's lock keeps closed is still
    ///   checked, since the check doesn't open it.
    /// - A transfer found in the store that this client can't go on from fails with `S3Error.transfer`, and is listed
    ///   once as a finished one: for example, a multipart upload saved with a part size this version would plan
    ///   otherwise, an upload saved without its file's size, modification date or inode number, or a download saved
    ///   without its local file. A multipart upload's upload is aborted as the store is cleaned up, below, and its ID
    ///   stays in the store until the abort clears.
    /// - A transfer found in the store that isn't paused, has no task left to go on with, and was last saved more than
    ///   7 days before fails with `S3Error.transfer` instead of starting again. A transfer is saved as it starts,
    ///   pauses, resumes, starts again after a restart, and ends. A paused transfer, one whose task still runs, and a
    ///   multipart upload S3 gave an upload ID, which the check with ListParts above decides, are never failed for
    ///   their age. On iOS, tvOS and watchOS, whose background session may report an earlier launch's task's end only
    ///   after it lists its tasks, only a multipart upload S3 never gave an upload ID fails for its age; any other
    ///   transfer starts again. These 7 days, and the 7 days a result or a failing abort is kept for, follow the
    ///   device's clock: setting it forward ages what the store holds, and setting it back keeps it longer.
    /// - Once the tasks are matched and there is a client whose credentials a transfer found in the store would take,
    ///   as above, the store is cleaned up, once each time it is read. AbortMultipartUpload is sent, at most 4 at a
    ///   time, for each failed or cancelled multipart upload whose record the store held as it was read, which needs
    ///   `s3:AbortMultipartUpload`, and a record that waits only for its abort then goes; one whose abort fails stays
    ///   for the next time, unless S3 refused it with `AccessDenied` or the record was last saved more than 7 days
    ///   before: it then lets go of the upload, whose parts the bucket's lifecycle rule removes. A multipart upload
    ///   that fails for its file has its abort sent as for a cancel, outside that limit. The client's staged files that
    ///   no transfer needs, as those an ended launch left, are deleted, unless another process of the app, as a second
    ///   copy of a Mac app, uses the bucket's staging directory then.
    /// - The store is the process's: if another process has it open, as a second copy of a Mac app may, only this
    ///   launch's transfers are listed, and nothing is cleaned up. If it can't be read, as before the device is first
    ///   unlocked after a restart, only this launch's are listed too, and the next call, or the session's next opening,
    ///   reads it again, and cleans it up then; an earlier launch's transfer whose task ended while one of this
    ///   launch's transfers ran then starts its attempt again.
    /// - On tvOS the store is under Caches, which the system may purge: an earlier launch's transfers can be gone.
    ///
    /// An earlier launch's transfers go on once this launch first calls `listTransfers`, starts a transfer, or handles
    /// background events for their bucket, so call it at launch for each bucket the app transfers in, and handle the
    /// finished transfers it returns. Once a closed client's transfers wait in the store, the next client of the bucket
    /// with the same `cacheIdentifier` to list lists them, whenever it was created, and can resume them, with the
    /// credentials described above: a per-user `cacheIdentifier` keeps one user's transfers from the next, and without
    /// one, cancel them before closing the client.
    ///
    /// - Parameter options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: The transfers, each with its kind and operation, its object key as `path`, its bucket and region, its
    ///   local file, `nil` for `uploadData`, and when it started. For a transfer found in the store, the local file,
    ///   and a finished download's `localURL`, name the file the transfer was given, but may be spelled otherwise, as
    ///   `/var` for `/private/var` on a device: compare resolved paths, or match transfers by `transferID`.
    /// - Throws: `S3Error.configuration` after `close()`, before anything else is checked, or in an app extension, which
    ///   runs no transfer; `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, or a
    ///   `fromBucketInfo` bucket whose name or region is not valid; `CancellationError` if the task is cancelled before
    ///   the transfers are listed, when a finished one stays for the next call.
    func listTransfers(options: S3ListTransfersOptions = S3ListTransfersOptions()) async throws -> [S3Transfer] {
        try core.checkOpen()
        let target = try core.context.target(for: options.bucket)
        // The call's own lease, so a `close()` meanwhile can't let the bucket's coordinator drain under it.
        guard let lease = core.leaseForCall(core.context.scope(of: target)) else {
            throw ClientLifecycle.closedClient
        }
        defer { lease.release() }
        return try await lease.coordinator.listTransfers()
    }
}
