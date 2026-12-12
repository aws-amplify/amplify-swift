//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
import ClientRuntime
import Foundation
import Smithy
import SmithySerialization

/// Maps what an SDK call or a transfer threw to `S3Error`. An `S3Error` and a `CancellationError` pass through.
///
/// Descriptions name S3's status and error code, never S3's message, which can hold the key or the identity ID.
enum S3ErrorMapper {
    /// - Parameter action: A fixed phrase that reads after "could not", such as "get the object's properties". It is
    ///   logged and shown in descriptions, so it never holds a key, path or identity ID.
    static func map(_ error: Error, action: String) -> Error {
        if error is S3Error || error is CancellationError {
            return error
        }
        if error is CredentialsError {
            return credentials(error)
        }
        if let endpointError = error as? EndpointError {
            return endpoint(endpointError)
        }
        if let details = S3ResponseDetails(error) {
            return response(details, underlying: error)
        }
        if let mapped = urlLoading(error) {
            return mapped
        }
        if error is ResponseDecodingError {
            return S3Error.unknown(Text.unreadableResponse, Text.retryLater, error)
        }
        if let clientError = error as? ClientError {
            return S3Error.unknown("The client could not \(action): \(message(of: clientError))", Text.retry, error)
        }
        return S3Error.unknown("The client could not \(action).", Text.retry, error)
    }

    // MARK: - Credentials

    /// A failure of the credentials provider, with the error it threw underneath.
    static func credentials(_ error: Error) -> S3Error {
        if let credentialsError = error as? CredentialsError {
            return .credentials(credentialsError.errorDescription, credentialsError.recoverySuggestion, credentialsError)
        }
        return .credentials(
            "The credentials provider could not provide credentials.",
            "Check the credentials provider passed to AmplifyS3Client; the underlying error is the one it threw.",
            error
        )
    }

    // MARK: - Endpoint

    private static func endpoint(_ error: EndpointError) -> S3Error {
        var message: String?
        if case .unresolved(let text) = error {
            message = text
        } else if case .authScheme(let text) = error {
            message = text
        } else if case .hostnameIsNil(let text) = error {
            message = text
        } else if case .partitionsEmpty(let text) = error {
            message = text
        }
        guard let message, !message.isEmpty else {
            return .configuration("No S3 endpoint fits this request.", Text.checkEndpoint, error)
        }
        let ending = message.hasSuffix(".") ? "" : "."
        let suggestion = switch message {
        case let text where text.contains("Path-style addressing cannot be used with S3 Accelerate"):
            "Turn off useAccelerateEndpoint for this bucket: S3 Transfer Acceleration cannot be used with path-style "
                + "addressing or a bucket name that contains a dot."
        case let text where text.contains("Accelerate cannot be used with FIPS"):
            "Turn off useAccelerateEndpoint, or FIPS in configureClient: S3 Transfer Acceleration has no FIPS endpoint."
        default:
            Text.checkEndpoint
        }
        return .configuration("No S3 endpoint fits this request: \(message)\(ending)", suggestion, error)
    }

    // MARK: - S3 responses

    /// Codes that S3 sends when it rejects the request's credentials, with HTTP 400 or 403.
    static let rejectedCredentialsCodes: Set<String> = [
        "ExpiredToken", "InvalidToken", "TokenRefreshRequired", "InvalidAccessKeyId", "SignatureDoesNotMatch",
        "RequestTimeTooSkewed", "InvalidSecurity"
    ]

    /// Codes for a malformed signature, in a header or a presigned query: a wrong region, or rejected credentials.
    static let signatureFormatCodes: Set<String> = ["AuthorizationHeaderMalformed", "AuthorizationQueryParametersError"]

    /// Codes for a failure that a later retry may not hit, whatever their status.
    static let transientCodes: Set<String> = [
        "SlowDown", "RequestTimeout", "InternalError", "ServiceUnavailable", "Throttling", "OperationAborted"
    ]

    /// Codes for an object in an archive storage class, which has to be restored first.
    static let archivedCodes: Set<String> = ["InvalidObjectState", "ObjectNotInActiveTierError"]

    private static func response(_ details: S3ResponseDetails, underlying: Error) -> S3Error {
        byPrecondition(details, underlying: underlying)
            ?? byCode(details, underlying: underlying)
            ?? byStatus(details, underlying: underlying)
    }

    /// The codes that say more than their status.
    private static func byCode(_ details: S3ResponseDetails, underlying: Error) -> S3Error? {
        let summary = details.summary
        switch details.errorCode {
        case "NoSuchKey":
            return .notFound(
                "The object does not exist. \(summary)",
                "Check the path, and that the object was uploaded to this bucket.",
                underlying
            )
        case "NoSuchBucket":
            return .notFound("The bucket does not exist. \(summary)", Text.checkBucket, underlying)
        case "NoSuchUpload":
            return .notFound("The multipart upload no longer exists. \(summary)", "Start the upload again.", underlying)
        case let code? where signatureFormatCodes.contains(code) && details.mentionsRegion:
            return .service(
                "The request was signed for another region than the bucket's. \(summary)\(regionSentence(details))",
                Text.setRegion,
                underlying
            )
        case "IllegalLocationConstraintException":
            return .service(
                "The request was sent to another region than the bucket's. \(summary)\(regionSentence(details))",
                Text.setRegion,
                underlying
            )
        case "InvalidRequest" where details.message?.contains("Transfer Acceleration") == true:
            return .service(
                "S3 Transfer Acceleration is not on for this bucket. \(summary)",
                "Turn on Transfer Acceleration for the bucket, or turn off useAccelerateEndpoint.",
                underlying
            )
        case let code? where rejectedCredentialsCodes.contains(code) || signatureFormatCodes.contains(code):
            return .accessDenied(
                "S3 did not accept the request's credentials. \(summary)",
                "Check that the credentials provider returns current, valid credentials and that the device clock is "
                    + "correct, then retry the operation.",
                underlying
            )
        case let code? where transientCodes.contains(code):
            return .service("S3 could not complete the request. \(summary)", Text.retryLater, underlying)
        case let code? where archivedCodes.contains(code):
            return .service("The object is archived. \(summary)", "Restore the archived object, then try again.", underlying)
        default:
            return nil
        }
    }

    /// A failed precondition. Only a resumed download sends one: `If-Match` on the version it paused with.
    private static func byPrecondition(_ details: S3ResponseDetails, underlying: Error) -> S3Error? {
        guard details.errorCode == "PreconditionFailed" else {
            return nil
        }
        return .service("The object changed while it was being downloaded. \(details.summary)", "Start the download again.", underlying)
    }

    private static func byStatus(_ details: S3ResponseDetails, underlying: Error) -> S3Error {
        let summary = details.summary
        switch details.statusCode {
        case 404:
            return .notFound(
                "The object or its bucket does not exist. \(summary)",
                "Check the path, and the bucket's name and region.",
                underlying
            )
        case 401:
            return .accessDenied(
                "The request was not authenticated. \(summary)",
                "Check the credentials provider, and any endpoint set in configureClient.",
                underlying
            )
        case 403:
            let noCodeSentence = details.errorCode == nil
                ? " S3 sent no error code (a HEAD response never has one), so this can also be a wrong device clock or "
                    + "rejected credentials."
                : ""
            return .accessDenied(
                "S3 denied access. \(summary)",
                "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this path. S3 "
                    + "also answers 403 to a read of an object that does not exist when the credentials cannot list "
                    + "the bucket."
                    + noCodeSentence,
                underlying
            )
        case 400 where details.errorCode == nil:
            return .service(
                "S3 refused the request. \(summary)\(regionSentence(details))",
                "S3 sent no error code (a HEAD response never has one); a 400 without one usually means expired or "
                    + "invalid credentials, or a request signed for another region. Check the credentials provider, the "
                    + "device clock and the bucket's region.",
                underlying
            )
        case 304:
            return .service(
                "S3 reported the object as not modified. \(summary)",
                "Retry the operation without a conditional header.",
                underlying
            )
        case 300 ..< 400:
            return .service(
                "S3 redirected the request, which the client does not follow. \(summary)\(regionSentence(details))",
                Text.setRegion,
                underlying
            )
        case 429, 500, 502, 503, 504:
            return .service("S3 could not complete the request. \(summary)", Text.retryLater, underlying)
        default:
            return .service(
                "S3 refused the request. \(summary)",
                details.errorCode == nil
                    ? "The description has S3's status: check the request against it before retrying."
                    : "The description has S3's status and error code: check the request against them before retrying.",
                underlying
            )
        }
    }

    private static func regionSentence(_ details: S3ResponseDetails) -> String {
        details.bucketRegion.map { " The bucket is in \($0)." } ?? ""
    }

    // MARK: - Other SDK errors

    private static func message(of error: ClientError) -> String {
        switch error {
        case .serializationFailed(let message), .dataNotFound(let message), .unknownError(let message),
             .authError(let message), .invalidValue(let message):
            message
        }
    }

    enum Text {
        static let retry = "Retry the operation."
        static let retryLater = "This is usually temporary. Retry the operation later."
        static let checkNetwork = "Check the network connection, then retry the operation."
        static let unreadableResponse = "S3's response could not be read."
        static let setRegion = "Set the bucket's region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in the "
            + "options."
        static let checkBucket = "Check the bucket's name and region in AmplifyS3ClientConfiguration, or in the S3Bucket "
            + "passed in the options."
        static let checkEndpoint = "Check the region, the bucket name and useAccelerateEndpoint, and any endpoint setting "
            + "made in configureClient."
    }
}
