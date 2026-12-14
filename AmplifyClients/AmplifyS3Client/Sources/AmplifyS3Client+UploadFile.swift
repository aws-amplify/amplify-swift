//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Uploads a local file to an object: with one PUT when the file is at most `multipartUploadThreshold` bytes, and as
    /// a multipart upload when it is larger, or has `serverSideEncryption`.
    ///
    /// It returns at once. The transfer runs on the bucket's transfer URLSession, which on iOS, tvOS and watchOS is a
    /// background one, and the file is first checked off the cooperative thread pool.
    ///
    /// - One PUT has a URL presigned for 50 minutes, which carries the metadata as `x-amz-meta-` query items; the
    ///   content type is a header.
    /// - A multipart upload sends the content type, the metadata and the server-side encryption as headers of its
    ///   CreateMultipartUpload, a metadata value with text other than printable ASCII as an RFC 2047 encoded word of
    ///   its UTF-8, which S3 decodes; no part carries them. Its parts are `multipartUploadPartSize` bytes, doubled
    ///   while the file would need 10,000 parts or more; with server-side encryption, a file at or below the threshold
    ///   is one part. Each part's bytes are first copied to a file in the client's staging directory, which needs that
    ///   much room on the device, is excluded from backup and, off macOS, is protected with
    ///   `completeUntilFirstUserAuthentication`, whatever the app's default; the copy is then sent with a PUT presigned
    ///   for that part. A bucket's uploads run at most 4 parts at once between them, and only the parts go through S3
    ///   Transfer Acceleration. CompleteMultipartUpload then makes the object from the parts. With SSE-KMS and a
    ///   customer managed key, the credentials need `kms:GenerateDataKey` and `kms:Decrypt` on the key, as for any
    ///   multipart upload with it.
    /// - It is saved in the bucket's transfer store once its key is known, and again when it pauses, resumes, starts
    ///   again after a restart, and ends, a multipart upload also with S3's upload ID and each part's ETag as S3 takes
    ///   it, so that `listTransfers` can return it after the app restarts. If the store can't save it, it runs on in
    ///   memory only. Once its operation, or a progress stream that outlives it, has the result, it is forgotten; a
    ///   stream gets only the final snapshot. While neither is held it runs on, and its result stays in the store for
    ///   `listTransfers`, for 7 days after it was saved. After a restart, an upload that isn't paused, whose PUT or
    ///   parts no longer run, and that was last saved more than 7 days before fails with `S3Error.transfer` instead of
    ///   starting again, unless its multipart upload saved every part's ETag; a paused one whose file is as it was
    ///   isn't failed for its age and waits for `resume()`, but a paused multipart upload is still checked with
    ///   ListParts and may complete, or fail as HeadObject decides, as `listTransfers` describes.
    /// - A pause cancels the PUT, and a resume sends the whole file again, with a new URL: a PUT that doesn't finish
    ///   stores nothing. A pause can't stop a PUT that URLSession has finished: the upload shows paused, and is saved
    ///   as paused, until S3's response is handled, then completes with it, and a PUT a resume started meanwhile is
    ///   cancelled. A cancel in that time ends the upload as `.cancelled`, though S3 has the object. A multipart
    ///   upload's pause cancels its parts' PUTs, and keeps the parts S3 has, which a resume doesn't send again; a pause
    ///   can't stop its CompleteMultipartUpload.
    /// - A cancel, a stall or a part that fails ends a multipart upload once its parts' PUTs have ended, after 30 s at
    ///   most, and `value` throws then. AbortMultipartUpload, which frees the parts S3 has and needs
    ///   `s3:AbortMultipartUpload`, is sent at the same time, and `value` doesn't wait for it. If it fails, the parts
    ///   stay in S3 until it is sent again, the next time the bucket's store is read, in a later launch or by a client
    ///   created once the store has closed, or until the bucket's lifecycle rule removes them, so give the bucket an
    ///   AbortIncompleteMultipartUpload rule. A cancel while CompleteMultipartUpload is in flight lets it decide: the
    ///   upload completes if it succeeds.
    /// - A failed attempt is retried up to 3 times, after a backoff, when S3 or the network may let the next one
    ///   succeed, and a resume starts the count again; each part has a count of its own. An expired URL is presigned
    ///   again at once, which isn't counted the first time.
    /// - With a stall timeout, the upload's `progressStallTimeout`, else the client's, an upload that sends no bytes
    ///   for that long fails with `S3Error.transfer`. A PUT is watched from when its task is resumed, but not while
    ///   paused or waiting to retry, so one that URLSession holds back can stall too: past the session's connections
    ///   per host, 4 on iOS and 6 on macOS by default, or in a background session that starts it later. Uploads beyond
    ///   that limit to one bucket need a timeout longer than the uploads ahead of them take.
    /// - `progress` counts the bytes sent out of the file's size: for a multipart upload, those of the parts S3 has and
    ///   of the parts being sent. The count never decreases: after a resume, which sends a PUT again from its first
    ///   byte, it stays until the new PUT passes it. Its state is `.waiting` until a PUT's task is resumed, after a
    ///   resume too, while a retry waits and while a multipart upload's parts wait for their turn; then
    ///   `.inProgress`, even while URLSession holds the PUT back.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - local: The file to upload: a file URL with an absolute path. URLSession reads the file again for each
    ///     attempt, and a multipart upload copies each part's bytes as the part starts, so it must stay there,
    ///     unchanged and readable, until the upload ends; keep a security-scoped URL's access until then.
    ///   - options: The metadata, without the `x-amz-meta-` prefix, sent as given or, as above, RFC 2047-encoded: ASCII
    ///     is the portable choice, since S3 may return other text RFC 2047-encoded. The bucket, when it is not
    ///     `clientConfiguration.bucket`; the content type, `application/octet-stream` when `nil`; whether to use S3
    ///     Transfer Acceleration instead of the client's `useAccelerateEndpoint`; the server-side encryption, the
    ///     bucket's default when `nil`; and the stall timeout, the client's when `nil`, none at 0 or less.
    /// - Returns: The transfer's operation. Its `value` is the object as the upload made it: its key as `path`, the
    ///   file's size when the upload started, the ETag, quotes included, and the version ID from S3's response to the
    ///   PUT or to CompleteMultipartUpload, and the content type and the metadata as sent. Its `lastModified` is
    ///   `nil`, since S3's response has none. `getProperties` reads the object as S3 stores it: with its date, and the
    ///   metadata names in lowercase.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, and nothing is checked or sent. Otherwise the bucket is checked
    /// first, and a bucket that is not valid fails the operation before it returns. `local` is checked next, then the
    /// file there, then a multipart upload's metadata names and content type, then the path, so an invalid one
    /// presigns and sends nothing. `value` throws `S3Error.validation` for a `fromOutputs` name that `buckets` does not
    /// have, a `fromBucketInfo` bucket whose name or region is empty or contains whitespace, a `local` that is not a
    /// file URL or has a relative path, a multipart upload's metadata name that an HTTP header's name can't hold or
    /// content type that isn't printable ASCII, an empty key or one that starts with "/", or a file too large for
    /// 10,000 parts of 5 GiB; `S3Error.localFile` if nothing is at `local`, a directory, whether or not `local` ends in
    /// "/", or something else that is not a regular file is there, the app can't read it, it can't be read during the
    /// upload, it changed during a multipart upload, or, after the app restarts, is missing or has another size or
    /// modification date than when the upload started, or if a part's copy could not be written to the staging
    /// directory, as on a device with no room left; `S3Error.configuration` after `close()`, for a `fromIdentityID`
    /// path on a client without an identity ID provider, for a region, bucket or acceleration setting that S3's
    /// endpoint rules refuse, or in an app extension; `S3Error.credentials` if the credentials provider or the identity
    /// ID provider fails; `S3Error.accessDenied` if the credentials may not write the object, or, with SSE-KMS and a
    /// customer managed key, may not use the key with `kms:GenerateDataKey` and `kms:Decrypt`; `S3Error.notFound` if
    /// the bucket does not exist, or if S3 no longer has a multipart upload's upload, as after a lifecycle rule aborted
    /// it while it was paused, and the upload must start again; `S3Error.service` for other S3 errors, such as an
    /// accelerated upload to a bucket without Transfer Acceleration; `S3Error.transfer` if the upload stalled, or, after
    /// the app restarts, had not run for more than 7 days; `S3Error.cancelled` after `cancel()`; and `S3Error.unknown`
    /// for other failures, such as a network failure on the last attempt.
    @discardableResult
    func uploadFile(path: S3Path, local: URL, options: S3UploadFileOptions = S3UploadFileOptions()) -> S3Operation<S3UploadResult> {
        core.upload(path, from: local, options: options)
    }
}
