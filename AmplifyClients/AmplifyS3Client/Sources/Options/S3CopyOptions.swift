//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `copy`.
@_spi(AmplifyExperimental)
public struct S3CopyOptions: Sendable, Equatable {
    /// The source's bucket; `nil` means `clientConfiguration.bucket`. Only its name is sent, so its region is not used,
    /// but a `fromBucketInfo` bucket's region must still be valid, as for any `S3Bucket`.
    public let sourceBucket: S3Bucket?
    /// The destination's bucket; `nil` means `clientConfiguration.bucket`. The request goes to its region.
    public let destinationBucket: S3Bucket?

    public init(sourceBucket: S3Bucket? = nil, destinationBucket: S3Bucket? = nil) {
        self.sourceBucket = sourceBucket
        self.destinationBucket = destinationBucket
    }
}
