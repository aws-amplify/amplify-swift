//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

/// Presigns query-signed object URLs with the SDK configuration for the bucket's region and acceleration setting, so
/// `configureClient`'s changes apply.
struct Presigner: Sendable {
    /// The SDK gave no URL, or one `URLComponents` cannot read. It never holds the URL, which carries the key, the
    /// access key ID and the session token.
    struct UnreadableURL: Error {}

    /// What a presign throws when the SDK builds no URL it can read. With the default configuration it builds one for
    /// any key, so only an endpoint or HTTP interceptor set in `configureClient` causes it, and a retry can't help.
    static var unbuildableURL: S3Error {
        .configuration(
            "The client could not create the URL.",
            "Check the endpoint and any HTTP interceptors set in configureClient: the S3 SDK could not build a URL "
                + "with them.",
            UnreadableURL()
        )
    }

    let clients: ServiceClientCache

    /// A URL for `method` on `key` in `target`, normalised by `normalized(_:)`.
    ///
    /// The credentials provider is asked in the calling task, so inside `ClientCore.perform` its failure is
    /// `.credentials`.
    ///
    /// - Parameters:
    ///   - seconds: How long the URL is valid, in whole seconds from 1 to 2^63. The signer drops a fraction, and traps
    ///     on a negative or NaN value.
    ///   - responseContentEncoding: For a GET, the `Content-Encoding` S3 answers with, signed into the URL as
    ///     `response-content-encoding`; ignored for a PUT.
    ///   - metadata: For a PUT, user metadata the URL carries and signs as `x-amz-meta-` query items, which S3 stores
    ///     with the object; a GET ignores it. The `Content-Type` an upload sends is not signed, so it needs none.
    /// - Throws: What the SDK throws, such as the credentials provider's error or an `EndpointError`, or
    ///   `unbuildableURL`.
    func url(
        _ method: S3AccessMethod,
        key: String,
        in target: BucketTarget,
        seconds: TimeInterval,
        accelerate: Bool,
        responseContentEncoding: String? = nil,
        metadata: [String: String] = [:]
    ) async throws -> URL {
        let configuration = clients.configuration(for: ServiceClientCache.Key(region: target.region, accelerate: accelerate))
        let presigned: URL? = switch method {
        case .get:
            try await GetObjectInput(bucket: target.bucketName, key: key, responseContentEncoding: responseContentEncoding)
                .presignURL(config: configuration, expiration: seconds)
        case .put:
            try await PutObjectInput(bucket: target.bucketName, key: key, metadata: metadata)
                .presignURL(config: configuration, expiration: seconds)
        }
        guard let presigned, let url = Self.normalized(presigned) else {
            throw Self.unbuildableURL
        }
        return url
    }

    /// A URL for `request`'s UploadPart, normalised by `normalized(_:)`. It carries none of the object's content type,
    /// metadata and server-side encryption, which only the Create sends.
    ///
    /// - Parameter seconds: How long the URL is valid, as for
    ///   `url(_:key:in:seconds:accelerate:responseContentEncoding:metadata:)`.
    /// - Throws: What the SDK throws, or `unbuildableURL`.
    func partURL(for request: MultipartUploadMachine.PartRequest, seconds: TimeInterval) async throws -> URL {
        let configuration = clients.configuration(for: ServiceClientCache.Key(region: request.target.region, accelerate: request.accelerate))
        let input = UploadPartInput(
            bucket: request.target.bucketName,
            key: request.key,
            partNumber: request.partNumber,
            uploadId: request.uploadId
        )
        guard let presigned = try await input.presignURL(config: configuration, expiration: seconds),
              let url = Self.normalized(presigned) else {
            throw Self.unbuildableURL
        }
        return url
    }

    /// V2's normalisation: the session token re-encoded with `.alphanumerics`, so a `+`, `/` or `=` in it stays escaped
    /// whatever reads the URL, and the scheme's default port removed; unlike V2, another port stays. `nil` if
    /// `URLComponents` cannot read `url`.
    static func normalized(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch (components.scheme?.lowercased(), components.port) {
        case ("https", 443), ("http", 80):
            components.port = nil
        default:
            break
        }
        if let items = components.percentEncodedQueryItems, items.contains(where: { $0.name == securityTokenName }) {
            components.percentEncodedQueryItems = items.map { item in
                guard item.name == securityTokenName,
                      let token = item.value?.removingPercentEncoding,
                      let escaped = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
                    return item
                }
                return URLQueryItem(name: item.name, value: escaped)
            }
        }
        return components.url
    }

    private static let securityTokenName = "X-Amz-Security-Token"
}

extension ServiceContext {
    /// A presigner for this client's SDK configurations.
    var presigner: Presigner {
        Presigner(clients: clients)
    }
}
