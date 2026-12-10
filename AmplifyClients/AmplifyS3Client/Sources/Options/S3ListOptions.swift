//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `list`.
@_spi(AmplifyExperimental)
public struct S3ListOptions: Sendable, Equatable {
    /// Whether objects under nested prefixes are returned.
    public let subpathStrategy: S3SubpathStrategy
    /// The most objects to return; S3 returns at most 1,000 per page.
    public let pageSize: Int
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// The previous page's `nextToken`.
    public let nextToken: String?

    public init(
        subpathStrategy: S3SubpathStrategy = .include,
        pageSize: Int = 1_000,
        bucket: S3Bucket? = nil,
        nextToken: String? = nil
    ) {
        self.subpathStrategy = subpathStrategy
        self.pageSize = pageSize
        self.bucket = bucket
        self.nextToken = nextToken
    }
}
