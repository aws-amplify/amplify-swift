//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Reads an object's size, last-modified date, ETag, content type, metadata and version ID without downloading it.
    ///
    /// It makes one HeadObject call. After `close()` it throws at once; otherwise the bucket and the path are checked
    /// first, so an invalid one sends nothing.
    ///
    /// With the device clock more than 15 minutes off, every call throws `S3Error.accessDenied`: the SDK corrects its
    /// clock from S3's error code, and a HEAD error has none. It works again once the SDK has corrected its clock on
    /// another call to the bucket, such as `list`, `remove` or `copy`, or once the device clock is set right.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: The object, with its key as `path`. `size` is `nil` if the response has no Content-Length, or one
    ///   that isn't a whole number of bytes. `eTag` is as S3 sends it, quotes included. `metadata` holds the
    ///   `x-amz-meta-` headers, matched in any case, without that prefix and with their names in lowercase, as S3
    ///   stores them. Their values are as S3 sends them, so a non-ASCII value comes back RFC 2047-encoded, such as
    ///   "=?UTF-8?B?Q2Fmw6k=?=" for "Café", and metadata that S3 can't send in a header is left out.
    /// - Throws: `S3Error.notFound` if the object or its bucket does not exist; `S3Error.accessDenied` if the
    ///   credentials may not read the object, which S3 also answers for a missing object when they may not list the
    ///   bucket, or if the device clock is more than 15 minutes off; `S3Error.validation` for a key that is empty,
    ///   starts with "/" or is longer than 1,024 bytes in UTF-8, a `fromOutputs` name that `buckets` does not have, or
    ///   a `fromBucketInfo` bucket whose name or region is not valid; `S3Error.configuration` after `close()`, for a
    ///   `fromIdentityID` path on a client without an identity ID provider, or for a region, bucket or
    ///   `configureClient` endpoint setting that S3's endpoint rules refuse, such as a region that is not a valid DNS
    ///   name; `S3Error.credentials` if the credentials provider or the identity ID provider fails; `S3Error.service`,
    ///   with `statusCode` 400 and no `s3ErrorCode`, if S3 refuses the credentials with 400, as for an expired session
    ///   token, or if the object is encrypted with a customer-provided key (SSE-C), which this client can't read;
    ///   `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if the task is cancelled by the
    ///   time the credentials provider answers, or before the request fails, while a later cancel doesn't stop a HEAD
    ///   that succeeds.
    func getProperties(path: S3Path, options: S3GetPropertiesOptions = S3GetPropertiesOptions()) async throws -> S3Item {
        try core.checkOpen()
        let context = core.context
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let key = try await paths.key(for: path)
        let recorder = HeadObjectRecorder()
        let output = try await core.perform("get the object's properties") {
            try await HeadObjectRecorder.$current.withValue(recorder) {
                let input = HeadObjectInput(bucket: target.bucketName, key: key)
                return try await context.client(for: target).headObject(input: input)
            }
        }
        // A service client that runs no interceptor, such as a test's, records nothing; its output is used then.
        let recorded = recorder.headers
        // The response's own value: the SDK's `Int` loses 2 GiB or more on arm64_32 and reads a bad value as 0.
        let size = if let recorded { recorded.size } else { output.contentLength.map(Int64.init) }
        return S3Item(
            path: key,
            size: size,
            lastModified: output.lastModified,
            eTag: output.eTag,
            contentType: output.contentType,
            // Matched in any case: the SDK takes only the headers named with a lowercase `x-amz-meta-`, as S3 sends them.
            metadata: recorded?.metadata ?? output.metadata ?? [:],
            versionID: output.versionId
        )
    }
}
