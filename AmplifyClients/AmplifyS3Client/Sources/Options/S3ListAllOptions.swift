//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `listAll`. There is no page size: each page asks for S3's default, up to 1,000 entries.
@_spi(AmplifyExperimental)
public struct S3ListAllOptions: Sendable, Equatable {
    /// Whether objects under nested prefixes are listed, or grouped into `excludedSubpaths`.
    public let subpathStrategy: S3SubpathStrategy
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?

    public init(subpathStrategy: S3SubpathStrategy = .include, bucket: S3Bucket? = nil) {
        self.subpathStrategy = subpathStrategy
        self.bucket = bucket
    }
}
