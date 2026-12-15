//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import XCTest

// Not @testable: this file sees only what an app that imports the SPI sees.
final class PublicAPISurfaceTests: XCTestCase {

    /// Pins every public method and initializer, effects included, the cases of every public enum but `S3Error`, which
    /// `testDefaultArguments` builds, and the result type of `S3Operation.value`.
    ///
    /// - Given: the public API
    /// - When:
    ///    - each method's and initializer's type is compared with its exact expected type, `async` and `throws`
    ///      included, and each enum's cases are named
    /// - Then:
    ///    - the file compiles, so changing a label, a parameter or result type, a method's effect, or a case fails the
    ///      build. A getter's effects can't be pinned that way: dropping `value`'s `async` or `throws` only warns
    ///
    func testSignatures() {
        sameType(
            type(of: AmplifyS3Client.init(credentialsProvider:clientConfiguration:options:)),
            (@Sendable (any AmplifyFoundation.AWSCredentialsProvider, AmplifyS3ClientConfiguration, AmplifyS3ClientOptions) throws -> AmplifyS3Client).self
        )
        sameType(
            type(of: AmplifyS3Client.uploadFile(path:local:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, URL, S3UploadFileOptions) -> S3Operation<S3UploadResult>).self
        )
        sameType(
            type(of: AmplifyS3Client.uploadData(path:data:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, Data, S3UploadDataOptions) -> S3Operation<S3UploadResult>).self
        )
        sameType(
            type(of: AmplifyS3Client.downloadFile(path:local:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, URL, S3DownloadFileOptions) -> S3Operation<S3DownloadResult>).self
        )
        sameType(
            type(of: AmplifyS3Client.downloadData(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3DownloadDataOptions) -> S3Operation<S3DownloadDataResult>).self
        )
        sameType(
            type(of: AmplifyS3Client.getURL(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3GetURLOptions) async throws -> S3GetURLResult).self
        )
        sameType(
            type(of: AmplifyS3Client.list(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3ListOptions) async throws -> S3ListResult).self
        )
        sameType(
            type(of: AmplifyS3Client.listAll(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3ListAllOptions) async throws -> S3ListAllResult).self
        )
        sameType(
            type(of: AmplifyS3Client.remove(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3RemoveOptions) async throws -> S3Item).self
        )
        sameType(
            type(of: AmplifyS3Client.removeMany(paths:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable ([S3Path], S3RemoveManyOptions) async throws -> S3RemoveManyResult).self
        )
        sameType(
            type(of: AmplifyS3Client.copy(source:destination:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3Path, S3CopyOptions) async throws -> S3Item).self
        )
        sameType(
            type(of: AmplifyS3Client.getProperties(path:options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3Path, S3GetPropertiesOptions) async throws -> S3Item).self
        )
        sameType(
            type(of: AmplifyS3Client.listTransfers(options:)),
            (@Sendable (AmplifyS3Client) -> @Sendable (S3ListTransfersOptions) async throws -> [S3Transfer]).self
        )
        sameType(type(of: AmplifyS3Client.close), (@Sendable (AmplifyS3Client) -> @Sendable () async -> Void).self)
        sameType(type(of: AmplifyS3Client.isBackgroundSessionIdentifier(_:)), (@Sendable (String) -> Bool).self)
        sameType(
            type(of: AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier:)),
            (@Sendable (String) async -> S3BucketInfo?).self
        )
        sameType(
            type(of: AmplifyS3Client.handleBackgroundEvents(identifier:)),
            (@Sendable (String) async -> S3BackgroundEventsResult).self
        )

        sameType(
            type(of: AmplifyS3ClientConfiguration.init(from:bundle:)),
            (@Sendable (String, Bundle) throws -> AmplifyS3ClientConfiguration).self
        )
        sameType(type(of: S3Path.fromString(_:)), (@Sendable (String) -> S3Path).self)
        sameType(type(of: S3Path.fromIdentityID(_:)), (@Sendable (@escaping @Sendable (String) -> String) -> S3Path).self)
        sameType(type(of: S3Bucket.fromOutputs(name:)), (@Sendable (String) -> S3Bucket).self)
        sameType(type(of: S3Bucket.fromBucketInfo(_:)), (@Sendable (S3BucketInfo) -> S3Bucket).self)
        sameType(type(of: S3ServerSideEncryption.awsKMS(keyID:)), (@Sendable (String) -> S3ServerSideEncryption).self)
        sameType(type(of: S3Operation<S3UploadResult>.pause), (@Sendable (S3Operation<S3UploadResult>) -> @Sendable () -> Void).self)
        sameType(type(of: S3Operation<S3UploadResult>.resume), (@Sendable (S3Operation<S3UploadResult>) -> @Sendable () -> Void).self)
        sameType(type(of: S3Operation<S3UploadResult>.cancel), (@Sendable (S3Operation<S3UploadResult>) -> @Sendable () -> Void).self)
        sameType(AmplifyS3ClientSDKConfigurationProvider.self, ((inout S3Client.S3ClientConfig) -> Void).self)
        sameType(AmplifyS3ClientIdentityIDProvider.self, (@Sendable () async throws -> String).self)

        let _: (S3Operation<S3UploadResult>) async throws -> S3UploadResult = { try await $0.value }
        let _: (S3Operation<S3UploadResult>) -> S3Transfer.Kind = S3Transfer.Kind.upload
        let _: (S3Operation<S3DownloadResult>) -> S3Transfer.Kind = S3Transfer.Kind.download
        let _: S3ServerSideEncryption = .awsKMS
        let _: S3ServerSideEncryption = .aes256
        let _: S3SubpathStrategy = .include
        let _: S3SubpathStrategy = .exclude
        let _: (String) -> S3SubpathStrategy = S3SubpathStrategy.exclude(delimitedBy:)
        let _: [S3AccessMethod] = [.get, .put]
        let _: [S3TransferState] = [.waiting, .inProgress, .paused, .completed, .failed, .cancelled]
        let _: [S3StallTimeout] = [.disabled, .seconds(1)]
        let _: [S3ByteRange] = [.closed(0 ... 1), .from(1)]
        let _: [S3BackgroundEventsResult] = [.handled, .deferred, .unrecognized]
    }

    /// Pins every public property's type.
    ///
    /// - Given: the public models, results, options and handle
    /// - When:
    ///    - each property is referenced through a typed key path
    /// - Then:
    ///    - the file compiles, so changing a property's type (an `Int64` byte count to `Int`, say) or hiding it fails
    ///      the build
    ///
    func testPropertyTypes() {
        let _: KeyPath<AmplifyS3Client, S3Client> = \.s3Client
        let _: WritableKeyPath<AmplifyS3ClientConfiguration, String> = \.region
        let _: WritableKeyPath<AmplifyS3ClientConfiguration, String> = \.bucket
        let _: WritableKeyPath<AmplifyS3ClientConfiguration, [String: S3BucketInfo]> = \.buckets
        let _: KeyPath<AmplifyS3ClientOptions, AmplifyS3ClientIdentityIDProvider?> = \.identityIDProvider
        let _: KeyPath<AmplifyS3ClientOptions, TimeInterval> = \.defaultURLExpiration
        let _: KeyPath<AmplifyS3ClientOptions, Bool> = \.useAccelerateEndpoint
        let _: KeyPath<AmplifyS3ClientOptions, Int64> = \.multipartUploadThreshold
        let _: KeyPath<AmplifyS3ClientOptions, Int64> = \.multipartUploadPartSize
        let _: KeyPath<AmplifyS3ClientOptions, S3StallTimeout> = \.progressStallTimeout
        let _: KeyPath<AmplifyS3ClientOptions, String?> = \.cacheIdentifier
        let _: KeyPath<AmplifyS3ClientOptions, AmplifyS3ClientSDKConfigurationProvider?> = \.configureClient

        let _: KeyPath<S3UploadFileOptions, [String: String]> = \.metadata
        let _: KeyPath<S3UploadFileOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3UploadFileOptions, String?> = \.contentType
        let _: KeyPath<S3UploadFileOptions, Bool?> = \.useAccelerateEndpoint
        let _: KeyPath<S3UploadFileOptions, S3ServerSideEncryption?> = \.serverSideEncryption
        let _: KeyPath<S3UploadFileOptions, S3StallTimeout?> = \.progressStallTimeout
        let _: KeyPath<S3UploadDataOptions, [String: String]> = \.metadata
        let _: KeyPath<S3UploadDataOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3UploadDataOptions, String?> = \.contentType
        let _: KeyPath<S3UploadDataOptions, Bool?> = \.useAccelerateEndpoint
        let _: KeyPath<S3UploadDataOptions, S3ServerSideEncryption?> = \.serverSideEncryption
        let _: KeyPath<S3UploadDataOptions, S3StallTimeout?> = \.progressStallTimeout
        let _: KeyPath<S3DownloadFileOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3DownloadFileOptions, Bool?> = \.useAccelerateEndpoint
        let _: KeyPath<S3DownloadFileOptions, S3ByteRange?> = \.bytesRange
        let _: KeyPath<S3DownloadDataOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3DownloadDataOptions, Bool?> = \.useAccelerateEndpoint
        let _: KeyPath<S3DownloadDataOptions, S3ByteRange?> = \.bytesRange
        let _: KeyPath<S3GetURLOptions, TimeInterval?> = \.expires
        let _: KeyPath<S3GetURLOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3GetURLOptions, S3AccessMethod> = \.method
        let _: KeyPath<S3GetURLOptions, Bool> = \.validateObjectExistence
        let _: KeyPath<S3GetURLOptions, Bool?> = \.useAccelerateEndpoint
        let _: KeyPath<S3ListOptions, S3SubpathStrategy> = \.subpathStrategy
        let _: KeyPath<S3ListOptions, Int> = \.pageSize
        let _: KeyPath<S3ListOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3ListOptions, String?> = \.nextToken
        let _: KeyPath<S3ListAllOptions, S3SubpathStrategy> = \.subpathStrategy
        let _: KeyPath<S3ListAllOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3RemoveOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3RemoveManyOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3GetPropertiesOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3ListTransfersOptions, S3Bucket?> = \.bucket
        let _: KeyPath<S3CopyOptions, S3Bucket?> = \.sourceBucket
        let _: KeyPath<S3CopyOptions, S3Bucket?> = \.destinationBucket

        let _: KeyPath<S3BucketInfo, String> = \.bucketName
        let _: KeyPath<S3BucketInfo, String> = \.region
        let _: KeyPath<S3Item, String> = \.path
        let _: KeyPath<S3Item, Int64?> = \.size
        let _: KeyPath<S3Item, Date?> = \.lastModified
        let _: KeyPath<S3Item, String?> = \.eTag
        let _: KeyPath<S3Item, String?> = \.contentType
        let _: KeyPath<S3Item, [String: String]> = \.metadata
        let _: KeyPath<S3Item, String?> = \.versionID
        let _: KeyPath<S3UploadResult, S3Item> = \.item
        let _: KeyPath<S3DownloadResult, S3Item> = \.item
        let _: KeyPath<S3DownloadResult, URL> = \.localURL
        let _: KeyPath<S3DownloadDataResult, S3Item> = \.item
        let _: KeyPath<S3DownloadDataResult, Data> = \.data
        let _: KeyPath<S3GetURLResult, URL> = \.url
        let _: KeyPath<S3GetURLResult, Date> = \.expiresAt
        let _: KeyPath<S3ListResult, [S3Item]> = \.items
        let _: KeyPath<S3ListResult, [String]> = \.excludedSubpaths
        let _: KeyPath<S3ListResult, String?> = \.nextToken
        let _: KeyPath<S3ListResult, Bool> = \.hasNextPage
        let _: KeyPath<S3ListAllResult, [S3Item]> = \.items
        let _: KeyPath<S3ListAllResult, [String]> = \.excludedSubpaths
        let _: KeyPath<S3RemoveManyResult, [S3Item]> = \.removedItems
        let _: KeyPath<S3RemoveManyResult, [S3RemoveManyResult.Failure]> = \.failures
        let _: KeyPath<S3RemoveManyResult, [String]> = \.unsentPaths
        let _: KeyPath<S3RemoveManyResult.Failure, String> = \.path
        let _: KeyPath<S3RemoveManyResult.Failure, String?> = \.code
        let _: KeyPath<S3RemoveManyResult.Failure, String?> = \.message
        let _: KeyPath<S3RemoveManyResult.Failure, String?> = \.versionID
        let _: KeyPath<S3TransferProgress, Int64> = \.transferredBytes
        let _: KeyPath<S3TransferProgress, Int64?> = \.totalBytes
        let _: KeyPath<S3TransferProgress, S3TransferState> = \.state
        let _: KeyPath<S3TransferProgress, Double?> = \.fractionCompleted

        let _: KeyPath<S3Operation<S3UploadResult>, String> = \.transferID
        let _: KeyPath<S3Operation<S3UploadResult>, AsyncStream<S3TransferProgress>> = \.progress
        let _: KeyPath<S3Operation<S3UploadResult>, S3TransferState> = \.state
        let _: KeyPath<S3Transfer, S3Transfer.Kind> = \.kind
        let _: KeyPath<S3Transfer, String> = \.path
        let _: KeyPath<S3Transfer, S3BucketInfo> = \.bucket
        let _: KeyPath<S3Transfer, URL?> = \.localURL
        let _: KeyPath<S3Transfer, Date> = \.createdAt
        let _: KeyPath<S3Transfer, String> = \.transferID
        let _: KeyPath<S3Error, Int?> = \.statusCode
        let _: KeyPath<S3Error, String?> = \.s3ErrorCode
    }

    /// Every API can be called with only its required arguments.
    ///
    /// - Given: a client
    /// - When:
    ///    - each API is called without its defaulted arguments, inside a closure that never runs
    /// - Then:
    ///    - the file compiles, so removing a default (which V2-style call sites rely on) fails the build
    ///
    func testDefaultArguments() {
        let _: @Sendable (AmplifyS3Client) async throws -> Void = { client in
            let path = S3Path.fromString("public/photo.jpg")
            let local = URL(fileURLWithPath: "/tmp/photo.jpg")
            client.uploadFile(path: path, local: local)
            client.uploadData(path: path, data: Data())
            client.downloadFile(path: path, local: local)
            _ = client.downloadData(path: path)
            _ = try await client.getURL(path: path)
            _ = try await client.list(path: path)
            _ = try await client.listAll(path: path)
            try await client.remove(path: path)
            _ = try await client.removeMany(paths: [path])
            try await client.copy(source: path, destination: path)
            _ = try await client.getProperties(path: path)
            _ = try await client.listTransfers()
            await client.close()
            _ = try AmplifyS3Client(
                credentialsProvider: StaticCredentialsProvider(),
                clientConfiguration: AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket")
            )
            _ = try AmplifyS3ClientConfiguration()
        }

        let errors: [S3Error] = [
            .accessDenied("description", "suggestion"),
            .credentials("description", "suggestion"),
            .notFound("description", "suggestion"),
            .service("description", "suggestion"),
            .validation("description", "suggestion"),
            .localFile("description", "suggestion"),
            .transfer("description", "suggestion"),
            .cancelled("description", "suggestion"),
            .configuration("description", "suggestion"),
            .unknown("description", "suggestion")
        ]
        XCTAssertTrue(errors.allSatisfy { $0.underlyingError == nil })
    }

    /// Every public type is `Sendable`, except the client options and `AmplifyS3ClientSDKConfigurationProvider`.
    ///
    /// - Given: the public types
    /// - When:
    ///    - each is passed where `Sendable` is required
    /// - Then:
    ///    - the file compiles
    ///
    func testSendable() {
        requireSendable(AmplifyS3Client.self)
        requireSendable(AmplifyS3ClientConfiguration.self)
        requireSendable(AmplifyS3ClientIdentityIDProvider.self)
        requireSendable(S3Error.self)
        requireSendable(S3Path.self)
        requireSendable(S3BucketInfo.self)
        requireSendable(S3Bucket.self)
        requireSendable(S3AccessMethod.self)
        requireSendable(S3SubpathStrategy.self)
        requireSendable(S3ServerSideEncryption.self)
        requireSendable(S3StallTimeout.self)
        requireSendable(S3ByteRange.self)
        requireSendable(S3Item.self)
        requireSendable(S3UploadResult.self)
        requireSendable(S3DownloadResult.self)
        requireSendable(S3DownloadDataResult.self)
        requireSendable(S3GetURLResult.self)
        requireSendable(S3ListResult.self)
        requireSendable(S3ListAllResult.self)
        requireSendable(S3RemoveManyResult.self)
        requireSendable(S3RemoveManyResult.Failure.self)
        requireSendable(S3BackgroundEventsResult.self)
        requireSendable(S3TransferState.self)
        requireSendable(S3TransferProgress.self)
        requireSendable(S3Operation<S3UploadResult>.self)
        requireSendable(S3Transfer.self)
        requireSendable(S3Transfer.Kind.self)
        requireSendable(S3UploadFileOptions.self)
        requireSendable(S3UploadDataOptions.self)
        requireSendable(S3DownloadFileOptions.self)
        requireSendable(S3DownloadDataOptions.self)
        requireSendable(S3GetURLOptions.self)
        requireSendable(S3ListOptions.self)
        requireSendable(S3ListAllOptions.self)
        requireSendable(S3RemoveOptions.self)
        requireSendable(S3RemoveManyOptions.self)
        requireSendable(S3CopyOptions.self)
        requireSendable(S3GetPropertiesOptions.self)
        requireSendable(S3ListTransfersOptions.self)
    }

    /// The documented defaults.
    ///
    /// - Given: every options type built with no arguments, and the client options built with every label
    /// - When:
    ///    - its fields are read
    /// - Then:
    ///    - each field has its documented default, and the labelled client options keep the given values
    ///
    func testDefaults() {
        let client = AmplifyS3ClientOptions()
        XCTAssertNil(client.identityIDProvider)
        XCTAssertEqual(client.defaultURLExpiration, 900)
        XCTAssertFalse(client.useAccelerateEndpoint)
        XCTAssertEqual(client.multipartUploadThreshold, 5_242_880)
        XCTAssertEqual(client.multipartUploadPartSize, 5_242_880)
        XCTAssertEqual(client.progressStallTimeout, .disabled)
        XCTAssertNil(client.cacheIdentifier)
        XCTAssertNil(client.configureClient)

        let labelled = AmplifyS3ClientOptions(
            identityIDProvider: nil,
            defaultURLExpiration: 1_800,
            useAccelerateEndpoint: true,
            multipartUploadThreshold: 10_485_760,
            multipartUploadPartSize: 10_485_760,
            progressStallTimeout: .seconds(120),
            cacheIdentifier: "user-a",
            configureClient: nil
        )
        XCTAssertEqual(labelled.defaultURLExpiration, 1_800)
        XCTAssertTrue(labelled.useAccelerateEndpoint)
        XCTAssertEqual(labelled.multipartUploadThreshold, 10_485_760)
        XCTAssertEqual(labelled.multipartUploadPartSize, 10_485_760)
        XCTAssertEqual(labelled.progressStallTimeout, .seconds(120))
        XCTAssertEqual(labelled.cacheIdentifier, "user-a")

        XCTAssertEqual(
            S3UploadFileOptions(),
            S3UploadFileOptions(
                metadata: [:],
                bucket: nil,
                contentType: nil,
                useAccelerateEndpoint: nil,
                serverSideEncryption: nil,
                progressStallTimeout: nil
            )
        )
        XCTAssertEqual(
            S3UploadDataOptions(),
            S3UploadDataOptions(
                metadata: [:],
                bucket: nil,
                contentType: nil,
                useAccelerateEndpoint: nil,
                serverSideEncryption: nil,
                progressStallTimeout: nil
            )
        )
        XCTAssertEqual(S3DownloadFileOptions(), S3DownloadFileOptions(bucket: nil, useAccelerateEndpoint: nil, bytesRange: nil))
        XCTAssertEqual(S3DownloadDataOptions(), S3DownloadDataOptions(bucket: nil, useAccelerateEndpoint: nil, bytesRange: nil))
        XCTAssertEqual(
            S3GetURLOptions(),
            S3GetURLOptions(expires: nil, bucket: nil, method: .get, validateObjectExistence: false, useAccelerateEndpoint: nil)
        )
        XCTAssertEqual(S3ListOptions(), S3ListOptions(subpathStrategy: .include, pageSize: 1_000, bucket: nil, nextToken: nil))
        XCTAssertEqual(S3ListAllOptions(), S3ListAllOptions(subpathStrategy: .include, bucket: nil))
        XCTAssertEqual(S3CopyOptions(), S3CopyOptions(sourceBucket: nil, destinationBucket: nil))
        XCTAssertNil(S3RemoveOptions().bucket)
        XCTAssertNil(S3RemoveManyOptions().bucket)
        XCTAssertNil(S3GetPropertiesOptions().bucket)
        XCTAssertNil(S3ListTransfersOptions().bucket)
        XCTAssertEqual(AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket").buckets, [:])
    }

    /// Apps can build every model and result, for their own test doubles. The handle types, `S3Operation` and the
    /// `S3Transfer` that holds one, have no public initializer.
    ///
    /// - Given: the public initializers
    /// - When:
    ///    - each model and result is built
    /// - Then:
    ///    - it holds the given values, with `S3Item`'s optional fields and `S3RemoveManyResult.unsentPaths` defaulting to
    ///      empty
    ///
    func testPublicInitializers() {
        let item = S3Item(path: "public/a.jpg")
        XCTAssertEqual(item, S3Item(path: "public/a.jpg", size: nil, lastModified: nil, eTag: nil, contentType: nil, metadata: [:], versionID: nil))

        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        let expiresAt = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(S3UploadResult(item: item).item, item)
        XCTAssertEqual(S3DownloadResult(item: item, localURL: url).localURL, url)
        XCTAssertEqual(S3DownloadDataResult(item: item, data: Data([1, 2])).data, Data([1, 2]))
        XCTAssertEqual(S3GetURLResult(url: url, expiresAt: expiresAt).expiresAt, expiresAt)
        XCTAssertEqual(S3ListResult(items: [item], excludedSubpaths: ["public/b/"], nextToken: "t").nextToken, "t")
        XCTAssertEqual(S3ListAllResult(items: [item], excludedSubpaths: []).items, [item])

        let failure = S3RemoveManyResult.Failure(path: "public/c.jpg", code: "AccessDenied", message: "Access Denied", versionID: nil)
        XCTAssertEqual(S3RemoveManyResult(removedItems: [item], failures: [failure]).failures, [failure])
        XCTAssertEqual(S3RemoveManyResult(removedItems: [item], failures: [failure]).unsentPaths, [])
        XCTAssertEqual(S3RemoveManyResult(removedItems: [], failures: [], unsentPaths: ["public/d.jpg"]).unsentPaths, ["public/d.jpg"])
        XCTAssertEqual(S3TransferProgress(transferredBytes: 1, totalBytes: 2, state: .inProgress).state, .inProgress)
        XCTAssertEqual(S3BucketInfo(bucketName: "b", region: "us-east-1").bucketName, "b")
    }
}

private func sameType<T>(_: T.Type, _: T.Type) {}

private func requireSendable<T: Sendable>(_: T.Type) {}

private struct StaticCredentials: AWSCredentials {
    let accessKeyId = "AKIDEXAMPLE"
    let secretAccessKey = "secret"
}

private struct StaticCredentialsProvider: AWSCredentialsProvider {
    func resolve() async throws -> AWSCredentials {
        StaticCredentials()
    }
}
