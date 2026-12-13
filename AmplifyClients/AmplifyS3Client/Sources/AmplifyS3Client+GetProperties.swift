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
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: The object, with its key as `path`. `eTag` is as S3 sends it, quotes included. `metadata` holds the
    ///   `x-amz-meta-` headers without that prefix, their names in lowercase, as S3 stores them. On 32-bit watchOS
    ///   (arm64_32), `size` is 0 for an object of 2 GiB or more, because the SDK reads the size into an `Int`.
    /// - Throws: `S3Error.notFound` if the object or its bucket does not exist; `S3Error.accessDenied` if the
    ///   credentials may not read the object, which S3 also answers for a missing object when they may not list the
    ///   bucket; `S3Error.validation` for an empty key or one that starts with "/", a `fromOutputs` name that `buckets`
    ///   does not have, or a `fromBucketInfo` bucket whose name or region is empty or contains whitespace;
    ///   `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a client without an identity ID
    ///   provider, or for a region, bucket or `configureClient` endpoint setting that S3's endpoint rules refuse, such
    ///   as a region that is not a valid DNS name; `S3Error.credentials` if the credentials provider or the identity ID
    ///   provider fails; `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if the task is
    ///   cancelled before the request is sent, or before it fails.
    func getProperties(path: S3Path, options: S3GetPropertiesOptions = S3GetPropertiesOptions()) async throws -> S3Item {
        try core.checkOpen()
        let context = core.context
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let key = try await paths.key(for: path)
        let output = try await core.perform("get the object's properties") {
            try await context.client(for: target).headObject(input: HeadObjectInput(bucket: target.bucketName, key: key))
        }
        return S3Item(
            path: key,
            // The SDK reads Content-Length into an `Int`, so an unreadable value, or 2 GiB or more on arm64_32, is 0.
            size: output.contentLength.map(Int64.init),
            lastModified: output.lastModified,
            eTag: output.eTag,
            contentType: output.contentType,
            // The SDK takes the headers named with a lowercase `x-amz-meta-`, as S3 sends them, and strips that prefix.
            metadata: output.metadata ?? [:],
            versionId: output.versionId
        )
    }
}
