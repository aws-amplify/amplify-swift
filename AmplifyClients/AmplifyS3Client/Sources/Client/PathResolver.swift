//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
import Foundation

/// Resolves one operation's paths to object keys. Make one per operation: it keeps the identity ID provider's first
/// successful answer, so every `fromIdentityID` path of the operation gets the same identity ID.
struct PathResolver: Sendable {
    private let identityIdProvider: AmplifyS3ClientIdentityIdProvider?
    /// The provider's answer, once a call succeeds; a failed call is not kept, so the next path asks again.
    private var identityId: String?

    init(identityIdProvider: AmplifyS3ClientIdentityIdProvider?) {
        self.identityIdProvider = identityIdProvider
    }

    /// The object key for `path`: the string exactly as given, never trimmed, or what the resolver builds from the
    /// identity ID.
    ///
    /// - Throws: `S3Error.validation` if the key is empty or starts with "/". For a `fromIdentityID` path,
    ///   `S3Error.configuration` if the client has no identity ID provider, `S3Error.credentials` if the provider fails,
    ///   and `CancellationError` if the task is cancelled before the provider is asked or by the time it fails; nothing
    ///   else checks for a cancel.
    mutating func key(for path: S3Path) async throws -> String {
        try await resolve(path, ifEmpty: "Pass the object's key, such as \"public/photo.jpg\".")
    }

    /// The key prefix for `path`, for `list` and `listAll`: resolved and checked as `key(for:)` does, but an empty one
    /// suggests a prefix, and `s3Client` to list the whole bucket.
    mutating func prefix(for path: S3Path) async throws -> String {
        try await resolve(
            path,
            ifEmpty: "Pass a key prefix, such as \"public/\". To list the whole bucket, use s3Client."
        )
    }

    /// - Parameter suggestion: The suggestion for an empty key.
    private mutating func resolve(_ path: S3Path, ifEmpty suggestion: String) async throws -> String {
        let key = switch path.source {
        case .string(let key):
            key
        case .identityID(let resolver):
            try await resolver(fetchIdentityId())
        }
        try Self.validate(key, ifEmpty: suggestion)
        return key
    }

    private mutating func fetchIdentityId() async throws -> String {
        if let identityId {
            return identityId
        }
        guard let identityIdProvider else {
            throw S3Error.configuration(
                "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
                "Pass identityIdProvider when you create the AmplifyS3Client."
            )
        }
        try Task.checkCancellation()
        let identityId: String
        do {
            identityId = try await identityIdProvider()
        } catch {
            // As in `ClientCore.perform`, a failure after a cancel is the cancel.
            if Task.isCancelled {
                throw CancellationError()
            }
            throw Self.providerFailure(error)
        }
        self.identityId = identityId
        return identityId
    }

    /// A `CredentialsError` keeps its own texts, as it does from the credentials provider.
    private static func providerFailure(_ error: Error) -> S3Error {
        if error is CredentialsError {
            return S3ErrorMapper.credentials(error)
        }
        return .credentials(
            "The identity ID provider could not provide an identity ID.",
            "Check the identityIdProvider passed to AmplifyS3Client; the underlying error is the one it threw.",
            error
        )
    }

    /// Keys are used verbatim: as in V2, only an empty key and a leading "/" are refused, but nothing is trimmed.
    private static func validate(_ key: String, ifEmpty suggestion: String) throws {
        if key.isEmpty {
            throw S3Error.validation("The path is empty.", suggestion)
        }
        // By scalar, as S3 sees the key: `hasPrefix("/")` misses a "/" followed by a combining mark.
        if key.unicodeScalars.first == "/" {
            throw S3Error.validation(
                "The path starts with \"/\".",
                "Remove the leading \"/\": paths are used as given, so \"/photo.jpg\" and \"photo.jpg\" are different keys."
            )
        }
    }
}

extension ServiceContext {
    /// A resolver for one operation's paths, with this client's identity ID provider.
    func pathResolver() -> PathResolver {
        PathResolver(identityIdProvider: identityIdProvider)
    }
}
