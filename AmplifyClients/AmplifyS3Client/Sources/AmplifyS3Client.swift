//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import AWSS3
import Foundation

/// Customizes the S3 SDK client configuration; it runs once, in `AmplifyS3Client.init`.
@_spi(AmplifyExperimental)
public typealias AmplifyS3ClientSDKConfigurationProvider = (inout S3Client.S3ClientConfig) -> Void

/// Returns the identity ID that `S3Path.fromIdentityID` paths are resolved with.
@_spi(AmplifyExperimental)
public typealias AmplifyS3ClientIdentityIDProvider = @Sendable () async throws -> String

/// A client for S3 objects in the bucket and region of its `clientConfiguration`, and in any other bucket, in any
/// region, that a call's options name. Its uploads and file downloads survive app restarts.
@_spi(AmplifyExperimental)
public final class AmplifyS3Client: Sendable {
    /// The SDK client for `clientConfiguration.region`; the client's own default-region requests without acceleration use it.
    public let s3Client: S3Client

    /// Creates a client. It opens no transfer store or URLSession; those open on first use.
    ///
    /// As in the other Amplify clients, building the SDK configuration reads the shared AWS config file.
    ///
    /// - Parameters:
    ///   - credentialsProvider: Supplies the credentials that sign every request. It must be safe to call concurrently.
    ///   - clientConfiguration: The default bucket and region, and the buckets `S3Bucket.fromOutputs(name:)` names.
    ///   - options: Client tuning.
    /// - Throws: `S3Error.validation` for an invalid configuration or option;
    ///   `S3Error.configuration` if the SDK client cannot be configured.
    public init(
        credentialsProvider: any AmplifyFoundation.AWSCredentialsProvider,
        clientConfiguration: AmplifyS3ClientConfiguration,
        options: AmplifyS3ClientOptions = AmplifyS3ClientOptions()
    ) throws {
        throw S3Error.notYetImplemented("AmplifyS3Client.init")
    }
}
