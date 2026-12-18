//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Lists one page of the objects whose keys start with `path`.
    ///
    /// It makes one ListObjectsV2 call. The path is a key prefix, used as given: "photos/" lists what is under that
    /// folder, while "photos" also lists "photos2/a.jpg". A directory bucket takes only a prefix that ends in "/", and
    /// only the "/" delimiter; S3 refuses others with `S3Error.service`. A prefix with no objects gives an empty page,
    /// and an empty path is `S3Error.validation`, so `list` never lists a whole bucket; `s3Client` can, for a bucket in
    /// `clientConfiguration.region` and with credentials that may list it without a prefix. After `close()` it throws
    /// at once; otherwise the options are checked first, then the bucket and the path, so an invalid one sends nothing.
    ///
    /// S3 is asked to URL-encode the keys and prefixes in its answer, and they are decoded, so a key, path or delimiter
    /// with a character XML 1.0 cannot carry, such as U+0001, works, and a carriage return stays one instead of being
    /// read as a line feed.
    ///
    /// - Parameters:
    ///   - path: The key prefix, or a resolver that builds it from the identity ID.
    ///   - options: Whether objects under nested prefixes are listed, the page size, the bucket when it is not
    ///     `clientConfiguration.bucket`, and the previous page's `nextToken`.
    /// - Returns: The page. `items` holds its objects, in key order except in a directory bucket, each with its key as
    ///   `path`, its size, its last-modified date and its ETag as S3 sends it, quotes included; a list returns no
    ///   content type, metadata or version ID. With `.exclude`, `excludedSubpaths` holds the nested prefixes S3
    ///   grouped, in full, such as "photos/2024/", and S3 counts each as one entry against `pageSize`; in a directory
    ///   bucket it also holds the prefixes of multipart uploads in progress, which may hold no object yet. `nextToken`
    ///   is set when more remain; an empty continuation token counts as none. On 32-bit watchOS (arm64_32), `size` is
    ///   `nil` for an object of 2 GiB or more, because the SDK reads the size into an `Int`.
    /// - Throws: `S3Error.validation` for a `pageSize` below 1 or above 2,147,483,647, an empty
    ///   `S3SubpathStrategy.exclude` delimiter, a path that is empty, starts with "/" or is longer than 1,024 bytes in
    ///   UTF-8, a `fromOutputs` name that `buckets` does not have, or a `fromBucketInfo` bucket whose name or region is
    ///   not valid; `S3Error.notFound` if the bucket does not exist; `S3Error.accessDenied` if the credentials may not
    ///   list the bucket; `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a client without an
    ///   identity ID provider, or for a region, bucket or `configureClient` endpoint setting that S3's endpoint rules
    ///   refuse, such as a region that is not a valid DNS name; `S3Error.credentials` if the credentials provider or
    ///   the identity ID provider fails; `S3Error.unknown` if S3's response has an object without a key, or a key or
    ///   prefix that could not be URL-decoded, or is marked as truncated but has no continuation token, or an empty
    ///   one; `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if the task is cancelled
    ///   before the request is sent, or before it fails.
    func list(path: S3Path, options: S3ListOptions = S3ListOptions()) async throws -> S3ListResult {
        try core.checkOpen()
        let delimiter = try options.subpathStrategy.delimiter
        try Self.validate(pageSize: options.pageSize)
        let context = core.context
        let target = try context.target(for: options.bucket)
        var paths = context.pathResolver()
        let prefix = try await paths.prefix(for: path)
        return try await core.listPage(
            prefix: prefix,
            in: target,
            delimiter: delimiter,
            pageSize: options.pageSize,
            token: options.nextToken
        )
    }
}

private extension AmplifyS3Client {
    /// S3 answers 0 with an empty page it reports as not truncated, whatever remains, and refuses a size above
    /// 2,147,483,647, such as `Int.max` on 64-bit platforms, with 400 `InvalidArgument`. Sizes above 1,000, the most S3
    /// returns, are sent as given.
    ///
    /// - Throws: `S3Error.validation` for a page size below 1 or above 2,147,483,647.
    static func validate(pageSize: Int) throws {
        guard (1 ... Int(Int32.max)).contains(pageSize) else {
            throw S3Error.validation(
                "pageSize is \(pageSize); it must be from 1 to \(Int32.max).",
                "Pass the most objects a page can hold, such as 1000, the most S3 returns on one page."
            )
        }
    }
}

extension ClientCore {
    /// One ListObjectsV2 page of the keys that start with `prefix`, through the SDK client for `target`'s region. It
    /// is never accelerated: a list moves no data.
    ///
    /// - Parameters:
    ///   - delimiter: Groups nested keys into `excludedSubpaths`; `nil` lists them as items.
    ///   - pageSize: Sent as `max-keys`; `nil` sends none, and S3 returns up to 1,000.
    ///   - token: The previous page's `nextToken`; `nil` reads the first page.
    /// - Throws: What `perform` throws for the call and for reading its answer, which is `S3Error.unknown` for an
    ///   object without a key, or a key or prefix that could not be URL-decoded, or for a page marked as truncated
    ///   without a continuation token, or with an empty one.
    func listPage(
        prefix: String,
        in target: BucketTarget,
        delimiter: String?,
        pageSize: Int?,
        token: String?
    ) async throws -> S3ListResult {
        let input = ListObjectsV2Input(
            bucket: target.bucketName,
            continuationToken: token,
            delimiter: delimiter,
            encodingType: .url,
            maxKeys: pageSize,
            prefix: prefix
        )
        // Read inside perform, so an answer that can't be read is logged, and after a cancel is the cancel.
        return try await perform("list the objects") {
            let output = try await context.client(for: target).listObjectsV2(input: input)
            return try Self.page(from: output)
        }
    }

    /// The page `output` holds, its keys and prefixes decoded if S3 says it URL-encoded them.
    ///
    /// - Throws: `S3Error.unknown` for an object without a key, or a key or prefix that could not be URL-decoded, or
    ///   for a page marked as truncated without a continuation token, or with an empty one.
    private static func page(from output: ListObjectsV2Output) throws -> S3ListResult {
        // S3 echoes EncodingType when it encoded the values; an endpoint that ignores the parameter sends them raw.
        let isEncoded = output.encodingType == .url
        let items = try (output.contents ?? []).map { object in
            guard let key = object.key else {
                throw S3Error.unknown("S3's list response has an object without a key.", checkListEndpoint)
            }
            // The SDK reads Size into an `Int`, so an unreadable value, or 2 GiB or more on arm64_32, is `nil`.
            return try S3Item(
                path: decoded(key, if: isEncoded),
                size: object.size.map(Int64.init),
                lastModified: object.lastModified,
                eTag: object.eTag
            )
        }
        // As in V2, a common prefix without a Prefix is skipped.
        let excludedSubpaths = try (output.commonPrefixes ?? []).compactMap(\.prefix).map {
            try decoded($0, if: isEncoded)
        }
        // An empty token is none, as Smithy's paginated trait says.
        let nextToken = output.nextContinuationToken.flatMap { $0.isEmpty ? nil : $0 }
        // A truncated page without a token would end a paging loop early, as if the listing were complete.
        if output.isTruncated == true, nextToken == nil {
            throw S3Error.unknown(
                "S3 marked a page as truncated but sent no continuation token.",
                S3ErrorMapper.Text.retry
            )
        }
        return S3ListResult(
            items: items,
            excludedSubpaths: excludedSubpaths,
            nextToken: nextToken
        )
    }

    /// The suggestion for a list answer that S3 itself never sends, which a retry would most likely get again.
    private static let checkListEndpoint = "Check any endpoint set in configureClient: S3 itself sends every key and "
        + "prefix, URL-encoded as asked."

    /// `value` as S3 sent it, or, if S3 says it URL-encoded it, decoded as botocore's `unquote_plus` decodes it: "+"
    /// becomes a space first, so a sent "%2B" stays a "+", then one percent-decoding pass, so "%2541" becomes "%41".
    ///
    /// - Throws: `S3Error.unknown` for a value that does not decode, rather than return the encoded text, which would
    ///   name another key.
    private static func decoded(_ value: String, if isEncoded: Bool) throws -> String {
        guard isEncoded else {
            return value
        }
        guard let decoded = value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
            throw S3Error.unknown(
                "S3's list response has a key or prefix that could not be URL-decoded.",
                checkListEndpoint
            )
        }
        return decoded
    }
}

extension S3SubpathStrategy {
    /// The delimiter ListObjectsV2 sends: none for `.include`.
    ///
    /// - Throws: `S3Error.validation` for an empty `.exclude` delimiter.
    var delimiter: String? {
        get throws {
            switch self {
            case .include:
                return nil
            case .exclude(let delimiter):
                guard !delimiter.isEmpty else {
                    throw S3Error.validation(
                        "The delimiter is empty.",
                        "Pass a delimiter such as \"/\", or use S3SubpathStrategy.include."
                    )
                }
                return delimiter
            }
        }
    }
}
