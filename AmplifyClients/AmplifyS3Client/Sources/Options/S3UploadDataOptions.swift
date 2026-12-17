//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `uploadData`, which uploads its data as `uploadFile` uploads a file, with the same options.
@_spi(AmplifyExperimental)
public struct S3UploadDataOptions: Sendable, Equatable {
    /// User metadata, sent as `x-amz-meta-*`: as query items of one PUT, and as headers of a multipart upload's
    /// CreateMultipartUpload, which sends a value with text other than printable ASCII as an RFC 2047 encoded word of
    /// its UTF-8, for S3 to decode. S3 takes at most 2 KB of metadata, its names and its values as sent: one PUT counts
    /// the UTF-8, and on a multipart upload an encoded value counts at about 4/3 of its UTF-8 bytes plus 12. A
    /// multipart upload fails with `S3Error.validation`, before any request, for metadata over 2 KB counted that way,
    /// for a name with a character an HTTP header's name can't hold, and for two names equal but for case, which it
    /// would send as one header. ASCII is the portable choice. A value's leading and trailing spaces don't come back:
    /// a header's value doesn't hold them, and S3 returns metadata as headers, as a multipart upload sends it.
    public let metadata: [String: String]
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// The object's content type; `nil` sends `application/octet-stream`. A multipart upload fails with
    /// `S3Error.validation` for one that isn't printable ASCII.
    public let contentType: String?
    /// Overrides the client's `useAccelerateEndpoint`; `nil` inherits it.
    public let useAccelerateEndpoint: Bool?
    /// Server-side encryption; `nil` uses the bucket's default. It is sent on CreateMultipartUpload, since a presigned
    /// PUT can't carry it, so an upload with it is a multipart upload: of one part, at or below the threshold, and its
    /// object's ETag is a multipart one, such as `"…-1"`, not the data's MD5. With SSE-KMS and a customer managed key,
    /// the credentials then need `kms:GenerateDataKey` and `kms:Decrypt` on the key, and a key ID that is empty or
    /// isn't printable ASCII fails the upload with `S3Error.validation`.
    public let serverSideEncryption: S3ServerSideEncryption?
    /// Overrides the client's `progressStallTimeout` for this upload; `nil` uses the client's, and `.disabled` turns it
    /// off. As there, `.seconds(_:)` must be finite and greater than 0. It counts from the request's first bytes sent,
    /// so a request URLSession holds back, such as one past its connections per host, isn't a stall.
    public let progressStallTimeout: S3StallTimeout?

    public init(
        metadata: [String: String] = [:],
        bucket: S3Bucket? = nil,
        contentType: String? = nil,
        useAccelerateEndpoint: Bool? = nil,
        serverSideEncryption: S3ServerSideEncryption? = nil,
        progressStallTimeout: S3StallTimeout? = nil
    ) {
        self.metadata = metadata
        self.bucket = bucket
        self.contentType = contentType
        self.useAccelerateEndpoint = useAccelerateEndpoint
        self.serverSideEncryption = serverSideEncryption
        self.progressStallTimeout = progressStallTimeout
    }
}
