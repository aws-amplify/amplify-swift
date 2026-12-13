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
    /// How long a `getURL` URL is valid when its options set no expiry, in seconds, from 1 to `Int64.max`; URLs are
    /// signed in whole seconds. S3 refuses a URL valid for more than 604,800 seconds (7 days); the client signs one
    /// anyway, and logs a warning.
    public let defaultURLExpiration: TimeInterval
    /// Whether presigned data requests use S3 Transfer Acceleration.
    public let useAccelerateEndpoint: Bool
    /// Uploads larger than this many bytes use multipart upload; from 0 to 5 GiB, the largest single upload. So do
    /// uploads with server-side encryption, as one part at or below it. A multipart upload sends the metadata as
    /// headers, RFC 2047-encoding a value that isn't printable ASCII; see `S3UploadFileOptions.metadata`.
    public let multipartUploadThreshold: Int64
    /// The multipart part size in bytes, from 5 MiB to 5 GiB; it doubles while an upload would need 10,000 parts or more.
    public let multipartUploadPartSize: Int64
    /// Fails an upload that makes no progress for this many seconds; finite and greater than 0, or `nil` to turn it off.
    /// It counts from when the upload's request is handed to URLSession, so a request URLSession holds back, such as
    /// one past its connections per host, counts as making no progress.
    public let progressStallTimeout: TimeInterval?
    /// Customizes the S3 SDK client configuration.
    ///
    /// It runs once, in `AmplifyS3Client.init`, after the region, signing region and credentials are set, so it can
    /// replace the credentials, and after S3 Express session auth is turned off, so directory buckets are signed with
    /// SigV4. If it turns session auth back on, then on directory buckets some credentials provider failures are not
    /// `S3Error.credentials`, and a call cancelled while its credentials resolve can still be sent. Amplify then wraps
    /// the HTTP engine for its user agent, so a custom engine is wrapped too. The clients for other regions and for
    /// acceleration copy the result, with their own region, signing region and acceleration. Changing the region or
    /// turning on acceleration throws `S3Error.validation`.
    ///
    /// The SDK reads some settings before this runs. It builds the HTTP engine from `httpClientConfiguration`, so a
    /// new connect timeout, say, needs a new `httpClientEngine` too. It computes `retryStrategyOptions` from
    /// `maxAttempts` and `awsRetryMode`, so retries change through `retryStrategyOptions` alone.
    public let configureClient: AmplifyS3ClientSDKConfigurationProvider?

    public init(
        identityIdProvider: AmplifyS3ClientIdentityIdProvider? = nil,
        defaultURLExpiration: TimeInterval = 900,
        useAccelerateEndpoint: Bool = false,
        multipartUploadThreshold: Int64 = 5 * 1_024 * 1_024,
        multipartUploadPartSize: Int64 = 5 * 1_024 * 1_024,
        progressStallTimeout: TimeInterval? = nil,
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
