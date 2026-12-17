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
    ///   its UTF-8, which S3 decodes, but counts at its encoded size against its 2 KB metadata limit; no part carries
    ///   them. Its parts are `multipartUploadPartSize` bytes, doubled while the file would need 10,000 parts or more;
    ///   with server-side encryption, a file at or below the threshold is one part. Each part's bytes are first copied
    ///   to a file in the client's staging directory, which needs that much room on the device and is excluded from
    ///   backup, then sent with a PUT presigned for that part. On a device with data protection, a copy can be read once
    ///   the device has been unlocked since it restarted, whatever the file's own protection, so that a part can go
    ///   while the device is locked. A bucket's uploads run at most 4 parts at once between them, and only the parts go
    ///   through S3 Transfer Acceleration. CompleteMultipartUpload then makes the object from the parts. With SSE-KMS
    ///   and a customer managed key, the credentials need `kms:GenerateDataKey` and `kms:Decrypt` on the key, as for
    ///   any multipart upload with it.
    /// - It is saved in the bucket's transfer store once its key is known, and again when it pauses, resumes, starts
    ///   again after a restart, and ends, a multipart upload also with S3's upload ID and each part's ETag as S3 takes
    ///   it, so that `listTransfers` can return it after the app restarts. If the store can't save it, it runs on in
    ///   memory only. Once its operation has the result, it is forgotten. While no operation of it is held it runs on,
    ///   and its result stays in the store for `listTransfers`, for 7 days after it was saved, also when a progress
    ///   stream outlives the operation: a stream ends with the final snapshot, but carries no value or error. After a
    ///   restart, an upload that isn't paused and was last saved more than 7 days before fails with `S3Error.transfer`
    ///   instead of starting again if it has nothing in S3 to go on with: a single-part upload whose PUT no longer
    ///   runs, or a multipart upload that S3 hadn't given an upload ID. On iOS, tvOS and watchOS, whose background
    ///   session may report an earlier launch's PUT's end only after it lists its tasks, only the multipart upload
    ///   fails so, and a single-part upload starts again. A multipart upload with an upload ID is never failed for its
    ///   age: it is checked with ListParts and goes on with the parts S3 lacks, or completes or fails as HeadObject
    ///   decides, paused or not, as `listTransfers` describes. A paused upload waits for `resume()`, also when its file
    ///   is missing, as on a drive that isn't connected: `resume()` then fails it with `S3Error.localFile`, and aborts
    ///   its multipart upload, if the file is still missing. One whose file changed fails when the store is read.
    /// - A pause cancels the PUT, and a resume sends the whole file again, with a new URL. A pause can't stop a PUT
    ///   that URLSession has finished: the upload shows paused, and is saved as paused, until S3's response is handled,
    ///   then completes with it, and a PUT a resume started meanwhile is cancelled. A cancel in that time ends the
    ///   upload as `.cancelled`, and a resume that finds the file changed fails it with `S3Error.localFile`, though S3
    ///   has the object. A cancelled PUT may be stored too, if it reached S3 before the cancel: one a pause or a cancel
    ///   stops after its last byte leaves the upload paused or cancelled, and a resume then stores the file again, as a
    ///   second version in a versioned bucket; one a resume started may be stored after the PUT the upload completes
    ///   with, and is then the current version, while the result has the earlier version ID. A multipart upload's pause
    ///   cancels its parts' PUTs, and keeps the parts S3 has, which a resume doesn't send again; a pause can't stop its
    ///   CompleteMultipartUpload.
    /// - A cancel, a stall or a part that fails ends a multipart upload once its parts' PUTs have ended, after 30 s at
    ///   most, and `value` throws then. AbortMultipartUpload, which frees the parts S3 has and needs
    ///   `s3:AbortMultipartUpload`, is sent at the same time, and `value` doesn't wait for it. If it fails, the parts
    ///   stay in S3 until it is sent again, the next time the bucket's store is read, in a later launch or by a client
    ///   created once the store has closed, or until the bucket's lifecycle rule removes them, so give the bucket an
    ///   AbortIncompleteMultipartUpload rule. It isn't sent again for an upload the store didn't save, which ran in
    ///   memory only, nor once S3 has refused it with `AccessDenied`, as without `s3:AbortMultipartUpload`, nor once
    ///   the upload was last saved more than 7 days before: the lifecycle rule removes what is left. A cancel while
    ///   CreateMultipartUpload is in flight ends the upload only once the Create returns, which has no such bound, so
    ///   that the upload it makes is aborted. A cancel while CompleteMultipartUpload is in flight lets it decide, and
    ///   the HeadObject that checks its `NoSuchUpload`: the upload completes if it succeeds. A cancel while the
    ///   Complete waits to be sent again ends the upload at once.
    /// - A failed attempt is retried after a backoff when S3, the network or the credentials provider may let the next
    ///   one succeed: up to 3 times, up to 7 when S3 asks for fewer requests, and up to 9 over 45 to 90 seconds when
    ///   the device has no network connection or loses it; a resume starts the count again, and each part has a count
    ///   of its own, in which a part's presign that fails for a reason that may pass, such as a credentials provider
    ///   error whose `disposition` is `.retryWithBackoff`, and a part's task the session refuses count too. An expired
    ///   URL is presigned again at once. That isn't counted the first time, nor ever when the PUT waited longer than
    ///   its URL's 50 minutes to be sent, as one URLSession holds back can.
    /// - CompleteMultipartUpload has a count of its own: a failure that may pass, throttling, a lost connection and a
    ///   200 that names no object included, sends it again up to 9 times over 45 to 90 seconds. S3 answers one whose
    ///   first answer was lost with `NoSuchUpload`, so that answer is checked with HeadObject, which needs
    ///   `s3:GetObject`: an object of the file's size whose ETag is the one S3 makes from this upload's part ETags, the
    ///   MD5 of their digests then `-` and their count, and that S3 made no earlier than 15 minutes before the upload
    ///   started, completes the upload; otherwise it fails with `S3Error.notFound`, with no abort, since S3 has no
    ///   upload to abort.
    /// - With a stall timeout, the upload's `progressStallTimeout`, else the client's, an upload that sends no bytes
    ///   for that long, while a PUT, the upload's or a part's, has started sending and not sent its whole body, fails
    ///   with `S3Error.transfer`. A PUT that URLSession holds back, past the session's connections per host, or in a
    ///   background session that starts it later or waits until the device is online, isn't a stall. Once a PUT has
    ///   sent its whole body, URLSession's request timeout bounds the wait for S3's response instead, and a timeout is
    ///   retried.
    /// - `progress` counts the bytes sent out of the file's size: for a multipart upload, those of the parts S3 has and
    ///   of the parts being sent. The count never decreases: after a resume, which sends a PUT again from its first
    ///   byte, it stays until the new PUT passes it. Its state is `.waiting` until a PUT's task is resumed, after a
    ///   resume too, while a retry waits and while a multipart upload's parts wait for their turn; then `.inProgress`,
    ///   even while URLSession holds the PUT back. Once a cancel, a stall or a failed part ends a multipart upload, its
    ///   state is `.waiting` until its parts' PUTs have ended, after 30 s at most, and a CreateMultipartUpload in
    ///   flight has returned, then `.cancelled` or `.failed`.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - local: The file to upload: a file URL with an absolute path. URLSession reads the file again for each
    ///     attempt, and a multipart upload copies each part's bytes as the part starts, so it must stay there,
    ///     unchanged and readable, until the upload ends; keep a security-scoped URL's access until then. Each attempt
    ///     of one PUT sends it through a hard link the client makes as the attempt starts, so deleting it doesn't stop
    ///     an attempt that has started, and its storage is freed once that attempt ends; a file on another volume is
    ///     sent as it is. Each attempt after the first checks it first, and each part's copy checks it after copying,
    ///     and the upload fails if another file is there, or it has another size or modification date than when the
    ///     upload started.
    ///   - options: The metadata, without the `x-amz-meta-` prefix, sent as given or, as above, RFC 2047-encoded: ASCII
    ///     is the portable choice, since S3 may return other text RFC 2047-encoded. The bucket, when it is not
    ///     `clientConfiguration.bucket`; the content type, `application/octet-stream` when `nil`; whether to use S3
    ///     Transfer Acceleration instead of the client's `useAccelerateEndpoint`; the server-side encryption, the
    ///     bucket's default when `nil`; and the stall timeout, the client's when `nil`, none for `.disabled`.
    /// - Returns: The transfer's operation. Its `value` is the object as the upload made it: its key as `path`, the
    ///   file's size when the upload started, the ETag, quotes included, and the version ID from S3's response to the
    ///   PUT or to CompleteMultipartUpload, or from the HeadObject that checked a Complete's `NoSuchUpload`, and the
    ///   content type as sent and the metadata as given. Its `lastModified` is `nil`, since S3's response to the PUT or
    ///   the Complete has none. `getProperties` reads the object as S3 stores it: with its date, the metadata names in
    ///   lowercase, and the values without leading or trailing spaces.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, and nothing is checked or sent. Otherwise the bucket is checked
    /// first, then the stall timeout, and one that is not valid fails the operation before it returns. `local` is
    /// checked next, then the file there, then a multipart upload's headers, then the path, so an invalid one presigns
    /// and sends nothing. `value` throws `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, a
    /// `fromBucketInfo` bucket whose name or region is not valid, a `progressStallTimeout` of `.seconds(_:)` that isn't
    /// finite and greater than 0, a `local` that is not a file URL or has a relative path, a multipart upload's header
    /// that its CreateMultipartUpload can't send (a metadata name that an HTTP header's name can't hold, metadata names
    /// equal but for case, metadata over 2 KB as it sends it, a content type or a KMS key ID that isn't printable
    /// ASCII, or an empty KMS key ID), a key that is empty, starts with "/" or is longer than 1,024 bytes in UTF-8, or
    /// a file too large for 10,000 parts of 5 GiB; `S3Error.localFile` if nothing is at `local`, a directory, whether
    /// or not `local` ends in "/", or something else that is not a regular file is there, the app can't read it, it
    /// can't be read during the upload, an attempt after the first or a part's copy finds another file there, or one of
    /// another size or modification date, or, after the app restarts, it is missing, is another file, or has another
    /// size or modification date than when the upload started, or a part's copy could not be written to the staging
    /// directory, as on a device with no room left, or read from it; `S3Error.configuration` after `close()`, for a
    /// `fromIdentityID` path on a client without an identity ID provider, for a region, bucket or acceleration setting
    /// that S3's endpoint rules refuse, or in an app extension; `S3Error.credentials` if the identity ID provider
    /// fails, or the credentials provider does, after its retries when the provider's error says to retry with backoff;
    /// `S3Error.accessDenied` if the credentials may not write the object, or, with SSE-KMS and a customer managed key,
    /// may not use the key with `kms:GenerateDataKey` and `kms:Decrypt`; `S3Error.notFound` if the bucket does not
    /// exist, if S3 no longer has a multipart upload's upload, as after a lifecycle rule aborted it while it was
    /// paused, and the upload must start again, or if S3 answered its CompleteMultipartUpload with `NoSuchUpload` and
    /// HeadObject, which needs `s3:GetObject`, can't show that the upload made the object; `S3Error.service` for other
    /// S3 errors, such as an accelerated upload to a bucket without Transfer Acceleration; `S3Error.transfer` if the
    /// upload stalled, or, after the app restarts, had not run for more than 7 days and had no multipart upload in S3;
    /// `S3Error.cancelled` after `cancel()`; and `S3Error.unknown` for other failures, such as a network failure on the
    /// last attempt.
    @discardableResult
    func uploadFile(path: S3Path, local: URL, options: S3UploadFileOptions = S3UploadFileOptions()) -> S3Operation<S3UploadResult> {
        core.upload(path, from: local, options: options)
    }
}
