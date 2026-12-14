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
    ///   again after a restart, and ends, so that `listTransfers` can return it after the app restarts. If the store
    ///   can't save it, it runs on in memory only. Once its operation, or a progress stream that outlives it, has the
    ///   result, it is forgotten; a stream gets only the final snapshot. While neither is held it runs on, and its
    ///   result stays in the store for `listTransfers`, for 7 days after it was saved. After a restart, a download that
    ///   isn't paused, whose task no longer runs, and that was last saved more than 7 days before fails with
    ///   `S3Error.transfer` instead of starting again, as `listTransfers` describes; a paused one waits for `resume()`,
    ///   however long.
    /// - `local` is written only once every byte has arrived, and a file there is replaced in one step, so a failed
    ///   download leaves it as it was. On another volume than the client's staging directory, such as a Mac's external
    ///   drive, the download is first copied beside `local`. A replaced file's own attributes are not kept: the new
    ///   file is backed up as a file the app writes there would be and, where the platform protects files, has its
    ///   directory's protection class. While the device is locked a file can't be given the `complete` class, so a
    ///   download that ends then keeps the class of the client's staged files, `completeUntilFirstUserAuthentication`,
    ///   and a warning is logged.
    /// - A pause keeps what URLSession has downloaded, and a resume continues from there; a download whose object has
    ///   changed starts again, once. A failed attempt is retried up to 3 times, after a backoff. `progress` counts the
    ///   bytes received, which never decrease. All of these work as for `downloadData`. A pause or a cancel that comes
    ///   once the file is being moved does nothing: the download ends as the move does.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - local: The file to write: a file URL with an absolute path. When the download ends, its directory must exist
    ///     and the app must be able to write there, so keep a security-scoped URL's access until then. A file there is
    ///     replaced; a directory there is not.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`; whether to use S3 Transfer Acceleration
    ///     instead of the client's `useAccelerateEndpoint`; and the bytes to download, both ends included, such as
    ///     `0...1_023` for the first KiB. S3 sends only the bytes the object has, so a range past its end gives fewer.
    /// - Returns: The transfer's operation. Its `value` has `local` as `localURL`, and the object as the response
    ///   describes it: its key as `path`, its whole size even for a range, its last-modified date, its ETag, quotes
    ///   included, its content type, its metadata without the `x-amz-meta-` prefix, and its version ID.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, and nothing is checked or sent. Otherwise the bucket is checked
    /// first, and a bucket that is not valid fails the operation before it returns. The range and `local` are checked
    /// next, then the path, so an invalid one presigns and sends nothing. `value` throws `S3Error.validation` for a
    /// `fromOutputs` name that `buckets` does not have, a `fromBucketInfo` bucket whose name or region is empty or
    /// contains whitespace, a range that starts below 0, a `local` that is not a file URL, has a relative path or names
    /// a directory, or an empty key or one that starts with "/"; `S3Error.configuration` after `close()`, for a
    /// `fromIdentityID` path on a client without an identity ID provider, for a region, bucket or acceleration setting
    /// that S3's endpoint rules refuse, or in an app extension; `S3Error.credentials` if the credentials provider or
    /// the identity ID provider fails; `S3Error.notFound` if the object or its bucket does not exist;
    /// `S3Error.accessDenied` if the credentials may not read the object, which S3 also answers for a missing object
    /// when they may not list the bucket; `S3Error.service` for other S3 errors, such as a range that starts past the
    /// object's end, or S3's 412 `PreconditionFailed` for an object that changed again after the download started over
    /// for it; `S3Error.localFile` if `local`'s directory does not exist, a directory is at `local`, or the downloaded
    /// file can't be moved there; `S3Error.transfer` if, after the app restarts, the download had not run for more than
    /// 7 days; `S3Error.cancelled` after `cancel()`; and `S3Error.unknown` for other failures, such as a network failure
    /// on the last attempt.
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
