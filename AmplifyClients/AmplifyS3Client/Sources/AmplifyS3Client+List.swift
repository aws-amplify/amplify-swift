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
    /// only the "/" delimiter; S3 refuses others with `S3Error.service`. A prefix with no objects gives an empty page.
    /// The options are checked first, then the bucket and the path, so an invalid one sends nothing.
    ///
    /// S3 sends keys as XML, so a page with a key that XML 1.0 cannot carry, such as one with U+0001, cannot be read:
    /// every call for it throws `S3Error.unknown`, and retrying does not help.
    ///
    /// - Parameters:
    ///   - path: The key prefix, or a resolver that builds it from the identity ID.
    ///   - options: Whether objects under nested prefixes are listed, the page size, the bucket when it is not
    ///     `clientConfiguration.bucket`, and the previous page's `nextToken`.
    /// - Returns: The page. `items` holds its objects, in key order except in a directory bucket, each with its key as
    ///   `path`, its size, its last-modified date and its ETag as S3 sends it, quotes included; a list returns no
    ///   content type, metadata or version ID. With `.exclude`, `excludedSubpaths` holds the nested prefixes S3
    ///   grouped, in full, such as "photos/2024/", and S3 counts each as one entry against `pageSize`. `nextToken` is
    ///   set when more remain. On 32-bit watchOS (arm64_32), `size` is `nil` for an object of 2 GiB or more, because
    ///   the SDK reads the size into an `Int`.
    /// - Throws: `S3Error.validation` for a `pageSize` below 1 or above 2,147,483,647, an empty
    ///   `S3SubpathStrategy.exclude` delimiter, a path that is empty, starts with "/" or is longer than 1,024 bytes in
    ///   UTF-8, a `fromOutputs` name that `buckets` does not have, or a `fromBucketInfo` bucket whose name or region is
    ///   empty or contains whitespace; `S3Error.notFound` if the bucket does not exist; `S3Error.accessDenied` if the
    ///   credentials may not list the bucket; `S3Error.configuration` for a `fromIdentityID` path on a client without
    ///   an identity ID provider, or for a region, bucket or `configureClient` endpoint setting that S3's endpoint
    ///   rules refuse, such as a region that is not a valid DNS name; `S3Error.credentials` if the credentials provider
    ///   or the identity ID provider fails; `S3Error.unknown` if S3's response has an object without a key, or a key
    ///   that XML 1.0 cannot carry; `S3Error.service` or `S3Error.unknown` for other failures; `CancellationError` if
    ///   the task is cancelled before the request is sent, or before it fails.
    func list(path: S3Path, options: S3ListOptions = S3ListOptions()) async throws -> S3ListResult {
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
    /// - Throws: What `perform` throws, and `S3Error.unknown` for an object without a key.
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
            maxKeys: pageSize,
            prefix: prefix
        )
        let output = try await perform("list the objects") {
            try await context.client(for: target).listObjectsV2(input: input)
        }
        let items = try (output.contents ?? []).map { object in
            guard let key = object.key else {
                throw S3Error.unknown("S3's list response has an object without a key.", S3ErrorMapper.Text.retry)
            }
            // The SDK reads Size into an `Int`, so an unreadable value, or 2 GiB or more on arm64_32, is `nil`.
            return S3Item(path: key, size: object.size.map(Int64.init), lastModified: object.lastModified, eTag: object.eTag)
        }
        return S3ListResult(
            items: items,
            // As in V2, a common prefix without a Prefix is skipped.
            excludedSubpaths: (output.commonPrefixes ?? []).compactMap(\.prefix),
            nextToken: output.nextContinuationToken
        )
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
