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
    public let identityIDProvider: AmplifyS3ClientIdentityIDProvider?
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
    /// Keeps this client's transfers apart from other clients' in the same bucket and region: it lists, resumes and
    /// cleans up only transfers that clients with the same identifier started, or, if `nil`, the default, clients with
    /// none. Give each user's client its own, such as the user's identity ID, so that no user's saved transfers are
    /// listed to, or resumed with the credentials of, another user's client. It must not be empty.
    public let cacheIdentifier: String?
    /// Customizes the S3 SDK client configuration; it runs once, in `AmplifyS3Client.init`.
    ///
    /// The transfer APIs move an object's bytes with URLSession, on URLs presigned with this configuration, so its HTTP
    /// engine, timeouts and retry strategy don't apply to those requests, only to the ones the SDK client sends, such
    /// as `list`'s, or a multipart upload's CreateMultipartUpload.
    public let configureClient: AmplifyS3ClientSDKConfigurationProvider?

    public init(
        identityIDProvider: AmplifyS3ClientIdentityIDProvider? = nil,
        defaultURLExpiration: TimeInterval = 900,
        useAccelerateEndpoint: Bool = false,
        multipartUploadThreshold: Int64 = 5 * 1_024 * 1_024,
        multipartUploadPartSize: Int64 = 5 * 1_024 * 1_024,
        progressStallTimeout: S3StallTimeout = .disabled,
        cacheIdentifier: String? = nil,
        configureClient: AmplifyS3ClientSDKConfigurationProvider? = nil
    ) {
        self.identityIDProvider = identityIDProvider
        self.defaultURLExpiration = defaultURLExpiration
        self.useAccelerateEndpoint = useAccelerateEndpoint
        self.multipartUploadThreshold = multipartUploadThreshold
        self.multipartUploadPartSize = multipartUploadPartSize
        self.progressStallTimeout = progressStallTimeout
        self.cacheIdentifier = cacheIdentifier
        self.configureClient = configureClient
    }
}
