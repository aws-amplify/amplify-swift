//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// Resolves one operation's paths to object keys. Make one per operation: it keeps the identity ID provider's first
/// successful answer, so every `fromIdentityID` path of the operation gets the same identity ID.
struct PathResolver: Sendable {
    private let identityIDProvider: AmplifyS3ClientIdentityIDProvider?
    /// The provider's answer, once a call returns a usable one; a failed call or an unusable answer is not kept, so the
    /// next path asks again.
    private var identityID: String?

    init(identityIDProvider: AmplifyS3ClientIdentityIDProvider?) {
        self.identityIDProvider = identityIDProvider
    }

    /// The object key for `path`: the string exactly as given, never trimmed, or what the resolver builds from the
    /// identity ID; a trailing "/" reaches S3 too.
    ///
    /// - Throws: `S3Error.validation` if the key is empty, starts with "/" or is longer than 1,024 bytes in UTF-8. For
    ///   a `fromIdentityID` path, `S3Error.configuration` if the client has no identity ID provider,
    ///   `S3Error.credentials` if the provider fails, as an identity ID that is empty or blank, or has a "/" or a
    ///   control character, counts, and `CancellationError` if the task is cancelled before the provider is asked or by
    ///   the time it fails; nothing else checks for a cancel.
    mutating func key(for path: S3Path) async throws -> String {
        try await resolve(
            path,
            ifEmpty: Self.keySuggestion,
            ifIdentityPathEmpty: "Make the S3Path.fromIdentityID closure return the object's key, such as "
                + "\"private/<identity ID>/photo.jpg\"."
        )
    }

    /// The key prefix for `path`, for `list` and `listAll`: resolved and checked as `key(for:)` does, but an empty one
    /// suggests a key prefix.
    mutating func prefix(for path: S3Path) async throws -> String {
        try await resolve(
            path,
            ifEmpty: "Pass a key prefix, such as \"public/\".",
            ifIdentityPathEmpty: "Make the S3Path.fromIdentityID closure return a key prefix, such as "
                + "\"private/<identity ID>/\"."
        )
    }

    /// - Parameters:
    ///   - suggestion: The suggestion for an empty string path.
    ///   - identityPathSuggestion: The suggestion for an empty key from a `fromIdentityID` closure.
    private mutating func resolve(
        _ path: S3Path,
        ifEmpty suggestion: String,
        ifIdentityPathEmpty identityPathSuggestion: String
    ) async throws -> String {
        switch path.source {
        case .string(let key):
            try Self.validate(key, ifEmpty: suggestion)
            return key
        case .identityID(let resolver):
            let key = try await resolver(fetchIdentityID())
            try Self.validate(key, ifEmpty: identityPathSuggestion)
            return key
        }
    }

    private mutating func fetchIdentityID() async throws -> String {
        if let identityID {
            return identityID
        }
        guard let identityIDProvider else {
            throw Self.noIdentityIDProvider
        }
        try Task.checkCancellation()
        let identityID: String
        do {
            identityID = try await identityIDProvider()
        } catch {
            // As in `ClientCore.perform`, a failure after a cancel is the cancel, logged by its type alone.
            if Task.isCancelled {
                Self.log("Could not get the identity ID: cancelled, after \(type(of: error)).")
                throw CancellationError()
            }
            throw Self.providerFailure(error)
        }
        // An unusable answer is a failure too: it is not kept, and after a cancel it is the cancel.
        if let refusal = Self.refusal(of: identityID) {
            if Task.isCancelled {
                Self.log("Could not get the identity ID: cancelled, after \(refusal).")
                throw CancellationError()
            }
            throw S3Error.credentials(
                "The identity ID provider returned \(refusal).",
                "Check AmplifyS3ClientOptions.identityIDProvider; it must return the current identity's ID."
            )
        }
        self.identityID = identityID
        return identityID
    }

    /// What makes `identityID` unusable, if anything, to follow "returned": empty or blank, or a "/", which would put
    /// the key under another prefix, or a control character, such as a line break.
    private static func refusal(of identityID: String) -> String? {
        if identityID.isEmpty {
            return "an empty identity ID"
        }
        if identityID.allSatisfy(\.isWhitespace) {
            return "a blank identity ID"
        }
        if identityID.unicodeScalars.contains(where: { $0 == "/" || $0.properties.generalCategory == .control }) {
            return "an identity ID with a \"/\" or a control character in it"
        }
        return nil
    }

    /// An `AmplifyError` keeps its own texts: a `CredentialsError`, as from the credentials provider, and another, such
    /// as the Cognito client's `AmplifyCognitoClientError`, whose texts say how to recover.
    private static func providerFailure(_ error: Error) -> S3Error {
        if let amplifyError = error as? AmplifyError {
            return .credentials(amplifyError.errorDescription, amplifyError.recoverySuggestion, error)
        }
        return .credentials(
            "The identity ID provider could not provide an identity ID.",
            "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw.",
            error
        )
    }

    private static func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug(message)
    }

    /// S3's limit on a key's length, in UTF-8 bytes.
    private static let maximumKeyBytes = 1_024

    /// Keys are used verbatim: nothing is trimmed. An empty key and a leading "/" are refused, as in V2, but the "/" is
    /// found by Unicode scalar, so a "/" followed by a combining mark, which V2 accepted, is refused too. So is a key
    /// longer than S3's limit of 1,024 bytes in UTF-8, which V2 leaves to S3.
    ///
    /// - Parameter suggestion: The suggestion for an empty key.
    private static func validate(_ key: String, ifEmpty suggestion: String) throws {
        if key.isEmpty {
            throw S3Error.validation("The path is empty.", suggestion)
        }
        // By scalar, as S3 sees the key: `hasPrefix("/")` misses a "/" followed by a combining mark.
        if key.unicodeScalars.first == "/" {
            throw S3Error.validation(
                "The path starts with \"/\".",
                "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the key, remove it: "
                    + "\"/photo.jpg\" and \"photo.jpg\" are different keys."
            )
        }
        // S3 counts UTF-8 bytes, not characters.
        let bytes = key.utf8.count
        if bytes > maximumKeyBytes {
            throw S3Error.validation(
                "The path is \(bytes) bytes long in UTF-8; S3 keys are at most 1024 bytes.",
                "Use a shorter path."
            )
        }
    }
}

extension ServiceContext {
    /// A resolver for one operation's paths, with this client's identity ID provider.
    func pathResolver() -> PathResolver {
        PathResolver(identityIDProvider: identityIDProvider)
    }
}

extension PathResolver {
    /// What `key(for:)` throws for a path that needs no identity ID to check: a `fromString` path whose key is not
    /// valid, or a `fromIdentityID` path on a client without an identity ID provider; `nil` for any other path. It is
    /// synchronous, so it never asks the provider.
    func keyFailure(of path: S3Path) -> S3Error? {
        switch path.source {
        case .string(let key):
            do {
                try Self.validate(key, ifEmpty: Self.keySuggestion)
                return nil
            } catch {
                return error as? S3Error
            }
        case .identityID:
            return identityIDProvider == nil ? Self.noIdentityIDProvider : nil
        }
    }

    /// `key(for:)`'s suggestion for an empty key.
    private static let keySuggestion = "Pass the object's key, such as \"public/photo.jpg\"."

    /// What `key(for:)` throws for a `fromIdentityID` path on a client without an identity ID provider.
    private static let noIdentityIDProvider = S3Error.configuration(
        "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
        "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
    )
}
