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
    /// The URL expiries the signer can carry, in seconds: S3's minimum of 1, up to where its integer conversion holds.
    static let urlExpirationRange: ClosedRange<TimeInterval> = 1 ... TimeInterval(Int64.max)

    let configuration: AmplifyS3ClientConfiguration
    let defaultURLExpiration: TimeInterval
    let useAccelerateEndpoint: Bool
    let multipartUploadThreshold: Int64
    let multipartUploadPartSize: Int64
    let progressStallTimeout: S3StallTimeout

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
    }

    /// The default bucket and every `buckets` entry, each with its region.
    var configuredScopes: Set<TransferScope> {
        var scopes: Set = [TransferScope(bucket: configuration.bucket, region: configuration.region)]
        for info in configuration.buckets.values {
            scopes.insert(TransferScope(bucket: info.bucketName, region: info.region))
        }
        return scopes
    }

    private static func validate(_ configuration: AmplifyS3ClientConfiguration) throws {
        let regionSuggestion = "Set AmplifyS3ClientConfiguration.region to the bucket's region, such as \"us-east-1\"."
        let bucketSuggestion = "Set AmplifyS3ClientConfiguration.bucket to the bucket's name."
        guard !configuration.region.isBlank else {
            throw S3Error.validation("The region is empty.", regionSuggestion)
        }
        guard !configuration.region.containsWhitespace else {
            throw S3Error.validation("The region \"\(configuration.region)\" contains whitespace.", regionSuggestion)
        }
        guard !configuration.bucket.isBlank else {
            throw S3Error.validation("The bucket is empty.", bucketSuggestion)
        }
        guard !configuration.bucket.containsWhitespace else {
            throw S3Error.validation("The bucket \"\(configuration.bucket)\" contains whitespace.", bucketSuggestion)
        }
        // Sorted, so the same configuration always reports the same entry.
        for (name, info) in configuration.buckets.sorted(by: { $0.key < $1.key }) {
            let nameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
            let entryRegionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."
            guard !info.bucketName.isBlank else {
                throw S3Error.validation("The bucket \"\(name)\" in buckets has an empty bucket name.", nameSuggestion)
            }
            guard !info.bucketName.containsWhitespace else {
                throw S3Error.validation(
                    "The bucket \"\(name)\" in buckets has the bucket name \"\(info.bucketName)\", which contains whitespace.",
                    nameSuggestion
                )
            }
            guard !info.region.isBlank else {
                throw S3Error.validation("The bucket \"\(name)\" in buckets has an empty region.", entryRegionSuggestion)
            }
            guard !info.region.containsWhitespace else {
                throw S3Error.validation(
                    "The bucket \"\(name)\" in buckets has the region \"\(info.region)\", which contains whitespace.",
                    entryRegionSuggestion
                )
            }
        }
    }

    private static func validate(_ options: AmplifyS3ClientOptions) throws {
        guard urlExpirationRange.contains(options.defaultURLExpiration) else {
            throw S3Error.validation(
                "defaultURLExpiration is \(options.defaultURLExpiration) seconds; it must be from 1 to \(Int64.max) seconds.",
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
    }
}

private extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var containsWhitespace: Bool {
        rangeOfCharacter(from: .whitespacesAndNewlines) != nil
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
