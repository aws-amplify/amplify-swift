//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The result of `uploadFile` and `uploadData`.
@_spi(AmplifyExperimental)
public struct S3UploadResult: Sendable, Equatable {
    /// The uploaded object.
    public let item: S3Item

    public init(item: S3Item) {
        self.item = item
    }
}

/// The result of `downloadFile`.
@_spi(AmplifyExperimental)
public struct S3DownloadResult: Sendable, Equatable {
    /// The downloaded object.
    public let item: S3Item
    /// Where the object was written.
    public let localURL: URL

    public init(item: S3Item, localURL: URL) {
        self.item = item
        self.localURL = localURL
    }
}

/// The result of `downloadData`.
@_spi(AmplifyExperimental)
public struct S3DownloadDataResult: Sendable, Equatable {
    /// The downloaded object.
    public let item: S3Item
    /// The object's bytes, or the requested range of them.
    public let data: Data

    public init(item: S3Item, data: Data) {
        self.item = item
        self.data = data
    }
}

/// The result of `getURL`.
@_spi(AmplifyExperimental)
public struct S3GetURLResult: Sendable, Equatable {
    /// The presigned URL.
    public let url: URL
    /// When the URL expires. S3 counts from the whole second the URL was signed in, so it usually refuses it up to a
    /// second earlier, and sooner if the credentials that signed it expire first. It refuses a URL valid for more than
    /// 7 days whatever this says.
    public let expiresAt: Date

    public init(url: URL, expiresAt: Date) {
        self.url = url
        self.expiresAt = expiresAt
    }
}

/// One page of `list` results.
@_spi(AmplifyExperimental)
public struct S3ListResult: Sendable, Equatable {
    /// The objects on this page, in key order; a directory bucket sends them unordered. A list gives each its key,
    /// size, last-modified date and ETag, but no content type, metadata or version ID.
    public let items: [S3Item]
    /// The prefixes `S3SubpathStrategy.exclude` grouped nested objects under, in full and in S3's order, such as
    /// "photos/2024/"; empty for `.include`.
    public let excludedSubpaths: [String]
    /// Pass this as `S3ListOptions.nextToken` to read the next page; `nil` on the last page, and for a `pageSize` of 0.
    public let nextToken: String?

    /// Whether another page follows.
    public var hasNextPage: Bool {
        nextToken != nil
    }

    public init(items: [S3Item], excludedSubpaths: [String], nextToken: String?) {
        self.items = items
        self.excludedSubpaths = excludedSubpaths
        self.nextToken = nextToken
    }
}

/// The result of `listAll`: every page's entries together, so there is no next token.
@_spi(AmplifyExperimental)
public struct S3ListAllResult: Sendable, Equatable {
    /// The objects whose keys start with the path, in key order; a directory bucket sends them unordered. With
    /// `.exclude`, only those directly under the path. A list gives each its key, size, last-modified date and ETag,
    /// but no content type, metadata or version ID.
    public let items: [S3Item]
    /// The prefixes `S3SubpathStrategy.exclude` grouped nested objects under, in full and in S3's order, such as
    /// "photos/2024/"; empty for `.include`.
    public let excludedSubpaths: [String]

    public init(items: [S3Item], excludedSubpaths: [String]) {
        self.items = items
        self.excludedSubpaths = excludedSubpaths
    }
}

/// The result of `removeMany`.
@_spi(AmplifyExperimental)
public struct S3RemoveManyResult: Sendable, Equatable {
    /// An object S3 did not remove.
    public struct Failure: Sendable, Equatable {
        public let path: String
        /// The S3 error code.
        public let code: String?
        public let message: String?
        public let versionId: String?

        public init(path: String, code: String?, message: String?, versionId: String?) {
            self.path = path
            self.code = code
            self.message = message
            self.versionId = versionId
        }
    }

    /// The removed objects.
    public let removedItems: [S3Item]
    /// The objects S3 did not remove.
    public let failures: [Failure]

    public init(removedItems: [S3Item], failures: [Failure]) {
        self.removedItems = removedItems
        self.failures = failures
    }
}
