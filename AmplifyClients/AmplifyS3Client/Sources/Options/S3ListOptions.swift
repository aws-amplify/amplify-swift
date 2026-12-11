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
    /// The most entries the page holds, objects and `excludedSubpaths` together. Negative is `S3Error.validation`; 0
    /// and sizes above 1,000 are sent as given, and S3 returns at most 1,000. 0 gives an empty page with no
    /// `nextToken`, since S3 reports it as not truncated whatever remains. S3 refuses a size above 2,147,483,647, the
    /// most its `max-keys` holds, so on 64-bit platforms such a size, `Int.max` among them, is `S3Error.service`.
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
