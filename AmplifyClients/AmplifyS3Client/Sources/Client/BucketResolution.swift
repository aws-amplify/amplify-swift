//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

/// The bucket and region an operation's `S3Bucket` resolves to.
struct BucketTarget: Sendable, Hashable {
    let bucketName: String
    let region: String
}

extension TransferScope {
    /// This scope as the target of a request.
    var target: BucketTarget {
        BucketTarget(bucketName: bucket, region: region)
    }
}

extension ServiceContext {
    /// The bucket and region `bucket` names: `nil` is the configuration's `bucket` and `region`, `fromOutputs` the
    /// `buckets` entry with that name, and `fromBucketInfo` its own bucket name and region, as given.
    ///
    /// - Throws: `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, or a `fromBucketInfo`
    ///   bucket whose name or region is not valid.
    func target(for bucket: S3Bucket?) throws -> BucketTarget {
        let configuration = settings.configuration
        guard let bucket else {
            return BucketTarget(bucketName: configuration.bucket, region: configuration.region)
        }
        switch bucket.reference {
        case .outputs(let name):
            // `ClientSettings` checked every entry when the client was created.
            guard let info = configuration.buckets[name] else {
                throw S3Error.validation(
                    "No bucket named \"\(name)\" is in AmplifyS3ClientConfiguration.buckets.",
                    "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
                )
            }
            return BucketTarget(bucketName: info.bucketName, region: info.region)
        case .bucketInfo(let info):
            try Self.validate(info)
            return BucketTarget(bucketName: info.bucketName, region: info.region)
        }
    }

    /// The cached SDK client for `target`'s region, which in the default region is `s3Client` itself. It is never
    /// accelerated: `useAccelerateEndpoint` applies only to presigned requests.
    func client(for target: BucketTarget) -> any S3ServiceClient {
        clients.client(for: ServiceClientCache.Key(region: target.region, accelerate: false))
    }

    /// The scope whose coordinator runs `target`'s transfers: its bucket and region, under the client's
    /// `cacheIdentifier`.
    func scope(of target: BucketTarget) -> TransferScope {
        TransferScope(bucket: target.bucketName, region: target.region, cacheIdentifier: settings.cacheIdentifier)
    }

    /// The checks `ClientSettings` makes on each `buckets` entry, in its order and with its suggestions and wording,
    /// which a test keeps the same. Bucket names are not private, so the texts name them.
    private static func validate(_ info: S3BucketInfo) throws {
        let nameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
        let regionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."
        guard !info.bucketName.isBlank else {
            throw S3Error.validation(
                "The bucket in S3Bucket.fromBucketInfo has an empty or blank bucket name.",
                nameSuggestion
            )
        }
        guard !info.bucketName.containsWhitespace else {
            throw S3Error.validation(
                "The bucket in S3Bucket.fromBucketInfo has the bucket name \"\(info.bucketName)\", which contains whitespace.",
                nameSuggestion
            )
        }
        guard info.bucketName.hasOnlyBucketNameCharacters else {
            throw S3Error.validation(
                "The bucket in S3Bucket.fromBucketInfo has the bucket name \"\(info.bucketName)\", which contains a "
                    + "character other than a letter, a digit, a period, a hyphen or an underscore.",
                "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
            )
        }
        guard ClientSettings.bucketNameLengths.contains(info.bucketName.count) else {
            throw S3Error.validation(
                "The bucket in S3Bucket.fromBucketInfo has the bucket name \"\(info.bucketName)\", which is "
                    + "\(info.bucketName.count) characters long; it must be from 3 to 255 characters.",
                nameSuggestion
            )
        }
        guard !info.region.isBlank else {
            throw S3Error.validation(
                "The bucket \"\(info.bucketName)\" in S3Bucket.fromBucketInfo has an empty or blank region.",
                regionSuggestion
            )
        }
        guard !info.region.containsWhitespace else {
            throw S3Error.validation(
                "The bucket \"\(info.bucketName)\" in S3Bucket.fromBucketInfo has the region \"\(info.region)\", which "
                    + "contains whitespace.",
                regionSuggestion
            )
        }
        guard info.region.hasOnlyRegionCharacters else {
            throw S3Error.validation(
                "The bucket \"\(info.bucketName)\" in S3Bucket.fromBucketInfo has the region \"\(info.region)\", which "
                    + "contains a character other than a lowercase letter, a digit or a hyphen.",
                regionSuggestion
            )
        }
    }
}
