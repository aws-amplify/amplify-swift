//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Whether a background `URLSession` identifier starts with `com.amazonaws.amplify.storage.`, the prefix of
    /// `AmplifyS3Client`'s sessions. It checks only the prefix, not what follows it.
    static func isBackgroundSessionIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(backgroundSessionIdentifierPrefix)
    }

    /// The bucket and region a background `URLSession` identifier belongs to, or `nil`.
    ///
    /// The identifier names its bucket only by a hash. A client with a `cacheIdentifier` has a session of its own in
    /// each of its buckets, whose identifier maps to the bucket too. The bucket comes from memory if a client in the
    /// process was created for it, as its `bucket` or one of its `buckets`, with the session's `cacheIdentifier`, or
    /// the process runs the session's transfers; otherwise it is read from the transfer store that saves them. So it
    /// works before any client is created, as when the system relaunches the app for a session's events. The store is
    /// read without the lock a client holds on it, in this process or another. The read changes no store data,
    /// protection class or backup flag, and creates no file, except that an older system SQLite may create the store's
    /// write-ahead log files while a client turns its log on, as the client then does anyway; like any SQLite reader,
    /// it may rewrite the store's shared-memory (`-shm`) file. No store is opened for writing, no session is started,
    /// and the call waits for another connection's lock on the store for at most a tenth of a second at a time.
    ///
    /// - `nil` means the identifier isn't an `AmplifyS3Client`'s: it isn't `com.amazonaws.amplify.storage.` followed by
    ///   16 lowercase hex characters (`isBackgroundSessionIdentifier(_:)` checks only the prefix), or no client or
    ///   transfer in the process has its bucket and the bucket has no transfer store. A bucket whose store could never
    ///   be created, as on a full disk, has none either, though its transfers ran on its session: they weren't saved,
    ///   so none can resume.
    /// - `nil` also means the bucket's store can't be read now: before the device's first unlock after a restart, while
    ///   another connection holds the store locked against reading for longer than that, or if its file is damaged or
    ///   is another bucket's or `cacheIdentifier`'s store. A later call can answer once the device is unlocked or the
    ///   lock is gone. A store that a newer version of AmplifyS3Client wrote is not read, until the app uses that
    ///   version again.
    ///
    /// A store that can't be read is logged, without the bucket or a path.
    static func bucketInfo(forBackgroundSessionIdentifier identifier: String) async -> S3BucketInfo? {
        await bucketInfo(forBackgroundSessionIdentifier: identifier, dependencies: .live)
    }

    /// Handles the events the system delivers to one of the app's `AmplifyS3Client` background `URLSession`s, after it
    /// relaunches or wakes the app for them, and returns once they are handled.
    ///
    /// Call it from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, then call the completion
    /// handler. On watchOS, call it with a `WKURLSessionRefreshBackgroundTask`'s `sessionIdentifier`, then mark the
    /// task completed.
    ///
    /// ```swift
    /// func application(
    ///     _ application: UIApplication,
    ///     handleEventsForBackgroundURLSession identifier: String,
    ///     completionHandler: @escaping () -> Void
    /// ) {
    ///     Task {
    ///         _ = await AmplifyS3Client.handleBackgroundEvents(identifier: identifier)
    ///         completionHandler()
    ///     }
    /// }
    /// ```
    ///
    /// - It needs no client, since the system may relaunch the app before the app creates one. It finds the bucket the
    ///   identifier names as `bucketInfo(forBackgroundSessionIdentifier:)` does: from a client or transfer of the bucket
    ///   in the process, else from the bucket's transfer store. It then reads that store, creating it if it is missing,
    ///   as the bucket's first transfer would, and opens the bucket's transfer session, which the system delivers the
    ///   events to, unless the store is out of reach, as below. The transfers saved in the store go on, or end, as
    ///   `listTransfers(options:)` describes. One that needs credentials, for example to presign its next part, waits
    ///   for an open client of its bucket, created before the call or after it: one whose configuration names the
    ///   bucket, as its default bucket or in `buckets`, or one that has started a transfer in the bucket or called
    ///   `listTransfers(options:)` for it. So create the app's clients at launch, and call `listTransfers(options:)` at
    ///   launch for a bucket the app reaches only through `S3Bucket.fromBucketInfo`.
    /// - If the bucket's transfers in the process found its store out of reach as they first read it, since it couldn't
    ///   be read, as before the device's first unlock after a restart, or another process holds its file, the call
    ///   leaves the session closed, so that the session's events wait until the store is read, later in this launch or
    ///   at a later one. That lasts, even once the store can be read, until every client that has started a transfer in
    ///   the bucket or listed its transfers is closed or released, and the bucket's transfers have ended; with no such
    ///   client or transfer, it ends as the call returns. A transfer started in the bucket meanwhile opens the session:
    ///   the call then handles the events, but the earlier launch's transfers, which this launch couldn't read, lose
    ///   their events and tasks, and start again once the store is read.
    /// - It returns once the session reports that the system has delivered every event, and the work those events
    ///   started is done: a finished download is moved to its file, a multipart upload's next parts are started, a
    ///   request that failed in a way worth retrying, such as with S3's 503 `SlowDown`, is sent again once its backoff
    ///   ends, if that is before the call stops waiting, and their records are saved. A multipart upload's part whose
    ///   backoff ends while other parts hold every part slot isn't waited for: it waits for a slot, and those parts'
    ///   requests are in the session. With an open client of the bucket, the call also waits for the store's cleanup
    ///   that `listTransfers(options:)` describes, if it runs then: its aborts, the records it saves or removes, its
    ///   check of uploads' files and its listing of the client's staged files, but not the deletion of those no
    ///   transfer needs, which may come after the call returns. Work that needs credentials while no client of the
    ///   bucket is open isn't waited for.
    /// - If the session reported the end of the events in the 20 seconds before the call, as it can while the app
    ///   runs, one call takes that report and waits only for that work; another call with the identifier waits for the
    ///   session's next report, up to the bound below.
    /// - It stops waiting 20 seconds after it reaches the bucket's transfers, or once its task is cancelled, as
    ///   SwiftUI's `backgroundTask(_:action:)` cancels its action when the time runs out, so that the completion
    ///   handler runs even if the session never reports the end of the events.
    /// - Calls with different identifiers each wait for their own session. Calls with one identifier that have reached
    ///   the bucket's transfers when its session reports the end of the events all return once their work is done.
    ///
    /// - Parameter identifier: The background session's identifier.
    /// - Returns: `.unrecognized` at once if `identifier` isn't an `AmplifyS3Client` session's, which is
    ///   `com.amazonaws.amplify.storage.` followed by 16 lowercase hex characters, and always on macOS and visionOS,
    ///   whose transfers run on a default session, which gets no such events. `.deferred` at once, as
    ///   `bucketInfo(forBackgroundSessionIdentifier:)` returns `nil`, if no client or transfer in the process has its
    ///   bucket and the bucket's store is missing or can't be read now; `.deferred` also if the session can't open, and
    ///   while the bucket's store is out of reach, as above, unless a transfer in the bucket has opened its session or
    ///   is opening it. Otherwise `.handled`, also when it stopped waiting at 20 seconds or because its task was
    ///   cancelled.
    @discardableResult
    static func handleBackgroundEvents(identifier: String) async -> S3BackgroundEventsResult {
        await handleBackgroundEvents(identifier: identifier, dependencies: .live)
    }
}

extension AmplifyS3Client {
    static let backgroundSessionIdentifierPrefix = "com.amazonaws.amplify.storage."

    /// `bucketInfo(forBackgroundSessionIdentifier:)` with `dependencies` in place of the live ones; tests give their own.
    static func bucketInfo(forBackgroundSessionIdentifier identifier: String, dependencies: ClientDependencies) async
        -> S3BucketInfo? {
        await TransferStoreLookup.scope(forBackgroundSessionIdentifier: identifier, dependencies: dependencies)
            .map { S3BucketInfo(bucketName: $0.bucket, region: $0.region) }
    }
}
