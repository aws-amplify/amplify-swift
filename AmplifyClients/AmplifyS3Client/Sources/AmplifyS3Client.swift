//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import AmplifyFoundationBridge
import AWSS3
import Foundation

/// Customizes the S3 SDK client configuration; see `AmplifyS3ClientOptions.configureClient`.
@_spi(AmplifyExperimental)
public typealias AmplifyS3ClientSDKConfigurationProvider = (inout S3Client.S3ClientConfig) -> Void

/// Returns the identity ID that `S3Path.fromIdentityID` paths are resolved with. An identity ID that is empty or blank,
/// or has a "/" or a control character, is a failure, as a thrown error is: the path fails with `S3Error.credentials`.
@_spi(AmplifyExperimental)
public typealias AmplifyS3ClientIdentityIDProvider = @Sendable () async throws -> String

/// A client for S3 objects in the bucket and region of its `clientConfiguration`, and in any other bucket, in any
/// region, that a call's options name. Its uploads and file downloads survive app restarts.
@_spi(AmplifyExperimental)
public final class AmplifyS3Client: Sendable {
    /// The SDK client for `clientConfiguration.region`; the client's own default-region requests without acceleration use it.
    ///
    /// Its configuration has S3 Express session auth off, unless `configureClient` turned it back on, so it signs
    /// directory buckets with SigV4.
    ///
    /// Its requests keep a key's trailing "/", which a plain `S3Client` drops, so pass a key such as "photos/" as it
    /// is, without doubling the "/". An `S3Client` made from a copy of its configuration does the same.
    public let s3Client: S3Client

    let core: ClientCore

    /// Creates a client. It opens no transfer store and no transfer URLSession; those open on first use.
    ///
    /// As in the other Amplify clients, building the SDK configuration reads the shared AWS config and credentials
    /// files. It ignores endpoint URLs from those files and from `AWS_ENDPOINT_URL` and `AWS_ENDPOINT_URL_S3`, so
    /// requests and presigned URLs go to S3 unless `configureClient` sets `endpoint`. It also turns S3 Express session
    /// auth off, whatever those files and `AWS_S3_DISABLE_EXPRESS_SESSION_AUTH` say, so directory buckets are signed
    /// with SigV4; `configureClient` can turn it back on.
    ///
    /// - Parameters:
    ///   - credentialsProvider: Supplies the credentials that sign every request, unless `configureClient` replaces the
    ///     resolver. It must be safe to call concurrently.
    ///   - clientConfiguration: The default bucket and region, and the buckets `S3Bucket.fromOutputs(name:)` names.
    ///   - options: Client tuning.
    /// - Throws: `S3Error.validation` for an invalid configuration or option, such as an empty region, or for a
    ///   `configureClient` that changes the region or the signing region, or turns on acceleration;
    ///   `S3Error.configuration` if the SDK configuration cannot be built.
    public convenience init(
        credentialsProvider: any AmplifyFoundation.AWSCredentialsProvider,
        clientConfiguration: AmplifyS3ClientConfiguration,
        options: AmplifyS3ClientOptions = AmplifyS3ClientOptions()
    ) throws {
        try self.init(
            credentialsProvider: credentialsProvider,
            clientConfiguration: clientConfiguration,
            options: options,
            dependencies: .live
        )
    }

    /// The designated initializer, which tests call with their own dependencies.
    init(
        credentialsProvider: any AmplifyFoundation.AWSCredentialsProvider,
        clientConfiguration: AmplifyS3ClientConfiguration,
        options: AmplifyS3ClientOptions,
        dependencies: ClientDependencies
    ) throws {
        let settings = try ClientSettings(configuration: clientConfiguration, options: options)
        let s3Client = try S3ClientFactory.makeBaseClient(
            region: clientConfiguration.region,
            credentials: FoundationToSDKCredentialsAdapter(provider: credentialsProvider),
            configureClient: options.configureClient,
            dependencies: dependencies
        )
        // After the last step that throws, so a client that is refused logs nothing.
        Self.warnIfTheDefaultExpiryIsTooLong(settings.defaultURLExpiration)
        let context = ServiceContext(
            settings: settings,
            clients: ServiceClientCache(
                base: s3Client,
                region: clientConfiguration.region,
                override: dependencies.serviceClientOverride
            ),
            identityIDProvider: options.identityIDProvider
        )
        self.s3Client = s3Client
        self.core = ClientCore(
            context: context,
            lifecycle: ClientLifecycle(
                registry: dependencies.registry,
                environment: CoordinatorEnvironment(dependencies),
                context: context
            )
        )
        // Last, and lock-only: `configureClient` has already run, so no user code runs under the registry's lock.
        dependencies.registry.register(context, for: settings.configuredScopes)
    }
}
