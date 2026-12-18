//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Downloads an object, or a range of its bytes, to a local file, replacing a file there.
    ///
    /// It returns at once. The transfer runs on the bucket's transfer URLSession, which on iOS, tvOS and watchOS is a
    /// background one, and its bytes are staged in a file of the client's, then moved to `local` off the cooperative
    /// thread pool. A download is a GET with a URL presigned for 50 minutes.
    ///
    /// - It is saved in the bucket's transfer store once its key is known, and again when it pauses, resumes, starts
    ///   again for a changed object or after a restart, and ends, so that `listTransfers` can return it after the app
    ///   restarts. If the store can't save it, it runs on in memory only. Once its operation has the result, it is
    ///   forgotten. While no operation of it is held it runs on, and its result stays in the store for `listTransfers`,
    ///   for 7 days after it was saved, also when a progress stream outlives the operation: a stream ends with the
    ///   final snapshot, but carries no value or error. After a restart on macOS or visionOS, a download that isn't
    ///   paused, whose task no longer runs, and that was last saved more than 7 days before fails with
    ///   `S3Error.transfer` instead of starting again, as `listTransfers` describes. On iOS, tvOS and watchOS, whose
    ///   background session may report an earlier launch's task's end only after it lists its tasks, such a download
    ///   starts again. A paused one waits for `resume()`, however long.
    /// - `local` is written only once every byte has arrived, and a file there is replaced in one step, so a failed
    ///   download leaves it as it was. On another volume than the client's staging directory, such as a Mac's external
    ///   drive, the download is first copied to a hidden file beside `local`, named after the transfer, or, where the
    ///   app may write only `local` itself, as a sandboxed app may with a file the user picked, in the volume's
    ///   temporary-items folder, then renamed over it. If the app is killed, or the volume goes away, during that copy,
    ///   the partial copy can stay there: one beside `local` is deleted the next time the bucket's store is read, if it
    ///   still holds the download, but one in the temporary-items folder isn't. A replaced file's own attributes are
    ///   not kept, but for a stronger protection class: the new file is backed up as a file the app writes there would
    ///   be and, where the platform protects files, has its directory's protection class, or the replaced file's if
    ///   that is stronger. While the device is locked a file can't be given the `complete` class, so a download that
    ///   must give its file that class and ends then stays `.inProgress`, its bytes in the client's staged file, which
    ///   is readable from the first unlock on, and is moved within 10 seconds of the app running with the device
    ///   unlocked.
    /// - A pause keeps what URLSession has downloaded, and a resume continues from there; what comes back is taken only
    ///   if it is of the version of the object the download first paused on, and holds exactly the bytes asked for. If
    ///   the object has changed, the download starts again for the new version, once, or takes it when S3 sends it
    ///   whole on resume; the next time, it fails. A cancel of a paused download deletes the bytes the pause kept. A
    ///   failed attempt is retried after a backoff when S3, the network or the credentials provider may let the next
    ///   one succeed: up to 3 times, up to 7 when S3 asks for fewer requests, and up to 9 over 45 to 90 seconds when
    ///   the device has no network connection or loses it. `progress` counts the bytes received, which never decrease.
    ///   All of these work as for `downloadData`. A pause or a cancel that comes once the file is being moved does
    ///   nothing, even during a long copy to another volume: the download ends as the move does. While the move waits
    ///   for the device to be unlocked, a pause still does nothing, and a cancel ends the download, leaving `local` as
    ///   it was.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - local: The file to write: a file URL with an absolute path. When the download ends, its directory must exist
    ///     and the app must be able to write there, so keep a security-scoped URL's access until then. A file there is
    ///     replaced, and so is a symbolic link, not what it points to; a directory there is not.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`; whether to use S3 Transfer Acceleration
    ///     instead of the client's `useAccelerateEndpoint`; and the bytes to download, such as `.closed(0 ... 1_023)`
    ///     for the first KiB, both ends included, or `.from(1_024)` for the rest of the object after it. S3 sends only
    ///     the bytes the object has, so a range past its end gives fewer.
    /// - Returns: The transfer's operation. Its `value` has `local` as `localURL`, whose file holds the object's bytes
    ///   as S3 stores them, not decoded for a `Content-Encoding` such as gzip, and the object as the response describes
    ///   it: its key as `path`, its whole size even for a range, its last-modified date, its ETag, quotes included, its
    ///   content type, its metadata without the `x-amz-meta-` prefix, and its version ID.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, and nothing is checked or sent. Otherwise the bucket is checked
    /// first, and a bucket that is not valid fails the operation before it returns. The range and `local` are checked
    /// next, then the path, so an invalid one presigns and sends nothing. `value` throws `S3Error.validation` for a
    /// `fromOutputs` name that `buckets` does not have, a `fromBucketInfo` bucket whose name or region is not valid, a
    /// range that starts below 0, a `local` that is not a file URL, has a relative path or names a directory, or a key
    /// that is empty, starts with "/" or is longer than 1,024 bytes in UTF-8; `S3Error.configuration` after `close()`,
    /// for a `fromIdentityID` path on a client without an identity ID provider, for a region, bucket or acceleration
    /// setting that S3's endpoint rules refuse, or in an app extension; `S3Error.credentials` if the identity ID
    /// provider fails, or the credentials provider does, after its retries when the provider's error says to retry with
    /// backoff; `S3Error.notFound` if the object or its bucket does not exist; `S3Error.accessDenied` if the
    /// credentials may not read the object, which S3 also answers for a missing object when they may not list the
    /// bucket; `S3Error.service` for other S3 errors, such as a range that starts past the object's end, a response
    /// that isn't the range asked for, or S3's 412 `PreconditionFailed` for an object that changed again after the
    /// download started over for it; `S3Error.localFile` if the device has no storage left for the download, `local`'s
    /// directory does not exist or is not a directory, a directory is at `local`, or the downloaded file can't be moved
    /// there; `S3Error.transfer` if, after the app restarts on macOS or visionOS, the download had not run
    /// for more than 7 days; `S3Error.cancelled` after `cancel()`; and `S3Error.unknown` for other failures, such as a
    /// network failure on the last attempt.
    @discardableResult
    func downloadFile(path: S3Path, local: URL, options: S3DownloadFileOptions = S3DownloadFileOptions()) -> S3Operation<S3DownloadResult> {
        core.download(
            path,
            bucket: options.bucket,
            useAccelerateEndpoint: options.useAccelerateEndpoint,
            range: options.bytesRange,
            to: .file(local)
        )
    }
}
