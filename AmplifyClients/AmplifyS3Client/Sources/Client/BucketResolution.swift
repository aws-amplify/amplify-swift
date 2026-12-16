//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

/// The bucket and region an operation's `S3Bucket` resolves to.
struct BucketTarget: Sendable, Hashable {
    let bucketName: String
    let region: String
}

extension TransferScope {
    /// This scope as the target of a request.
    var target: BucketTarget {
        BucketTarget(bucketName: bucket, region: region)
    }
}

extension ServiceContext {
    /// The bucket and region `bucket` names: `nil` is the configuration's `bucket` and `region`, `fromOutputs` the
    /// `buckets` entry with that name, and `fromBucketInfo` its own bucket name and region, as given.
    ///
    /// - Parameter option: For an operation that takes two buckets, the option `bucket` was passed as, such as
    ///   "S3CopyOptions.sourceBucket", which a `fromBucketInfo` bucket's texts then name.
    /// - Throws: `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, or a `fromBucketInfo`
    ///   bucket whose name or region is not valid.
    func target(for bucket: S3Bucket?, passedAs option: String? = nil) throws -> BucketTarget {
        let configuration = settings.configuration
        guard let bucket else {
            return BucketTarget(bucketName: configuration.bucket, region: configuration.region)
        }
        switch bucket.reference {
        case .outputs(let name):
            // `ClientSettings` checked every entry when the client was created.
            guard let info = configuration.buckets[name] else {
                throw Self.missingEntry(name, in: configuration.buckets)
            }
            return BucketTarget(bucketName: info.bucketName, region: info.region)
        case .bucketInfo(let info):
            try Self.validate(info, passedAs: option)
            return BucketTarget(bucketName: info.bucketName, region: info.region)
        }
    }

    /// The cached SDK client for `target`'s region, which in the default region is `s3Client` itself. It is never
    /// accelerated: `useAccelerateEndpoint` applies only to presigned requests. Each region's client is built on first
    /// use and kept for the AmplifyS3Client's life, so each region a `fromBucketInfo` bucket names keeps one.
    func client(for target: BucketTarget) -> any S3ServiceClient {
        clients.client(for: ServiceClientCache.Key(region: target.region, accelerate: false))
    }

    /// The scope whose coordinator runs `target`'s transfers: its bucket and region, under the client's
    /// `cacheIdentifier`.
    func scope(of target: BucketTarget) -> TransferScope {
        TransferScope(bucket: target.bucketName, region: target.region, cacheIdentifier: settings.cacheIdentifier)
    }

    /// The error for a `fromOutputs` name that `buckets` doesn't have, which points at the entry the name is the bucket
    /// name of, if there is one.
    private static func missingEntry(_ name: String, in buckets: [String: S3BucketInfo]) -> S3Error {
        // Sorted, so the same configuration always names the same entry.
        guard let entry = buckets.keys.sorted().first(where: { buckets[$0]?.bucketName == name }) else {
            return S3Error.validation(
                "No bucket named \(name.quoted) is in AmplifyS3ClientConfiguration.buckets.",
                "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
            )
        }
        return S3Error.validation(
            "AmplifyS3ClientConfiguration.buckets has no entry named \(name.quoted); it is the bucket name of the entry "
                + "\(entry.quoted).",
            "Pass S3Bucket.fromOutputs(name: \(entry.quoted)): fromOutputs takes an entry's name, not its bucket name."
        )
    }

    /// The checks `ClientSettings` makes on each `buckets` entry, in its order and with its suggestions and wording,
    /// which a test keeps the same. Bucket names are not private, so the texts name them, quoted with escapes, and
    /// `option` if there is one.
    private static func validate(_ info: S3BucketInfo, passedAs option: String?) throws {
        let nameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
        let regionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."
        let name = info.bucketName.quoted
        let passedAs = option.map { ", passed as \($0)," } ?? ""
        let subject = "The bucket in S3Bucket.fromBucketInfo\(passedAs)"
        guard !info.bucketName.isBlank else {
            throw S3Error.validation("\(subject) has an empty or blank bucket name.", nameSuggestion)
        }
        guard !info.bucketName.containsWhitespace else {
            throw S3Error.validation(
                "\(subject) has the bucket name \(name), which contains whitespace.",
                nameSuggestion
            )
        }
        guard info.bucketName.hasOnlyBucketNameCharacters else {
            throw S3Error.validation(
                "\(subject) has the bucket name \(name), which contains a character other than a letter, a digit, a "
                    + "period, a hyphen or an underscore.",
                "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
            )
        }
        guard ClientSettings.bucketNameLengths.contains(info.bucketName.count) else {
            throw S3Error.validation(
                "\(subject) has the bucket name \(name), which is \(info.bucketName.count) characters long; it must be "
                    + "from 3 to 255 characters.",
                nameSuggestion
            )
        }
        let region = info.region.quoted
        let regionSubject = "The bucket \(name) in S3Bucket.fromBucketInfo\(passedAs)"
        guard !info.region.isBlank else {
            throw S3Error.validation("\(regionSubject) has an empty or blank region.", regionSuggestion)
        }
        guard !info.region.containsWhitespace else {
            throw S3Error.validation(
                "\(regionSubject) has the region \(region), which contains whitespace.",
                regionSuggestion
            )
        }
        guard info.region.hasOnlyRegionCharacters else {
            throw S3Error.validation(
                "\(regionSubject) has the region \(region), which contains a character other than a lowercase letter, "
                    + "a digit or a hyphen.",
                regionSuggestion
            )
        }
    }
}

private extension String {
    /// The string in double quotes, with `"`, `\` and every character but printable ASCII escaped as in a Swift string
    /// literal, so a text that quotes it stays on one line and shows an invisible character.
    var quoted: String {
        var result = "\""
        for scalar in unicodeScalars {
            switch scalar {
            case "\"", "\\":
                result += "\\\(scalar)"
            case "\n":
                result += "\\n"
            case "\r":
                result += "\\r"
            case "\t":
                result += "\\t"
            case " " ... "~":
                result.unicodeScalars.append(scalar)
            default:
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            }
        }
        return result + "\""
    }
}
