//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// An error from `AmplifyS3Client`. May gain cases in a minor release: switch with `@unknown default`.
@_spi(AmplifyExperimental)
public enum S3Error {
    /// S3 refused the request: HTTP 401, a 403 other than for an archived object, or a code such as `ExpiredToken` that
    /// rejects its credentials.
    ///
    /// A HEAD's error response has no body, so a HEAD whose credentials S3 refuses with 400, as for an expired session
    /// token, is `.service`, with `statusCode` 400 and no `s3ErrorCode`.
    case accessDenied(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// The credentials provider or the identity ID provider failed, or the identity ID provider returned an identity ID
    /// that is empty or blank, or has a "/" or a control character; the underlying error is the one it threw, if any.
    case credentials(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// HTTP 404: no such key, bucket or multipart upload.
    case notFound(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Any other S3 service or HTTP error, such as a server error, a redirect or an archived object.
    case service(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// An invalid input: a configuration value, an option, a path, a local URL, a bucket reference or a byte range.
    case validation(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// A local file is missing, unreadable or unwritable, or an upload's source changed.
    case localFile(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// A transfer stalled, or a transfer found in the transfer store could not be resumed or had not run for more than
    /// 7 days. A transfer store that can't be read or written fails no transfer: the transfer runs on in memory.
    /// Neither does resume data that can't be read: the paused download starts again from its first byte.
    case transfer(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// `S3Operation.cancel()` stopped the transfer.
    case cancelled(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Invalid set-up: an `amplify_outputs` file that cannot be loaded, an SDK client that cannot be configured, endpoint
    /// rules, no identity ID provider, a closed client, an app extension, or a background session another process holds.
    case configuration(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Any other failure, including a request that got no HTTP response. An error response from an SDK call whose body
    /// is not XML is `.unknown` too, with no `statusCode`.
    case unknown(ErrorDescription, RecoverySuggestion, Error? = nil)
}

@_spi(AmplifyExperimental)
extension S3Error: AmplifyError {
    public var errorDescription: ErrorDescription {
        switch self {
        case .accessDenied(let description, _, _),
             .credentials(let description, _, _),
             .notFound(let description, _, _),
             .service(let description, _, _),
             .validation(let description, _, _),
             .localFile(let description, _, _),
             .transfer(let description, _, _),
             .cancelled(let description, _, _),
             .configuration(let description, _, _),
             .unknown(let description, _, _):
            return description
        }
    }

    public var recoverySuggestion: RecoverySuggestion {
        switch self {
        case .accessDenied(_, let suggestion, _),
             .credentials(_, let suggestion, _),
             .notFound(_, let suggestion, _),
             .service(_, let suggestion, _),
             .validation(_, let suggestion, _),
             .localFile(_, let suggestion, _),
             .transfer(_, let suggestion, _),
             .cancelled(_, let suggestion, _),
             .configuration(_, let suggestion, _),
             .unknown(_, let suggestion, _):
            return suggestion
        }
    }

    public var underlyingError: Error? {
        switch self {
        case .accessDenied(_, _, let error),
             .credentials(_, _, let error),
             .notFound(_, _, let error),
             .service(_, _, let error),
             .validation(_, _, let error),
             .localFile(_, _, let error),
             .transfer(_, _, let error),
             .cancelled(_, _, let error),
             .configuration(_, _, let error),
             .unknown(_, _, let error):
            return error
        }
    }

    public init(errorDescription: ErrorDescription, recoverySuggestion: RecoverySuggestion, error: Error?) {
        if let error = error as? Self {
            self = error
        } else {
            self = .unknown(errorDescription, recoverySuggestion, error)
        }
    }
}

@_spi(AmplifyExperimental)
public extension S3Error {
    /// The HTTP status of S3's response, for `.accessDenied`, `.notFound` and `.service`; `nil` for the other cases.
    ///
    /// It is the status the SDK, or the URLSession transfer, reports. The SDK reports a 200 whose body is S3's error as
    /// 500, with any HTTP engine, and the default URLSession engine reports a status it does not know as 507.
    var statusCode: Int? {
        responseDetails?.statusCode
    }

    /// The S3 error code of S3's response, such as `NoSuchBucket` or `SlowDown`, for `.accessDenied`, `.notFound` and
    /// `.service`. `nil` when the response has none, and for the other cases; for a 404 without an error body the SDK
    /// reports `NotFound`.
    var s3ErrorCode: String? {
        responseDetails?.errorCode
    }
}

extension S3Error {
    /// The S3 response under one of the cases S3's responses map to.
    var responseDetails: S3ResponseDetails? {
        switch self {
        case .accessDenied(_, _, let error?), .notFound(_, _, let error?), .service(_, _, let error?):
            S3ResponseDetails(error)
        default:
            nil
        }
    }
}
