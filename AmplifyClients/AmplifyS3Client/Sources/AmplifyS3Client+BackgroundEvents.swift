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

    /// Handles the events the system delivers to an `AmplifyS3Client` background `URLSession` after it relaunches or
    /// wakes the app.
    ///
    /// Call it for each identifier `isBackgroundSessionIdentifier(_:)` accepts, from
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, then call the completion handler,
    /// whatever it returns.
    /// - Returns: `.unrecognized` if the identifier isn't an `AmplifyS3Client` session's.
    @discardableResult
    static func handleBackgroundEvents(identifier: String) async -> S3BackgroundEventsResult {
        isBackgroundSessionIdentifier(identifier) ? .deferred : .unrecognized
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
