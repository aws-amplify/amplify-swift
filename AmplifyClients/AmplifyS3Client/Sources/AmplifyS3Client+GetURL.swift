//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Presigns a URL that an HTTP client can use to download (`.get`) or upload (`.put`) the object at `path`.
    ///
    /// Signing sends nothing to S3, so a URL is returned whether or not the object exists. With
    /// `validateObjectExistence`, a GET URL is presigned only after one HeadObject finds the object; a PUT URL never
    /// checks. After `close()` it throws at once; otherwise the expiry is checked before anything else, then the bucket
    /// and the path, so an invalid one signs and sends nothing. The scheme's default port, such as a `configureClient`
    /// endpoint's `:443`, is removed from the URL, as V2 does; any other port is kept.
    ///
    /// The HeadObject is never accelerated, and is sent before the URL's endpoint is resolved. So with acceleration on,
    /// an endpoint that the rules refuse only for acceleration, as for a bucket name with a dot, fails after the
    /// HeadObject, and a missing object fails as `S3Error.notFound` first.
    ///
    /// The URL is signed with the `host` header alone, so any HTTP client can use it, unless an HTTP interceptor set in
    /// `configureClient` adds a header before signing: the URL is then signed with that header too, and works only for
    /// a request that sends it. A `.put` URL carries no server-side encryption, so S3 refuses its upload where a bucket
    /// policy requires encryption headers; `uploadFile` and `uploadData` can send them.
    ///
    /// The URL is valid for `expires`, or `defaultURLExpiration` when that is `nil`, in whole seconds rounded down, so
    /// it never lasts longer than asked. Anyone who has it can use it until then. It stops working when the credentials
    /// that signed it expire, even before `expiresAt`, so a URL signed with temporary credentials, such as Cognito's,
    /// lasts at most as long as they do; the client does not shorten the expiry to fit them. S3 refuses a URL valid for
    /// more than 7 days (604,800 seconds) when it is used; the client signs one anyway, and logs a warning when it
    /// returns it.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - options: The expiry, the bucket when it is not `clientConfiguration.bucket`, the method, the existence
    ///     check, and whether to use S3 Transfer Acceleration instead of the client's `useAccelerateEndpoint`.
    /// - Returns: The URL, and `expiresAt`: the time just before signing, rounded down to the whole second, plus the
    ///   seconds it was signed for. S3 may accept the URL for longer, by about as long as the credentials provider took
    ///   to answer.
    /// - Throws: `S3Error.validation` for an expiry below 1 second, above 2^63 seconds or NaN, a key that is empty,
    ///   starts with "/" or is longer than 1,024 bytes in UTF-8, a `fromOutputs` name that `buckets` does not have, or
    ///   a `fromBucketInfo` bucket whose name or region is not valid; `S3Error.configuration` after `close()`, for a
    ///   `fromIdentityID` path on a client without an identity ID provider, for a region, bucket, acceleration or
    ///   `configureClient` endpoint setting that S3's endpoint rules refuse, such as acceleration for a bucket name
    ///   that contains a dot, or for an endpoint or HTTP interceptor set in `configureClient` with which the SDK builds
    ///   no URL; `S3Error.credentials` if the credentials provider, a resolver set in `configureClient`, or the
    ///   identity ID provider fails; for a GET with `validateObjectExistence`, `S3Error.notFound` if the object or its
    ///   bucket does not exist, `S3Error.accessDenied` if the credentials may not read the object, which S3 also
    ///   answers for a missing object when they may not list the bucket, or if the device clock is more than 15 minutes
    ///   off, and `S3Error.service`, with `statusCode` 400 and no `s3ErrorCode`, if S3 refuses the credentials with
    ///   400, as for an expired session token, or if the object is encrypted with a customer-provided key (SSE-C),
    ///   which this client can't read; `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError`
    ///   if the task is cancelled by the time the credentials provider, or a resolver set in `configureClient`, answers
    ///   for signing the URL, even once the HeadObject is sent; a later cancel still gets the URL.
    func getURL(path: S3Path, options: S3GetURLOptions = S3GetURLOptions()) async throws -> S3GetURLResult {
        try core.checkOpen()
        let context = core.context
        let seconds = try Self.signedSeconds(for: options.expires ?? context.settings.defaultURLExpiration)
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let key = try await paths.key(for: path)
        // As in V2, a PUT URL skips the check: its object need not exist yet.
        if options.validateObjectExistence, options.method == .get {
            _ = try await core.perform("check that the object exists") {
                try await context.client(for: target).headObject(input: HeadObjectInput(bucket: target.bucketName, key: key))
            }
        }
        let accelerate = options.useAccelerateEndpoint ?? context.settings.useAccelerateEndpoint
        // S3 counts from the whole second the URL is signed in, which is this one or a later one.
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let url = try await core.perform("create the URL") {
            try await context.presigner.url(options.method, key: key, in: target, seconds: seconds, accelerate: accelerate)
        }
        // Once signed, so a call that throws logs no warning.
        Self.warnIfLongerThanS3Accepts(seconds)
        return S3GetURLResult(url: url, expiresAt: start.addingTimeInterval(seconds))
    }
}

extension AmplifyS3Client {
    /// Logs a warning if `expiry`, rounded down as `getURL` signs it, is longer than S3 accepts. `expiry` must be in
    /// `ClientSettings.urlExpirationRange`.
    static func warnIfTheDefaultExpiryIsTooLong(_ expiry: TimeInterval) {
        let seconds = expiry.rounded(.down)
        if seconds > longestURLLifetimeS3Accepts {
            AmplifyLogging.logger(for: "AmplifyS3Client").warn(
                "defaultURLExpiration is \(UInt64(seconds)) seconds, but S3 refuses a presigned URL that is valid for "
                    + "more than 604800 seconds (7 days)."
            )
        }
    }
}

private extension AmplifyS3Client {
    /// The longest a presigned URL can be valid for S3 to accept it, 7 days.
    static let longestURLLifetimeS3Accepts: TimeInterval = 604_800

    /// `expiry` in whole seconds, rounded down so a URL never lasts longer than asked.
    ///
    /// - Throws: `S3Error.validation` unless `expiry` is from 1 to 2^63 seconds.
    static func signedSeconds(for expiry: TimeInterval) throws -> TimeInterval {
        // `contains` is false for a NaN and the infinities.
        guard ClientSettings.urlExpirationRange.contains(expiry) else {
            throw S3Error.validation(
                "expires is \(expiry) seconds; it must be from 1 to "
                    + "\(UInt64(ClientSettings.urlExpirationRange.upperBound)) seconds.",
                "Pass a number of seconds, such as 900 for 15 minutes, or nil to use defaultURLExpiration."
            )
        }
        return expiry.rounded(.down)
    }

    /// Logs a warning if a URL signed for `seconds` is valid for longer than S3 accepts.
    static func warnIfLongerThanS3Accepts(_ seconds: TimeInterval) {
        // Signed anyway: V2 returns such a URL, so a cap would make bridged calls throw (D21).
        if seconds > longestURLLifetimeS3Accepts {
            AmplifyLogging.logger(for: "AmplifyS3Client").warn(
                "The URL's expiry is \(UInt64(seconds)) seconds, but S3 refuses a presigned URL that is valid for more "
                    + "than 604800 seconds (7 days)."
            )
        }
    }
}
