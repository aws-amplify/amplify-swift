//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Lists the objects whose keys start with `path`, or with `.exclude` only those directly under it, reading
    /// ListObjectsV2 pages until one has no continuation token.
    ///
    /// The path is a key prefix, used as given, as in `list`. A directory bucket takes only a prefix that ends in "/",
    /// and only the "/" delimiter; S3 refuses others with `S3Error.service`. After `close()` it throws at once;
    /// otherwise the options are checked first, then the bucket and the path, once for the whole listing, so an invalid
    /// one sends nothing. Each page is one ListObjectsV2 call that asks for S3's default page size, up to 1,000
    /// entries, through the SDK client for the bucket's region, with the previous page's continuation token; an empty
    /// token counts as none. The task is checked for a cancel before each page, but the client is not checked again: a
    /// listing that started before `close()` reads every page. If a page fails, its error is thrown and nothing is
    /// returned, not even the pages before it. A page that S3 marks as truncated but sends without a token fails too,
    /// as does one whose token S3 already sent: the first would pass a partial listing off as complete, and the second
    /// would repeat pages forever.
    ///
    /// The whole listing is held in memory; to read a large prefix a page at a time, use `list`. The pages are separate
    /// requests, so an object written or removed while they run may or may not be listed.
    ///
    /// - Parameters:
    ///   - path: The key prefix, or a resolver that builds it from the identity ID.
    ///   - options: Whether objects under nested prefixes are listed, and the bucket when it is not
    ///     `clientConfiguration.bucket`.
    /// - Returns: Every page's entries, in the order S3 sent them. `items` holds the objects, in key order except in a
    ///   directory bucket, each as `list` gives it: its key as `path`, its size, its last-modified date and its ETag,
    ///   but no content type, metadata or version ID. With `.exclude`, `items` holds only the objects directly under
    ///   the path, and `excludedSubpaths` the nested prefixes S3 grouped, in full, such as "photos/2024/"; in a
    ///   directory bucket `excludedSubpaths` also holds the prefixes of multipart uploads in progress, which may hold
    ///   no object yet. On 32-bit watchOS (arm64_32), `size` is `nil` for an object of 2 GiB or more, because the SDK
    ///   reads the size into an `Int`.
    /// - Throws: `S3Error.validation` for an empty `S3SubpathStrategy.exclude` delimiter, a path that is empty, starts
    ///   with "/" or is longer than 1,024 bytes in UTF-8, a `fromOutputs` name that `buckets` does not have, or a
    ///   `fromBucketInfo` bucket whose name or region is not valid; `S3Error.notFound` if the bucket does not exist;
    ///   `S3Error.accessDenied` if the credentials may not list the bucket; `S3Error.configuration` after `close()`,
    ///   for a `fromIdentityID` path on a client without an identity ID provider, or for a region, bucket or
    ///   `configureClient` endpoint setting that S3's endpoint rules refuse; `S3Error.credentials` if the credentials
    ///   provider or the identity ID provider fails; `S3Error.unknown` if S3's response has an object without a key, or
    ///   a key or prefix that could not be URL-decoded, if S3 marks a page as truncated but sends no continuation
    ///   token, or an empty one, or if it sends a continuation token it already sent, which would repeat pages forever;
    ///   `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if the task is cancelled before
    ///   a page's request is sent, or before it fails. A cancel while the last page is in flight returns the listing.
    func listAll(path: S3Path, options: S3ListAllOptions = S3ListAllOptions()) async throws -> S3ListAllResult {
        try core.checkOpen()
        let delimiter = try options.subpathStrategy.delimiter
        let context = core.context
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let prefix = try await paths.prefix(for: path)
        var items: [S3Item] = []
        var excludedSubpaths: [String] = []
        var token: String?
        // By UTF-8 bytes, as they are sent: String equality would match a canonically equivalent token.
        var seenTokens: Set<[UInt8]> = []
        repeat {
            try Task.checkCancellation()
            let page = try await core.listPage(prefix: prefix, in: target, delimiter: delimiter, pageSize: nil, token: token)
            if let next = page.nextToken, !seenTokens.insert(Array(next.utf8)).inserted {
                // As in `perform`, a failure after a cancel is the cancel.
                try Task.checkCancellation()
                throw S3Error.unknown("S3 returned a continuation token it had already sent.", S3ErrorMapper.Text.retry)
            }
            items += page.items
            excludedSubpaths += page.excludedSubpaths
            token = page.nextToken
        } while token != nil
        return S3ListAllResult(items: items, excludedSubpaths: excludedSubpaths)
    }
}
