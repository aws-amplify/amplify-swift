//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import ClientRuntime
import Foundation
import SmithyHTTPAPI
import SmithyRetriesAPI
import XCTest

final class TrailingSlashInterceptorTests: XCTestCase {

    /// Every request with a key keeps the key's trailing "/", which the SDK drops.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with an error the SDK doesn't retry
    /// - When:
    ///    - `s3Client` sends each of the 30 S3 requests that have a key, for "photos/", and the copy and the part copy
    ///      to "archive/photos/" from "my-app-bucket/photos/"
    /// - Then:
    ///    - each request is sent once, to "/photos/", or "/archive/photos/" for the copies
    ///    - the copies' x-amz-copy-source and the rename's x-amz-rename-source stay "my-app-bucket/photos/" and
    ///      "photos/", as given
    ///
    func testEveryKeyedRequestKeepsATrailingSlash() async throws {
        let engine = CapturingHTTPClient()
        let s3 = try AmplifyS3Client.test(dependencies: .test(engine: engine)).s3Client
        let (bucket, key, copy, source) = ("my-app-bucket", "photos/", "archive/photos/", "my-app-bucket/photos/")
        let requests: [(name: String, path: String, send: () async throws -> Void)] = [
            ("AbortMultipartUpload", "/photos/", {
                _ = try await s3.abortMultipartUpload(input: .init(bucket: bucket, key: key, uploadId: "upload-1"))
            }),
            ("CompleteMultipartUpload", "/photos/", {
                _ = try await s3.completeMultipartUpload(input: .init(bucket: bucket, key: key, uploadId: "upload-1"))
            }),
            ("CopyObject", "/archive/photos/", {
                _ = try await s3.copyObject(input: .init(bucket: bucket, copySource: source, key: copy))
            }),
            ("CreateMultipartUpload", "/photos/", {
                _ = try await s3.createMultipartUpload(input: .init(bucket: bucket, key: key))
            }),
            ("DeleteObjectAnnotation", "/photos/", {
                _ = try await s3.deleteObjectAnnotation(input: .init(annotationName: "a", bucket: bucket, key: key))
            }),
            ("DeleteObject", "/photos/", { _ = try await s3.deleteObject(input: .init(bucket: bucket, key: key)) }),
            ("DeleteObjectTagging", "/photos/", {
                _ = try await s3.deleteObjectTagging(input: .init(bucket: bucket, key: key))
            }),
            ("GetObjectAcl", "/photos/", { _ = try await s3.getObjectAcl(input: .init(bucket: bucket, key: key)) }),
            ("GetObjectAnnotation", "/photos/", {
                _ = try await s3.getObjectAnnotation(input: .init(annotationName: "a", bucket: bucket, key: key))
            }),
            ("GetObjectAttributes", "/photos/", {
                _ = try await s3.getObjectAttributes(input: .init(bucket: bucket, key: key))
            }),
            ("GetObject", "/photos/", { _ = try await s3.getObject(input: .init(bucket: bucket, key: key)) }),
            ("GetObjectLegalHold", "/photos/", {
                _ = try await s3.getObjectLegalHold(input: .init(bucket: bucket, key: key))
            }),
            ("GetObjectRetention", "/photos/", {
                _ = try await s3.getObjectRetention(input: .init(bucket: bucket, key: key))
            }),
            ("GetObjectTagging", "/photos/", {
                _ = try await s3.getObjectTagging(input: .init(bucket: bucket, key: key))
            }),
            ("GetObjectTorrent", "/photos/", {
                _ = try await s3.getObjectTorrent(input: .init(bucket: bucket, key: key))
            }),
            ("HeadObject", "/photos/", { _ = try await s3.headObject(input: .init(bucket: bucket, key: key)) }),
            ("ListObjectAnnotations", "/photos/", {
                _ = try await s3.listObjectAnnotations(input: .init(bucket: bucket, key: key))
            }),
            ("ListParts", "/photos/", {
                _ = try await s3.listParts(input: .init(bucket: bucket, key: key, uploadId: "upload-1"))
            }),
            ("PutObjectAcl", "/photos/", { _ = try await s3.putObjectAcl(input: .init(bucket: bucket, key: key)) }),
            ("PutObjectAnnotation", "/photos/", {
                _ = try await s3.putObjectAnnotation(input: .init(annotationName: "a", bucket: bucket, key: key))
            }),
            ("PutObject", "/photos/", { _ = try await s3.putObject(input: .init(bucket: bucket, key: key)) }),
            ("PutObjectLegalHold", "/photos/", {
                _ = try await s3.putObjectLegalHold(input: .init(bucket: bucket, key: key))
            }),
            ("PutObjectRetention", "/photos/", {
                _ = try await s3.putObjectRetention(input: .init(bucket: bucket, key: key))
            }),
            ("PutObjectTagging", "/photos/", {
                _ = try await s3.putObjectTagging(input: .init(bucket: bucket, key: key))
            }),
            ("RenameObject", "/archive/photos/", {
                _ = try await s3.renameObject(input: .init(bucket: bucket, key: copy, renameSource: key))
            }),
            ("RestoreObject", "/photos/", { _ = try await s3.restoreObject(input: .init(bucket: bucket, key: key)) }),
            ("SelectObjectContent", "/photos/", {
                _ = try await s3.selectObjectContent(input: .init(bucket: bucket, key: key))
            }),
            ("UpdateObjectEncryption", "/photos/", {
                _ = try await s3.updateObjectEncryption(input: .init(bucket: bucket, key: key))
            }),
            ("UploadPartCopy", "/archive/photos/", {
                _ = try await s3.uploadPartCopy(
                    input: .init(bucket: bucket, copySource: source, key: copy, partNumber: 1, uploadId: "upload-1")
                )
            }),
            ("UploadPart", "/photos/", {
                _ = try await s3.uploadPart(input: .init(bucket: bucket, key: key, partNumber: 1, uploadId: "upload-1"))
            })
        ]

        for request in requests {
            let before = engine.requests.count
            _ = try? await request.send()
            let sent = engine.requests.dropFirst(before)
            XCTAssertEqual(sent.map(\.path), [request.path], request.name)
        }
        let headers = engine.requests.map {
            [$0.headers.value(for: "x-amz-copy-source"), $0.headers.value(for: "x-amz-rename-source")]
        }
        XCTAssertEqual(headers.filter { $0 != [nil, nil] }, [[source, nil], [nil, key], [source, nil]])
    }

    /// Presigned URLs keep a key's trailing "/", from the base configuration and from its copies.
    ///
    /// - Given: a client's `s3Client` configuration, and its copy for `eu-west-1` with acceleration
    /// - When:
    ///    - a GetObject, a PutObject and an UploadPart for "photos/" are presigned with each
    /// - Then:
    ///    - each URL's path is "/photos/", on the bucket's host in `us-east-1`, or its accelerated host
    ///    - the GetObject URL's `Key` query item stays "photos/"
    ///
    func testPresignedURLsKeepATrailingSlash() async throws {
        let base = try AmplifyS3Client.test().s3Client.config
        let accelerated = S3ClientFactory.configuration(
            copying: base,
            for: ServiceClientCache.Key(region: "eu-west-1", accelerate: true)
        )
        let configurations = [
            (base, "my-app-bucket.s3.us-east-1.amazonaws.com"),
            (accelerated, "my-app-bucket.s3-accelerate.amazonaws.com")
        ]
        for (configuration, host) in configurations {
            let get = try await GetObjectInput(bucket: "my-app-bucket", key: "photos/")
                .presignURL(config: configuration, expiration: 60)
            let put = try await PutObjectInput(bucket: "my-app-bucket", key: "photos/")
                .presignURL(config: configuration, expiration: 60)
            let part = try await UploadPartInput(bucket: "my-app-bucket", key: "photos/", partNumber: 1, uploadId: "upload-1")
                .presignURL(config: configuration, expiration: 60)

            for url in [get, put, part] {
                let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(url), resolvingAgainstBaseURL: false))
                XCTAssertEqual(components.percentEncodedPath, "/photos/", host)
                XCTAssertEqual(components.host, host)
            }
            let getComponents = try XCTUnwrap(URLComponents(url: XCTUnwrap(get), resolvingAgainstBaseURL: false))
            XCTAssertEqual(getComponents.queryItems?.first { $0.name == "Key" }?.value, "photos/", host)
        }
    }

    /// Only the "/" the SDK dropped is put back, and requests without a key are left alone.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with an error the SDK doesn't retry, and
    ///   one whose `configureClient` sets path-style addressing and assigns an empty list of interceptors
    /// - When:
    ///    - the first `s3Client` sends a HeadObject for "a//", "a b/", "a/b" and "/", and a ListObjectsV2 with the
    ///      prefix "photos/"
    ///    - the second sends a HeadObject for "photos/" and "/"
    /// - Then:
    ///    - the HeadObjects go to "/a//", "/a%20b/" and "/a/b": a key's "/" are all kept, and none is added to a key
    ///      without one
    ///    - the HeadObject for "/" goes to "/", as the SDK sends it: the SDK's signer reads a path that starts with "//"
    ///      as a host and would send it empty, so it is left as it is
    ///    - the ListObjectsV2 goes to "/", with the prefix in its query
    ///    - the path-style HeadObjects go to "/my-app-bucket/photos/" and "/my-app-bucket//", so the interceptor is
    ///      added after `configureClient`
    ///
    func testOnlyTheSlashTheSDKDroppedIsRestored() async throws {
        let engine = CapturingHTTPClient()
        let s3 = try AmplifyS3Client.test(dependencies: .test(engine: engine)).s3Client
        let pathStyle = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.forcePathStyle = true
                configuration.httpInterceptorProviders = []
            }),
            dependencies: .test(engine: engine)
        ).s3Client

        for key in ["a//", "a b/", "a/b", "/"] {
            _ = try? await s3.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: key))
        }
        _ = try? await s3.listObjectsV2(input: ListObjectsV2Input(bucket: "my-app-bucket", prefix: "photos/"))
        for key in ["photos/", "/"] {
            _ = try? await pathStyle.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: key))
        }

        let requests = engine.requests
        XCTAssertEqual(
            requests.map(\.path),
            ["/a//", "/a%20b/", "/a/b", "/", "/", "/my-app-bucket/photos/", "/my-app-bucket//"]
        )
        XCTAssertEqual(requests[4].queryItems?.first { $0.name == "prefix" }?.value, "photos%2F")
    }

    /// A path that an interceptor of the app's already fixed or changed is left alone.
    ///
    /// - Given: clients whose `configureClient` adds an interceptor that puts the "/" back itself, as an app working
    ///   around the SDK would, one of them with path-style addressing, and a client whose interceptor sends every
    ///   request to "/elsewhere"
    /// - When:
    ///    - the first sends a HeadObject for "photos/", the path-style one for "/", and the last for "photos/"
    /// - Then:
    ///    - they go to "/photos/", "/my-app-bucket//" and "/elsewhere": no "/" is added to a path that already ends
    ///      with the key, even a key of only "/", nor to a path that doesn't end with the key short of its "/"
    ///
    func testAPathTheAppsInterceptorSetIsLeftAlone() async throws {
        let engine = CapturingHTTPClient()
        func send(
            _ key: String,
            pathStyle: Bool = false,
            rewritingPathWith rewrite: @escaping @Sendable (String) -> String
        ) async throws {
            let client = try AmplifyS3Client.test(
                options: AmplifyS3ClientOptions(configureClient: { configuration in
                    configuration.forcePathStyle = pathStyle
                    configuration.addInterceptorProvider(PathRewriterProvider(rewrite: rewrite))
                }),
                dependencies: .test(engine: engine)
            )
            _ = try? await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: key))
        }

        try await send("photos/") { $0 + "/" }
        try await send("/", pathStyle: true) { $0 + "/" }
        try await send("photos/") { _ in "/elsewhere" }

        XCTAssertEqual(engine.requests.map(\.path), ["/photos/", "/my-app-bucket//", "/elsewhere"])
    }

    /// The "/" is back before each attempt is signed, so the signature covers it.
    ///
    /// - Given: an engine that answers every request with a retryable 503, and a client whose `configureClient` sets 2
    ///   retries with no delay and adds an interceptor that records each path the SDK is about to sign
    /// - When:
    ///    - `s3Client` sends a HeadObject for "photos/"
    /// - Then:
    ///    - each of the 3 attempts is signed for "/photos/" and sent to "/photos/"
    ///
    func testEachAttemptIsSignedWithTheSlash() async throws {
        let engine = CapturingHTTPClient(respond: { _ in
            HTTPResponse(headers: Headers(["Content-Length": "0"]), body: .noStream, statusCode: .serviceUnavailable)
        })
        let signed = SignedPaths()
        let client = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { configuration in
                configuration.retryStrategyOptions = RetryStrategyOptions(backoffStrategy: NoDelay(), maxRetriesBase: 2)
                configuration.addInterceptorProvider(SignedPathsRecorderProvider(signed: signed))
            }),
            dependencies: .test(engine: engine)
        )

        _ = try? await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "photos/"))

        let signedPaths = await signed.paths
        XCTAssertEqual(signedPaths, ["/photos/", "/photos/", "/photos/"])
        XCTAssertEqual(engine.requests.map(\.path), ["/photos/", "/photos/", "/photos/"])
    }
}

/// The paths `SignedPathsRecorder` saw.
private actor SignedPaths {
    private(set) var paths: [String] = []

    func append(_ path: String) {
        paths.append(path)
    }
}

/// Adds `SignedPathsRecorder` to every SDK operation.
private struct SignedPathsRecorderProvider: HttpInterceptorProvider {
    let signed: SignedPaths

    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        SignedPathsRecorder<InputType, OutputType>(signed: signed)
    }
}

/// Records the path of each attempt's request just before it is signed, after every interceptor changed it.
private struct SignedPathsRecorder<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    let signed: SignedPaths

    func readBeforeSigning(context: some AfterSerialization<InputType, HTTPRequest>) async throws {
        await signed.append(context.getRequest().path)
    }
}

/// Adds `PathRewriter` to every SDK operation.
private struct PathRewriterProvider: HttpInterceptorProvider {
    let rewrite: @Sendable (String) -> String

    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        PathRewriter<InputType, OutputType>(rewrite: rewrite)
    }
}

/// Sets each request's path to what `rewrite` makes of it, before Amplify's interceptor sees it.
private struct PathRewriter<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    let rewrite: @Sendable (String) -> String

    func modifyBeforeSigning(context: some MutableRequest<InputType, HTTPRequest>) async throws {
        let request = context.getRequest()
        context.updateRequest(updated: request.toBuilder().withPath(rewrite(request.path)).build())
    }
}

/// A retry backoff with no delay, so retries run at once.
private struct NoDelay: RetryBackoffStrategy {
    func computeNextBackoffDelay(attempt: Int) -> TimeInterval {
        0
    }
}
