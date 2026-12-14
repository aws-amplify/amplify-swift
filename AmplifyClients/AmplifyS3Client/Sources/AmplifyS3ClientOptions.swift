//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Client tuning; every field has a default.
///
/// Not `Sendable`: `configureClient` is consumed by `AmplifyS3Client.init` and never stored.
@_spi(AmplifyExperimental)
public struct AmplifyS3ClientOptions {
    /// Resolves `S3Path.fromIdentityID` paths; required only by them.
    public let identityIdProvider: AmplifyS3ClientIdentityIdProvider?
    /// How long a `getURL` URL is valid when its options set no expiry, in seconds.
    public let defaultURLExpiration: TimeInterval
    /// Whether presigned data requests use S3 Transfer Acceleration.
    public let useAccelerateEndpoint: Bool
    /// Uploads larger than this many bytes use multipart upload.
    public let multipartUploadThreshold: Int64
    /// The multipart part size in bytes, from 5 MiB to 5 GiB; it doubles while an upload would need 10,000 parts or more.
    public let multipartUploadPartSize: Int64
    /// Fails an upload that makes no progress for this long; `.disabled`, the default, turns it off. An upload's
    /// options can override it.
    public let progressStallTimeout: S3StallTimeout
    /// Customizes the S3 SDK client configuration; it runs once, in `AmplifyS3Client.init`.
    public let configureClient: AmplifyS3ClientSDKConfigurationProvider?

    public init(
        identityIdProvider: AmplifyS3ClientIdentityIdProvider? = nil,
        defaultURLExpiration: TimeInterval = 900,
        useAccelerateEndpoint: Bool = false,
        multipartUploadThreshold: Int64 = 5 * 1_024 * 1_024,
        multipartUploadPartSize: Int64 = 5 * 1_024 * 1_024,
        progressStallTimeout: S3StallTimeout = .disabled,
        configureClient: AmplifyS3ClientSDKConfigurationProvider? = nil
    ) {
        self.identityIdProvider = identityIdProvider
        self.defaultURLExpiration = defaultURLExpiration
        self.useAccelerateEndpoint = useAccelerateEndpoint
        self.multipartUploadThreshold = multipartUploadThreshold
        self.multipartUploadPartSize = multipartUploadPartSize
        self.progressStallTimeout = progressStallTimeout
        self.configureClient = configureClient
    }
}
