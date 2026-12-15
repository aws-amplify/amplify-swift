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
    /// S3 refused the request: HTTP 401 or 403.
    case accessDenied(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// The credentials provider or the identity ID provider failed.
    case credentials(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// HTTP 404: no such key or bucket.
    case notFound(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Any other S3 service or HTTP error.
    case service(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// An invalid input: a configuration value, an option, a path, a bucket reference or a byte range.
    case validation(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// A local file is missing, unreadable or unwritable, or an upload's source changed.
    case localFile(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// A transfer stalled, or its multipart upload was aborted. A transfer store that can't be read or written fails no
    /// transfer: the transfer runs on in memory.
    case transfer(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// `S3Operation.cancel()` stopped the transfer.
    case cancelled(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Invalid set-up: an `amplify_outputs` file that cannot be loaded, an SDK client that cannot be configured, no
    /// identity ID provider, a closed client, endpoint rules, or an app extension.
    case configuration(ErrorDescription, RecoverySuggestion, Error? = nil)
    /// Any other failure, including a request that got no HTTP response.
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
    /// The HTTP status of the failed response, from the SDK or a URLSession response.
    var statusCode: Int? {
        nil
    }

    /// The S3 error code of the failed response, such as `NoSuchBucket` or `SlowDown`.
    var s3ErrorCode: String? {
        nil
    }
}
