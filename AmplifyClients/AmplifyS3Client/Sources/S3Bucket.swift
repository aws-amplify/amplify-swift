//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A bucket and its region.
@_spi(AmplifyExperimental)
public struct S3BucketInfo: Sendable, Hashable {
    /// The bucket's name.
    public let bucketName: String
    /// The bucket's region.
    public let region: String

    public init(bucketName: String, region: String) {
        self.bucketName = bucketName
        self.region = region
    }
}

/// Which bucket an operation targets; `nil` in an options value means `clientConfiguration.bucket`.
@_spi(AmplifyExperimental)
public struct S3Bucket: Sendable, Hashable {
    enum Reference: Sendable, Hashable {
        case outputs(name: String)
        case bucketInfo(S3BucketInfo)
    }

    let reference: Reference

    /// A bucket named in `clientConfiguration.buckets`.
    public static func fromOutputs(name: String) -> S3Bucket {
        S3Bucket(reference: .outputs(name: name))
    }

    /// A bucket given by name and region.
    public static func fromBucketInfo(_ bucketInfo: S3BucketInfo) -> S3Bucket {
        S3Bucket(reference: .bucketInfo(bucketInfo))
    }
}
