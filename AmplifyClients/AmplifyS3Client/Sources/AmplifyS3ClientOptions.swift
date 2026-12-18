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
    /// How long a `getURL` URL is valid when its options set no expiry, in seconds, from 1 to 2^63, which is
    /// `TimeInterval(Int64.max)`; URLs are signed in whole seconds. S3 refuses a URL valid for more than 604,800
    /// seconds (7 days); the client signs one anyway and logs a warning, and a default above that also logs one when
    /// the client is created.
    public let defaultURLExpiration: TimeInterval
    /// Whether presigned data requests use S3 Transfer Acceleration.
    public let useAccelerateEndpoint: Bool
    /// Uploads larger than this many bytes use multipart upload; from 0 to 5 GiB, the largest single upload. So do
    /// uploads with server-side encryption, as one part at or below it. A multipart upload sends the metadata as
    /// headers, RFC 2047-encoding a value that isn't printable ASCII, which counts at its encoded size against S3's
    /// 2 KB metadata limit; see `S3UploadFileOptions.metadata`.
    public let multipartUploadThreshold: Int64
    /// The multipart part size in bytes, from 5 MiB to 5 GiB; it doubles while an upload would need 10,000 parts or more.
    public let multipartUploadPartSize: Int64
    /// Fails an upload that makes no progress for this long: `.seconds(_:)`, finite and greater than 0, or `.disabled`,
    /// the default, to turn it off. An upload's options can override it. It counts from the request's first bytes sent,
    /// so a request URLSession holds back, such as one past its connections per host, isn't a stall.
    public let progressStallTimeout: S3StallTimeout
    /// Keeps this client's transfers apart from other clients' in the same bucket and region: it lists, resumes and
    /// cleans up only transfers that clients with the same identifier started, or, if `nil`, the default, clients with
    /// none. Give each user's client its own, such as the user's identity ID, so that no user's saved transfers are
    /// listed to, or resumed with the credentials of, another user's client. It must not be empty.
    public let cacheIdentifier: String?
    /// Customizes the S3 SDK client configuration.
    ///
    /// It runs once, in `AmplifyS3Client.init`, after the region, signing region and credentials are set, so it can
    /// replace the credentials, and after S3 Express session auth is turned off, so directory buckets are signed with
    /// SigV4. If it turns session auth back on, then on directory buckets some credentials failures are not
    /// `S3Error.credentials`, and a call cancelled while its credentials resolve can still be sent. Amplify then wraps
    /// the credentials resolver and the HTTP engine. So a resolver it sets is the client's credentials: its failures
    /// are `S3Error.credentials`, and a call cancelled while it resolves is not sent. An engine it sets carries
    /// Amplify's user agent. Amplify's interceptors, such as one that reads HEAD responses' sizes and metadata, are
    /// added after any it sets. The clients for other regions and for acceleration copy the result, with their own
    /// region, signing region and acceleration. Changing the region or the signing region, or turning on acceleration,
    /// throws `S3Error.validation`.
    ///
    /// The SDK reads some settings before this runs. It builds the HTTP engine from `httpClientConfiguration`, so a
    /// new connect timeout, say, needs a new `httpClientEngine` too. It computes `retryStrategyOptions` from
    /// `maxAttempts` and `awsRetryMode`, so retries change through `retryStrategyOptions` alone.
    ///
    /// The transfer APIs move an object's bytes with URLSession, on URLs presigned with this configuration, so its HTTP
    /// engine, timeouts and retry strategy don't apply to those requests, only to the ones the SDK client sends, such
    /// as `list`'s, or a multipart upload's CreateMultipartUpload.
    ///
    /// The interceptors it adds also run when `getURL` presigns a URL, so a header one adds before signing is signed
    /// into the URL, and only a request that sends that header can use it.
    ///
    /// The configuration ignores endpoint URLs from the shared AWS config files and the environment, so requests and
    /// presigned URLs go to S3 unless this sets `endpoint`, or sets `ignoreConfiguredEndpointURLs` to false.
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
