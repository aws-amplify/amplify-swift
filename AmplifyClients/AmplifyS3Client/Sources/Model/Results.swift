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

/// The result of `removeMany`: what S3 reported for each key, batch by batch, each batch's entries in S3's order.
@_spi(AmplifyExperimental)
public struct S3RemoveManyResult: Sendable, Equatable {
    /// A key S3 did not remove, with S3's reason.
    public struct Failure: Sendable, Equatable {
        /// The object key.
        public let path: String
        /// S3's error code, such as "AccessDenied".
        public let code: String?
        /// S3's message. Unlike an `S3Error`'s texts, it can hold the key.
        public let message: String?
        /// The version ID S3 reported. S3 sends one only for a version the request names, and `removeMany` names none.
        public let versionId: String?

        public init(path: String, code: String?, message: String?, versionId: String?) {
            self.path = path
            self.code = code
            self.message = message
            self.versionId = versionId
        }
    }

    /// The keys S3 reported as removed, including those of objects that did not exist. Each item has the key as `path`
    /// and, in a versioned bucket, the version ID of the delete marker S3 added as `versionId`; its other fields are
    /// `nil`, and `metadata` is empty.
    public let removedItems: [S3Item]
    /// The keys S3 did not remove.
    public let failures: [Failure]

    public init(removedItems: [S3Item], failures: [Failure]) {
        self.removedItems = removedItems
        self.failures = failures
    }
}
