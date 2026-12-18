//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `uploadData`.
@_spi(AmplifyExperimental)
public struct S3UploadDataOptions: Sendable, Equatable {
    /// User metadata, sent as `x-amz-meta-*`.
    public let metadata: [String: String]
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// The object's content type; `nil` sends `application/octet-stream`.
    public let contentType: String?
    /// Overrides the client's `useAccelerateEndpoint`; `nil` inherits it.
    public let useAccelerateEndpoint: Bool?
    /// Server-side encryption; `nil` uses the bucket's default.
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
