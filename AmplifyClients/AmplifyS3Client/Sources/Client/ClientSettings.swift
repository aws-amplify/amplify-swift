//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A client's configuration and option values, validated when the client is created.
struct ClientSettings: Sendable, Equatable {
    /// The smallest multipart part size S3 accepts, 5 MiB.
    static let minimumPartSize: Int64 = 5 * 1_024 * 1_024
    /// The largest multipart part size S3 accepts, 5 GiB.
    static let maximumPartSize: Int64 = 5 * 1_024 * 1_024 * 1_024
    /// The largest object one PUT can upload, 5 GiB.
    static let maximumSingleUploadSize: Int64 = 5 * 1_024 * 1_024 * 1_024
    /// The URL expiries the client accepts, in seconds: S3's minimum of 1, up to `TimeInterval(Int64.max)`, which is
    /// 2^63, so that V2's largest `Int` expiry bridges.
    static let urlExpirationRange: ClosedRange<TimeInterval> = 1 ... TimeInterval(Int64.max)
    /// The lengths a bucket name can have: 3 to 63, or up to 255 for a us-east-1 bucket made before March 2018.
    static let bucketNameLengths: ClosedRange<Int> = 3 ... 255

    let configuration: AmplifyS3ClientConfiguration
    let defaultURLExpiration: TimeInterval
    let useAccelerateEndpoint: Bool
    let multipartUploadThreshold: Int64
    let multipartUploadPartSize: Int64
    let progressStallTimeout: S3StallTimeout
    let cacheIdentifier: String?

    /// Throws `S3Error.validation` naming the first invalid value: the configuration's, then the options'.
    init(configuration: AmplifyS3ClientConfiguration, options: AmplifyS3ClientOptions) throws {
        try Self.validate(configuration)
        try Self.validate(options)
        self.configuration = configuration
        self.defaultURLExpiration = options.defaultURLExpiration
        self.useAccelerateEndpoint = options.useAccelerateEndpoint
        self.multipartUploadThreshold = options.multipartUploadThreshold
        self.multipartUploadPartSize = options.multipartUploadPartSize
        self.progressStallTimeout = options.progressStallTimeout
        self.cacheIdentifier = options.cacheIdentifier
    }

    /// The default bucket and every `buckets` entry, each with its region, under the client's `cacheIdentifier`.
    var configuredScopes: Set<TransferScope> {
        var scopes: Set = [
            TransferScope(bucket: configuration.bucket, region: configuration.region, cacheIdentifier: cacheIdentifier)
        ]
        for info in configuration.buckets.values {
            scopes.insert(TransferScope(bucket: info.bucketName, region: info.region, cacheIdentifier: cacheIdentifier))
        }
        return scopes
    }

    private static func validate(_ configuration: AmplifyS3ClientConfiguration) throws {
        try validateRegionAndBucket(of: configuration)
        // Sorted, so the same configuration always reports the same entry.
        for (name, info) in configuration.buckets.sorted(by: { $0.key < $1.key }) {
            try validateEntry(name, info)
        }
    }

    /// Checks the default bucket's region, then its name.
    private static func validateRegionAndBucket(of configuration: AmplifyS3ClientConfiguration) throws {
        let regionSuggestion = "Set AmplifyS3ClientConfiguration.region to the bucket's region, such as \"us-east-1\"."
        let bucketSuggestion = "Set AmplifyS3ClientConfiguration.bucket to the bucket's name."
        guard !configuration.region.isBlank else {
            throw S3Error.validation("The region is empty or blank.", regionSuggestion)
        }
        guard !configuration.region.containsWhitespace else {
            throw S3Error.validation("The region \"\(configuration.region)\" contains whitespace.", regionSuggestion)
        }
        guard configuration.region.hasOnlyRegionCharacters else {
            throw S3Error.validation(
                "The region \"\(configuration.region)\" contains a character other than a lowercase letter, a digit "
                    + "or a hyphen.",
                regionSuggestion
            )
        }
        guard !configuration.bucket.isBlank else {
            throw S3Error.validation("The bucket is empty or blank.", bucketSuggestion)
        }
        guard !configuration.bucket.containsWhitespace else {
            throw S3Error.validation("The bucket \"\(configuration.bucket)\" contains whitespace.", bucketSuggestion)
        }
        guard configuration.bucket.hasOnlyBucketNameCharacters else {
            throw S3Error.validation(
                "The bucket \"\(configuration.bucket)\" contains a character other than a letter, a digit, a period, a "
                    + "hyphen or an underscore.",
                "Set AmplifyS3ClientConfiguration.bucket to the bucket's name or an access point alias."
            )
        }
        // After the characters, so the count is of ASCII characters.
        guard bucketNameLengths.contains(configuration.bucket.count) else {
            throw S3Error.validation(
                "The bucket \"\(configuration.bucket)\" is \(configuration.bucket.count) characters long; it must be "
                    + "from 3 to 255 characters.",
                bucketSuggestion
            )
        }
    }

    /// Checks the `buckets` entry `name`: its bucket name, then its region.
    private static func validateEntry(_ name: String, _ info: S3BucketInfo) throws {
        let nameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
        let entryRegionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."
        guard !info.bucketName.isBlank else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has an empty or blank bucket name.",
                nameSuggestion
            )
        }
        guard !info.bucketName.containsWhitespace else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has the bucket name \"\(info.bucketName)\", which contains whitespace.",
                nameSuggestion
            )
        }
        guard info.bucketName.hasOnlyBucketNameCharacters else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has the bucket name \"\(info.bucketName)\", which contains a "
                    + "character other than a letter, a digit, a period, a hyphen or an underscore.",
                "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
            )
        }
        guard bucketNameLengths.contains(info.bucketName.count) else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has the bucket name \"\(info.bucketName)\", which is "
                    + "\(info.bucketName.count) characters long; it must be from 3 to 255 characters.",
                nameSuggestion
            )
        }
        guard !info.region.isBlank else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has an empty or blank region.",
                entryRegionSuggestion
            )
        }
        guard !info.region.containsWhitespace else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has the region \"\(info.region)\", which contains whitespace.",
                entryRegionSuggestion
            )
        }
        guard info.region.hasOnlyRegionCharacters else {
            throw S3Error.validation(
                "The bucket \"\(name)\" in buckets has the region \"\(info.region)\", which contains a character "
                    + "other than a lowercase letter, a digit or a hyphen.",
                entryRegionSuggestion
            )
        }
    }

    private static func validate(_ options: AmplifyS3ClientOptions) throws {
        guard urlExpirationRange.contains(options.defaultURLExpiration) else {
            throw S3Error.validation(
                "defaultURLExpiration is \(options.defaultURLExpiration) seconds; it must be from 1 to "
                    + "\(UInt64(urlExpirationRange.upperBound)) seconds.",
                "Pass a number of seconds, such as 900 for 15 minutes."
            )
        }
        guard (0 ... maximumSingleUploadSize).contains(options.multipartUploadThreshold) else {
            throw S3Error.validation(
                "multipartUploadThreshold is \(options.multipartUploadThreshold) bytes; it must be from 0 to 5 GiB.",
                "Pass a threshold from 0 to \(maximumSingleUploadSize) bytes, the largest single upload; larger uploads use "
                    + "multipart upload."
            )
        }
        guard (minimumPartSize ... maximumPartSize).contains(options.multipartUploadPartSize) else {
            throw S3Error.validation(
                "multipartUploadPartSize is \(options.multipartUploadPartSize) bytes; it must be from 5 MiB to 5 GiB.",
                "Pass a part size from \(minimumPartSize) to \(maximumPartSize) bytes; the default is 5 MiB."
            )
        }
        if let invalid = options.progressStallTimeout.validationError(
            suggestion: "Pass .seconds(_:) with a positive number of seconds, or .disabled to turn the stall timeout off."
        ) {
            throw invalid
        }
        guard options.cacheIdentifier?.isEmpty != true else {
            throw S3Error.validation(
                "cacheIdentifier is empty.",
                "Pass a non-empty identifier, such as the user's identity ID, or nil to share the transfers of the "
                    + "bucket's clients that have none."
            )
        }
    }
}

// Bucket resolution checks `fromBucketInfo` buckets with these too.
extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var containsWhitespace: Bool {
        rangeOfCharacter(from: .whitespacesAndNewlines) != nil
    }

    private static let regionCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
    private static let bucketNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"
    )

    /// Whether every character is a lowercase ASCII letter, a digit or a hyphen, as in every AWS region's name.
    var hasOnlyRegionCharacters: Bool {
        unicodeScalars.allSatisfy(Self.regionCharacters.contains)
    }

    /// Whether every character is an ASCII letter, a digit, a period, a hyphen or an underscore. Uppercase letters and
    /// underscores are allowed in us-east-1 buckets made before March 2018.
    var hasOnlyBucketNameCharacters: Bool {
        unicodeScalars.allSatisfy(Self.bucketNameCharacters.contains)
    }
}

extension S3StallTimeout {
    /// `S3Error.validation` for `.seconds(_:)` that isn't finite and greater than 0, with `suggestion`; `nil` otherwise.
    func validationError(suggestion: String) -> S3Error? {
        guard case .seconds(let seconds) = self, !(seconds.isFinite && seconds > 0) else {
            return nil
        }
        return S3Error.validation(
            "progressStallTimeout is \(seconds) seconds; it must be finite and greater than 0.",
            suggestion
        )
    }
}
