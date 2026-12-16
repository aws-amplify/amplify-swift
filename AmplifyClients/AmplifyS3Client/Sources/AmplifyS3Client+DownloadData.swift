//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Downloads an object, or a range of its bytes, into memory. For a large object, use `downloadFile`.
    ///
    /// It returns at once. The transfer runs on the bucket's transfer URLSession, which on iOS, tvOS and watchOS is a
    /// background one, and its bytes are staged in a file, then read into memory off the cooperative thread pool. A
    /// download is a GET with a URL presigned for 50 minutes. It is not persisted, so it does not survive an app
    /// restart, and `listTransfers` never returns it; a background session may still finish its GET after the app ends,
    /// and the bytes are then deleted unread. So it is cancelled once nothing holds its operation or one of its
    /// progress streams. Only the operation gets its result: a stream that outlives it watches a download whose bytes
    /// are then lost. Before iOS and tvOS 15.4 and macOS 12.3, a progress stream that is dropped or broken out of stays
    /// attached until the download ends, as if its consumer still read it, as `S3Operation.progress` says, so call
    /// `cancel()` before releasing the operation of a download you no longer want.
    ///
    /// - A pause keeps what URLSession has downloaded, and a resume continues from there with the same URL; what comes
    ///   back is taken only if it is of the version of the object the download first paused on, and holds exactly the
    ///   bytes asked for. When the download can't continue, for example once the URL has expired, it starts again from
    ///   its first byte, with a new URL, for that version. If the object has changed, the download starts again for the
    ///   new version, once, or takes it when S3 sends it whole on resume; the next time, it fails. A pause that comes
    ///   after URLSession has finished the download does nothing: it completes. A cancel or release of a paused
    ///   download deletes the bytes the pause kept.
    /// - A failed attempt is retried after a backoff when S3, the network or the credentials provider may let the next
    ///   one succeed: up to 3 times, up to 7 when S3 asks for fewer requests, and up to 9 over 45 to 90 seconds when
    ///   the device has no network connection or loses it; a resume starts the count again. A presign whose credentials
    ///   provider failed is retried only when the provider's error says to retry with backoff. An expired URL is
    ///   presigned again at once, which isn't counted the first time. A retry after a network failure continues from
    ///   what URLSession had downloaded, when it kept it, as a resume does.
    /// - `progress` counts the bytes received, which never decrease, out of the range's size for a `.closed` range, or
    ///   out of the fewer bytes S3 sends for one that runs past the object's end, else out of the size S3 sends once it
    ///   sends it: the object's, or for a `.from` range, the rest of the object from its offset; once it has started
    ///   over for a smaller version of the object, out of the bytes counted, which can be more than the result's. Its
    ///   state is `.waiting` until its task is resumed, after a resume too, and while a retry waits; then
    ///   `.inProgress`, even before the first byte arrives or while URLSession holds the GET back.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`; whether to use S3 Transfer Acceleration
    ///     instead of the client's `useAccelerateEndpoint`; and the bytes to download, such as `.closed(0 ... 1_023)`
    ///     for the first KiB, both ends included, or `.from(1_024)` for the rest of the object after it. S3 sends only
    ///     the bytes the object has, so a range past its end gives fewer.
    /// - Returns: The transfer's operation. Its `value` is the object's bytes as S3 stores them, not decoded for a
    ///   `Content-Encoding` such as gzip, and the object as the response describes it: its key as `path`, its whole
    ///   size even for a range, its last-modified date, its ETag, quotes included, its content type, its metadata
    ///   without the `x-amz-meta-` prefix, and its version ID.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. The bucket is checked
    /// first, and a bucket that is not valid fails the operation before it returns. The range is checked next, then the
    /// path, so an invalid one presigns and sends nothing. `value` throws `S3Error.validation` for a `fromOutputs` name
    /// that `buckets` does not have, a `fromBucketInfo` bucket whose name or region is not valid, a range that starts
    /// below 0, or a key that is empty, starts with "/" or is longer than 1,024 bytes in UTF-8; `S3Error.configuration`
    /// for a `fromIdentityID` path on a client without an identity ID provider, for a region, bucket or acceleration
    /// setting that S3's endpoint rules refuse, or in an app extension; `S3Error.credentials` if the identity ID
    /// provider fails, or the credentials provider does, after its retries when the provider's error says to retry with
    /// backoff; `S3Error.notFound` if the object or its bucket does not exist; `S3Error.accessDenied` if the
    /// credentials may not read the object, which S3 also answers for a missing object when they may not list the
    /// bucket; `S3Error.service` for other S3 errors, such as a range that starts past the object's end, a response
    /// that isn't the range asked for, or S3's 412 `PreconditionFailed` for an object that changed again after the
    /// download started over for it; `S3Error.localFile` if the device has no storage left for the download or its
    /// bytes cannot be read into memory; `S3Error.cancelled` after `cancel()`; and `S3Error.unknown` for other
    /// failures, such as a network failure on the last attempt.
    func downloadData(path: S3Path, options: S3DownloadDataOptions = S3DownloadDataOptions()) -> S3Operation<S3DownloadDataResult> {
        let context = core.context
        let target: BucketTarget
        do {
            target = try context.target(for: options.bucket)
        } catch {
            return S3Operation(failedWith: DownloadMachine.map(error))
        }
        let machine = DownloadMachine(
            path: path,
            target: target,
            accelerate: options.useAccelerateEndpoint ?? context.settings.useAccelerateEndpoint,
            range: options.bytesRange
        )
        return core.withCoordinator(for: context.scope(of: target)) { coordinator in
            let handle = TransferHandle<S3DownloadDataResult>(id: machine.id, initial: machine.progress, control: coordinator.control)
            let operation = S3Operation(handle: handle)
            let request = TransferRequest(
                id: machine.id,
                machine: machine,
                handle: handle,
                operation: operation,
                context: context,
                isPersisted: false
            )
            coordinator.inbox.yield(.submit(request))
            return operation
        }
    }
}
