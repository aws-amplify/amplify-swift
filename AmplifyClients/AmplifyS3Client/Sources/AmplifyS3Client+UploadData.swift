//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Uploads in-memory data to an object; for bytes already in a file, use `uploadFile`. The client first resolves
    /// the key, then writes the data to a file of its own, then uploads that file to that key as `uploadFile` does:
    /// with one PUT when it is at most `multipartUploadThreshold` bytes, and as a multipart upload when it is larger,
    /// or has `serverSideEncryption`.
    ///
    /// It returns at once. The data is written off the cooperative thread pool, a step at a time on the bucket's file
    /// queue, to a file in the client's staging directory in Application Support, or in Caches on tvOS, where the
    /// system can purge it between launches. It needs that much room on the device: if the device reports less, the
    /// upload fails before anything is written. A multipart upload then copies each part's bytes from that file, as
    /// `uploadFile`'s copies them from the app's. From then on the upload is `uploadFile`'s upload of that file: its
    /// requests, its retries, its stall timeout, pause, resume and cancel, and what it saves. The stall timeout counts
    /// from a PUT's first bytes sent, so a PUT that URLSession holds back, past the session's connections per host, or
    /// in a background session that starts it later or waits until the device is online, isn't a stall.
    ///
    /// - The client's file is excluded from backup and, off macOS, has the protection class
    ///   `completeUntilFirstUserAuthentication`, whatever the app's default, so the upload can run while the device is
    ///   locked.
    /// - It is saved in the bucket's transfer store once its file is written, with the client's file as the file to
    ///   upload, so that `listTransfers` can return it after the app restarts, and resume it from that file, with
    ///   `uploadFile`'s rules for an upload that had not run for 7 days and for a result no list has returned.
    /// - The client's file is deleted once the upload has ended, whether it completed, failed or was cancelled, and its
    ///   result is saved. A paused upload keeps it until it ends. A file of the client's that no transfer needs, as one
    ///   an ended launch left, is deleted the next time the bucket's store is read, unless another process of the app
    ///   uses the bucket's files then, as `listTransfers` describes.
    /// - `progress` counts the bytes sent out of `data.count`, from the first snapshot on. Its state is `.waiting`
    ///   while its key resolves and the data is written, or `.paused` if the upload is paused meanwhile; a pause or a
    ///   resume then carries over to the upload, and a cancel ends it at once and stops the write.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - data: The bytes to upload. The client holds them only until its key is known and they are written to its
    ///     file.
    ///   - options: The metadata, without the `x-amz-meta-` prefix, sent as given or, on a multipart upload, RFC
    ///     2047-encoded, as `uploadFile` sends it: ASCII is the portable choice, since S3 may return other text RFC
    ///     2047-encoded. The bucket, when it is not `clientConfiguration.bucket`; the content type,
    ///     `application/octet-stream` when `nil`; whether to use S3 Transfer Acceleration instead of the client's
    ///     `useAccelerateEndpoint`; the server-side encryption, the bucket's default when `nil`; and the stall timeout,
    ///     the client's when `nil`, none for `.disabled`.
    /// - Returns: The transfer's operation. Its `value` is the object as the upload made it: its key as `path`,
    ///   `data.count` as its size, the ETag, quotes included, and the version ID from S3's response to the PUT or to
    ///   CompleteMultipartUpload, or from the HeadObject that checked a Complete's `NoSuchUpload`, and the content type
    ///   as sent and the metadata as given. Its `lastModified` is `nil`, since S3's response to the PUT or the Complete
    ///   has none. `getProperties` reads the object as S3 stores it: with its date, the metadata names in lowercase, and
    ///   the values without leading or trailing spaces.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, at 0 of `data.count` bytes, and nothing is written or sent.
    /// Otherwise the bucket is checked first, then the stall timeout, then a key that needs no identity ID to check: a
    /// `fromString` path's key, or whether the client has an identity ID provider for a `fromIdentityID` path. One that
    /// is not valid fails the operation before it returns, and nothing is written. Then a `fromIdentityID` path's key
    /// is resolved, as the upload starts, so an identity ID provider that fails, or a key it resolves to that is not
    /// valid, fails the upload with nothing written. The data is written next, unless the device reports less free
    /// storage than `data.count`, then a multipart upload's headers are checked. `value` throws `S3Error.validation`
    /// for a `fromOutputs` name that `buckets` does not have, a `fromBucketInfo` bucket whose name or region is not
    /// valid, a `progressStallTimeout` of `.seconds(_:)` that isn't finite and greater than 0, a multipart upload's
    /// header that its CreateMultipartUpload can't send (a metadata name that an HTTP header's name can't hold,
    /// metadata names equal but for case, metadata over 2 KB as it sends it, a content type or a KMS key ID that isn't
    /// printable ASCII, or an empty KMS key ID), or a key that is empty, starts with "/" or is longer than 1,024 bytes
    /// in UTF-8; `S3Error.localFile` if the data could not be written to the staging directory, as on a device that
    /// reports less free storage than `data.count`, or runs out of it during the write, if the client's file went
    /// missing, changed or could not be read during the upload, after the app restarts included, or if a part's copy
    /// could not be written there or read from there; `S3Error.configuration` after `close()`, for a `fromIdentityID`
    /// path on a client without an identity ID provider, for a region, bucket or acceleration setting that S3's
    /// endpoint rules refuse, or in an app extension; `S3Error.credentials` if the identity ID provider fails, or the
    /// credentials provider does, after its retries when the provider's error says to retry with backoff;
    /// `S3Error.accessDenied` if the credentials may not write the object, or, with SSE-KMS and a customer managed key,
    /// may not use the key with `kms:GenerateDataKey` and `kms:Decrypt`; `S3Error.notFound` if the bucket does not
    /// exist, if S3 no longer has a multipart upload's upload, as after a lifecycle rule aborted it while it was
    /// paused, and the upload must start again, or if S3 answered its CompleteMultipartUpload with `NoSuchUpload` and
    /// HeadObject, which needs `s3:GetObject`, can't show that the upload made the object; `S3Error.service` for other
    /// S3 errors, such as an accelerated upload to a bucket without Transfer Acceleration; `S3Error.transfer` if the
    /// upload stalled, or, after the app restarts, had not run for more than 7 days; `S3Error.cancelled` after
    /// `cancel()`; and `S3Error.unknown` for other failures, such as a network failure on the last attempt.
    @discardableResult
    func uploadData(path: S3Path, data: Data, options: S3UploadDataOptions = S3UploadDataOptions()) -> S3Operation<S3UploadResult> {
        core.upload(path, data: data, options: options)
    }
}
