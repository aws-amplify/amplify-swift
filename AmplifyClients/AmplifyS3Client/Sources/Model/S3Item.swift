//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// An object in a bucket.
@_spi(AmplifyExperimental)
public struct S3Item: Sendable, Equatable {
    /// The object key.
    public let path: String
    /// The size in bytes.
    public let size: Int64?
    public let lastModified: Date?
    /// The entity tag, as S3 returns it.
    public let eTag: String?
    public let contentType: String?
    /// User metadata, without the `x-amz-meta-` prefix.
    public let metadata: [String: String]
    /// The version ID, when the bucket is versioned. For an item from `remove` or `removeMany`, it is the ID of the
    /// delete marker S3 added, not of a version of the object, and "null" when versioning is suspended.
    public let versionID: String?

    public init(
        path: String,
        size: Int64? = nil,
        lastModified: Date? = nil,
        eTag: String? = nil,
        contentType: String? = nil,
        metadata: [String: String] = [:],
        versionID: String? = nil
    ) {
        self.path = path
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
        self.contentType = contentType
        self.metadata = metadata
        self.versionID = versionID
    }
}
