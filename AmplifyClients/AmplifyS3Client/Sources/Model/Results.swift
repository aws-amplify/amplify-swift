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
    /// When the URL expires: the time just before it was signed, rounded down to the whole second, plus the seconds it
    /// was signed for. S3 counts from the whole second the URL was signed in, which is no earlier, so, with the device
    /// clock right, it accepts the URL until then, and for longer by about as long as the credentials provider took to
    /// answer. It refuses it sooner if the credentials that signed it expire first, and refuses a URL valid for more
    /// than 7 days whatever this says.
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
    /// "photos/2024/"; empty for `.include`. In a directory bucket they also include the prefixes of multipart uploads
    /// in progress, which may hold no object yet.
    public let excludedSubpaths: [String]
    /// Pass this as `S3ListOptions.nextToken` to read the next page; `nil` on the last page.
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
    /// "photos/2024/"; empty for `.include`. In a directory bucket they also include the prefixes of multipart uploads
    /// in progress, which may hold no object yet. They are appended page by page, not deduplicated, so a prefix S3
    /// sends on two pages appears twice.
    public let excludedSubpaths: [String]

    public init(items: [S3Item], excludedSubpaths: [String]) {
        self.items = items
        self.excludedSubpaths = excludedSubpaths
    }
}

/// The result of `removeMany`: what S3 reported for each key, batch by batch, each batch's entries in S3's order, and
/// the keys it reported nothing for if the call stopped early.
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
        public let versionID: String?

        public init(path: String, code: String?, message: String?, versionID: String?) {
            self.path = path
            self.code = code
            self.message = message
            self.versionID = versionID
        }
    }

    /// The keys S3 reported as removed, including those of objects that did not exist. Each item has the key as `path`
    /// and, in a versioned bucket, the version ID of the delete marker S3 added as `versionID`; its other fields are
    /// `nil`, and `metadata` is empty.
    public let removedItems: [S3Item]
    /// The keys S3 did not remove.
    public let failures: [Failure]
    /// The keys S3 reported nothing for, as resolved and in the order of `paths`, duplicates included, because the
    /// call stopped once S3 had answered an earlier batch: the keys of the batch it stopped at and of every later
    /// batch. It stops at a batch when its task is cancelled before the batch is sent, and when the batch fails as a
    /// whole, in which case S3 may have removed some of that batch's objects. Empty when S3 answered every batch. Pass
    /// them to `removeMany` again, as `S3Path.fromString` paths, to finish: S3 answers a key that doesn't exist as
    /// removed.
    public let unsentPaths: [String]

    public init(removedItems: [S3Item], failures: [Failure], unsentPaths: [String] = []) {
        self.removedItems = removedItems
        self.failures = failures
        self.unsentPaths = unsentPaths
    }
}

/// What `AmplifyS3Client.handleBackgroundEvents(identifier:)` did with a background session's events. For `.handled`
/// and `.deferred`, call the completion handler, or complete the background task; an `.unrecognized` identifier isn't
/// the client's, so its events and completion handler go to their owner. An app that routes identifiers with
/// `AmplifyS3Client.isBackgroundSessionIdentifier(_:)` first, as the README does, can ignore it. May gain cases in a
/// minor release: switch with `@unknown default`.
@_spi(AmplifyExperimental)
public enum S3BackgroundEventsResult: Sendable, Hashable {
    /// It waited for the session's events and the work they started, until they were done, its 20 seconds ran out, or
    /// its task was cancelled; reading the bucket's store and opening its session go on if they hadn't finished.
    case handled
    /// The identifier is an `AmplifyS3Client` session's, but its events wait for a later call or launch: its bucket
    /// can't be found now, as when no client or transfer in the process has it and its transfer store is missing or
    /// can't be read; its store is out of reach, as before the device's first unlock after a restart; or the session
    /// can't open, as in an app extension. The system delivers them once a process opens the bucket's session.
    case deferred
    /// The identifier isn't an `AmplifyS3Client` session's: it isn't `com.amazonaws.amplify.storage.` followed by 16
    /// lowercase hex characters. On macOS and visionOS, where the client's transfers run in a default session, which
    /// gets no such events, no identifier is one.
    case unrecognized
}
