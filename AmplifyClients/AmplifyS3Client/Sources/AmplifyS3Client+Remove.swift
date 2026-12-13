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
    /// Removes one object.
    ///
    /// It makes one DeleteObject call for the key, through the SDK client for the bucket's region, never with Transfer
    /// Acceleration. After `close()` it throws at once; otherwise the bucket and the path are checked first, so an
    /// invalid one sends nothing. S3 answers a key that does not exist as it answers one it removed, so removing an
    /// object that does not exist succeeds.
    ///
    /// Without versioning, S3 deletes the object for good. With versioning, it adds a delete marker, which hides the
    /// object from reads and lists, and keeps the object's versions; when versioning is suspended, it also deletes the
    /// version whose ID is null, if there is one.
    ///
    /// - Parameters:
    ///   - path: The object's key, or a resolver that builds it from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: An item with the key as `path`, and as `versionId` the version ID S3 returns: with versioning, the
    ///   delete marker's, not one of the object's; `nil` without. S3 returns nothing else about the object, so the
    ///   other fields are `nil` and `metadata` is empty.
    /// - Throws: `S3Error.accessDenied` if the credentials may not remove the object; `S3Error.notFound` if the bucket
    ///   does not exist; `S3Error.validation` for an empty key or one that starts with "/", a `fromOutputs` name that
    ///   `buckets` does not have, or a `fromBucketInfo` bucket whose name or region is empty or contains whitespace;
    ///   `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a client without an identity ID
    ///   provider, or for a region, bucket or `configureClient` endpoint setting that S3's endpoint rules refuse, such
    ///   as a region that is not a valid DNS name; `S3Error.credentials` if the credentials provider or the identity ID
    ///   provider fails; `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if the task is
    ///   cancelled before the request is sent, or before it fails. A request that succeeds after a cancel returns the
    ///   item, since S3 removed the object.
    @discardableResult
    func remove(path: S3Path, options: S3RemoveOptions = S3RemoveOptions()) async throws -> S3Item {
        try core.checkOpen()
        let context = core.context
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let key = try await paths.key(for: path)
        let output = try await core.perform("remove the object") {
            try await context.client(for: target).deleteObject(input: DeleteObjectInput(bucket: target.bucketName, key: key))
        }
        return S3Item(path: key, versionId: output.versionId)
    }
}
