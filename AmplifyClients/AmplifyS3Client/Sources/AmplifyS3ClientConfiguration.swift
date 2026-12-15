//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The bucket and region a client targets by default, and the buckets `S3Bucket.fromOutputs(name:)` names.
@_spi(AmplifyExperimental)
public struct AmplifyS3ClientConfiguration: Sendable, Equatable {
    /// The default bucket's region.
    public var region: String
    /// The default bucket's name.
    public var bucket: String
    /// Additional buckets, keyed by their `amplify_outputs` friendly name.
    public var buckets: [String: S3BucketInfo]

    public init(region: String, bucket: String, buckets: [String: S3BucketInfo] = [:]) {
        self.region = region
        self.bucket = bucket
        self.buckets = buckets
    }

    /// Reads the `storage` section of a Gen2 `amplify_outputs` resource; the resource name has no `.json`.
    ///
    /// - Throws: `S3Error.configuration` naming the missing or invalid key; Gen1 files are refused.
    public init(from resource: String = "amplify_outputs", bundle: Bundle = .main) throws {
        throw S3Error.notYetImplemented("AmplifyS3ClientConfiguration.init(from:bundle:)")
    }
}
