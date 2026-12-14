//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Uploads in-memory data to an object; for bytes already in a file, use `uploadFile`. The client first writes the
    /// data to a file of its own, then uploads that file as `uploadFile` does: with one PUT when it is at most
    /// `multipartUploadThreshold` bytes, and as a multipart upload when it is larger, or has `serverSideEncryption`.
    ///
    /// It returns at once. The data is written off the cooperative thread pool, a step at a time on the bucket's file
    /// queue, to a file in the client's staging directory in Application Support, which needs that much room on the
    /// device; a multipart upload then copies each part's bytes from that file, as `uploadFile`'s copies them from the
    /// app's. From then on the upload is `uploadFile`'s upload of that file: its requests, its retries, its stall
    /// timeout, pause, resume and cancel, and what it saves.
    ///
    /// - The client's file is excluded from backup and, off macOS, has the protection class
    ///   `completeUntilFirstUserAuthentication`, whatever the app's default, so the upload can run while the device is
    ///   locked.
    /// - It is saved in the bucket's transfer store once its key is known, with the client's file as the file to upload,
    ///   so that `listTransfers` can return it after the app restarts, and resume it from that file, with
    ///   `uploadFile`'s rules for an upload that had not run for 7 days and for a result no list has returned.
    /// - The client's file is deleted once the upload has ended, whether it completed, failed or was cancelled, and its
    ///   result is saved. A paused upload keeps it until it ends. A file of the client's that no transfer needs, as one
    ///   an ended launch left, is deleted the next time the bucket's store is read, unless another process of the app
    ///   uses the bucket's files then, as `listTransfers` describes.
    /// - `progress` counts the bytes sent out of `data.count`, from the first snapshot on. Its state is `.waiting` while
    ///   the data is written, or `.paused` if the upload is paused meanwhile; a pause or a resume then carries over to the
    ///   upload, and a cancel ends it at once and stops the write.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - data: The bytes to upload. The client holds them only until they are written to its file.
    ///   - options: The metadata, without the `x-amz-meta-` prefix, sent as given or, on a multipart upload,
    ///     RFC 2047-encoded, as `uploadFile` sends it: ASCII is the portable choice. The bucket, when it is not
    ///     `clientConfiguration.bucket`; the content type, `application/octet-stream` when `nil`; whether to use S3
    ///     Transfer Acceleration instead of the client's `useAccelerateEndpoint`; the server-side encryption, the
    ///     bucket's default when `nil`; and the stall timeout, the client's when `nil`, none at 0 or less.
    /// - Returns: The transfer's operation. Its `value` is the object as the upload made it: its key as `path`,
    ///   `data.count` as its size, the ETag, quotes included, and the version ID from S3's response to the PUT or to
    ///   CompleteMultipartUpload, and the content type and the metadata as sent. Its `lastModified` is `nil`, since S3's
    ///   response has none.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`. After `close()`, the
    /// operation has already failed when it returns, at 0 of `data.count` bytes, and nothing is written or sent.
    /// Otherwise the bucket is checked first, and a bucket that is not valid fails the operation before it returns. The
    /// data is written next, then a multipart upload's metadata names and content type are checked, then the path, so
    /// an invalid one presigns and sends nothing. `value` throws `S3Error.validation` for a `fromOutputs` name that
    /// `buckets` does not have, a `fromBucketInfo` bucket whose name or region is empty or contains whitespace, a
    /// multipart upload's metadata name that an HTTP header's name can't hold or content type that isn't printable
    /// ASCII, or an empty key or one that starts with "/"; `S3Error.localFile` if the data could not be written to the
    /// staging directory, as on a device with no room left, if the client's file went missing or could not be read
    /// during the upload, or if a part's copy could not be written there; `S3Error.configuration` after `close()`, for
    /// a `fromIdentityID` path on a client without an identity ID provider, for a region, bucket or acceleration
    /// setting that S3's endpoint rules refuse, or in an app extension; `S3Error.credentials` if the credentials
    /// provider or the identity ID provider fails; `S3Error.accessDenied` if the credentials may not write the object,
    /// or, with SSE-KMS and a customer managed key, may not use the key with `kms:GenerateDataKey` and `kms:Decrypt`;
    /// `S3Error.notFound` if the bucket does not exist, or if S3 no longer has a multipart upload's upload, as after a
    /// lifecycle rule aborted it while it was paused, and the upload must start again; `S3Error.service` for other S3
    /// errors, such as an accelerated upload to a bucket without Transfer Acceleration; `S3Error.transfer` if the
    /// upload stalled, or, after the app restarts, had not run for more than 7 days; `S3Error.cancelled` after
    /// `cancel()`; and `S3Error.unknown` for other failures, such as a network failure on the last attempt.
    @discardableResult
    func uploadData(path: S3Path, data: Data, options: S3UploadDataOptions = S3UploadDataOptions()) -> S3Operation<S3UploadResult> {
        core.upload(path, data: data, options: options)
    }
}
