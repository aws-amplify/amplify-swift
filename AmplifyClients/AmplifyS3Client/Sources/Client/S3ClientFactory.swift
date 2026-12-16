//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundationBridge
import AWSS3
import Foundation
import SmithyHTTPAPI

/// Builds the SDK clients: the base client for the default region, and configurations for the others.
enum S3ClientFactory {
    /// This client's user-agent token; `UserAgentClientEngine` appends the version.
    static let userAgentMetadata = "md/amplify-s3"

    /// The client for the default region, after `configureClient`, with its credentials resolver wrapped for
    /// `ClientCore.perform`, its HTTP engine for the user agent, and interceptors that keep a key's trailing "/" and
    /// record HeadObject responses for getProperties.
    ///
    /// Synchronous on purpose: in async code `S3ClientConfig(...)` binds to its async overload, which ignores
    /// `signingRegion`.
    static func makeBaseClient(
        region: String,
        credentials: FoundationToSDKCredentialsAdapter,
        configureClient: AmplifyS3ClientSDKConfigurationProvider?,
        dependencies: ClientDependencies
    ) throws -> S3Client {
        var configuration: S3Client.S3ClientConfig
        do {
            configuration = try dependencies.makeConfiguration(credentials, region, dependencies.baseHTTPClientEngine)
        } catch {
            throw S3Error.configuration(
                "The S3 SDK client could not be configured.",
                "Check the shared AWS config and credentials files, and any AWS_ environment variables.",
                error
            )
        }
        configureClient?(&configuration)
        // The cache keys the base client by its region, without acceleration; it signs for that region, as copies do.
        guard configuration.region == region else {
            throw S3Error.validation(
                "configureClient changed the region from \"\(region)\" to \"\(configuration.region ?? "nil")\".",
                "Set AmplifyS3ClientConfiguration.region instead."
            )
        }
        guard configuration.signingRegion == region else {
            throw S3Error.validation(
                "configureClient changed the signing region from \"\(region)\" to \"\(configuration.signingRegion ?? "nil")\".",
                "Set AmplifyS3ClientConfiguration.region instead."
            )
        }
        guard configuration.accelerate != true else {
            throw S3Error.validation(
                "configureClient turned on S3 Transfer Acceleration.",
                "Set AmplifyS3ClientOptions.useAccelerateEndpoint to accelerate uploads, downloads and URLs. For an "
                    + "accelerated S3Client, create one from a copy of s3Client.config with accelerate set to true."
            )
        }
        // Wrapped after configureClient, as the engine is, so a resolver it set is recorded and cancel-checked too.
        configuration.awsCredentialIdentityResolver = RecordingCredentialIdentityResolver(
            resolver: configuration.awsCredentialIdentityResolver
        )
        // Added after configureClient, so a list of interceptors it assigned doesn't drop them.
        configuration.addInterceptorProvider(TrailingSlashInterceptorProvider())
        configuration.addInterceptorProvider(HeadObjectRecordingInterceptorProvider())
        configuration.httpClientEngine = UserAgentClientEngine(
            target: configuration.httpClientEngine,
            additionalMetadata: [userAgentMetadata]
        )
        return S3Client(config: configuration)
    }

    /// The live `ClientDependencies.makeConfiguration`.
    static func makeConfiguration(
        credentials: FoundationToSDKCredentialsAdapter,
        region: String,
        engine: (any HTTPClient)?
    ) throws -> S3Client.S3ClientConfig {
        try S3Client.S3ClientConfig(
            awsCredentialIdentityResolver: credentials,
            // endpoint_url and AWS_ENDPOINT_URL* belong to the machine, not the app; configureClient can set endpoint.
            ignoreConfiguredEndpointURLs: true,
            region: region,
            signingRegion: region,
            // SigV4 for directory buckets too, so credentials resolve in the calling task.
            disableS3ExpressSessionAuth: true,
            httpClientEngine: engine
        )
    }

    /// A copy of the base configuration for another region or acceleration setting. Its credentials resolver and
    /// engine are already wrapped, and its interceptors added, so none of that is done again.
    static func configuration(
        copying base: S3Client.S3ClientConfig,
        for key: ServiceClientCache.Key
    ) -> S3Client.S3ClientConfig {
        var configuration = base
        configuration.region = key.region
        configuration.signingRegion = key.region
        configuration.accelerate = key.accelerate
        return configuration
    }
}
