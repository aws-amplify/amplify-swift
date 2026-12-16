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
    /// Whether objects under nested prefixes are listed, or grouped into `excludedSubpaths`.
    public let subpathStrategy: S3SubpathStrategy
    /// The most entries the page holds, objects and `excludedSubpaths` together, from 1 to 2,147,483,647, the most S3's
    /// `max-keys` holds; any other size, `Int.max` on 64-bit platforms among them, is `S3Error.validation`. S3 returns
    /// at most 1,000, so a larger size gives up to 1,000.
    public let pageSize: Int
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// The previous page's `nextToken`, to read the page after it; `nil` reads the first page. Pass it with the same
    /// path, bucket and subpath strategy as the call that returned it.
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
