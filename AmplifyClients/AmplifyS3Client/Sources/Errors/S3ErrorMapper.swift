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
/// Descriptions name S3's status and error code, never S3's message, an SDK error's or an endpoint rule's, which can
/// hold the key, the identity ID or the bucket's ARN; those stay in the error underneath.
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
        if isInvalidRegion(error) {
            return invalidRegion(error)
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
        return S3Error.unknown("The client could not \(action).", Text.retry, error)
    }

    // MARK: - Credentials

    /// A failure of the credentials provider, or of a resolver set in `configureClient`, with the error it threw
    /// underneath.
    static func credentials(_ error: Error) -> S3Error {
        if let credentialsError = error as? CredentialsError {
            return .credentials(credentialsError.errorDescription, credentialsError.recoverySuggestion, credentialsError)
        }
        return .credentials(
            "The credentials provider could not provide credentials.",
            "Check the credentials provider passed to AmplifyS3Client, or the resolver set in configureClient; the "
                + "underlying error is the one it threw.",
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
        // Rule messages can name a bucket ARN's account ID or a custom endpoint; rules also take Key, Prefix and CopySource.
        switch message {
        case let text? where text.contains("Path-style addressing cannot be used with S3 Accelerate"):
            return .configuration(
                "No S3 endpoint fits this request: Path-style addressing cannot be used with S3 Accelerate.",
                "Turn off useAccelerateEndpoint for this bucket: S3 Transfer Acceleration cannot be used with path-style "
                    + "addressing or a bucket name that contains a dot.",
                error
            )
        case let text? where text.contains("Accelerate cannot be used with FIPS"):
            return .configuration(
                "No S3 endpoint fits this request: Accelerate cannot be used with FIPS.",
                "Turn off useAccelerateEndpoint, or FIPS in configureClient: S3 Transfer Acceleration has no FIPS endpoint.",
                error
            )
        case let text? where text.contains("Invalid region: region was not a valid DNS name"):
            return invalidRegion(error)
        default:
            return .configuration("No S3 endpoint fits this request.", Text.checkEndpoint, error)
        }
    }

    /// Whether `error` is the SDK's own region check, which it makes where the endpoint rules don't, as for a bucket it
    /// addresses path-style. Only the start of its message is read; it isn't quoted.
    private static func isInvalidRegion(_ error: Error) -> Bool {
        guard case .invalidValue(let text)? = error as? ClientError else {
            return false
        }
        return text.hasPrefix("Invalid region: ")
    }

    /// A region that isn't a valid host label, which the endpoint rules or the SDK refuse.
    private static func invalidRegion(_ error: Error) -> S3Error {
        .configuration(
            "No S3 endpoint fits this request: Invalid region: region was not a valid DNS name.",
            Text.checkEndpoint,
            error
        )
    }

    // MARK: - S3 responses

    /// Codes that S3 sends when it rejects the request's credentials, with HTTP 400 or 403.
    static let rejectedCredentialsCodes: Set<String> = [
        "ExpiredToken", "InvalidToken", "TokenRefreshRequired", "InvalidAccessKeyId", "SignatureDoesNotMatch",
        "RequestTimeTooSkewed", "InvalidSecurity"
    ]

    /// Codes for a malformed signature, in a header or a presigned query. Either can blame the signing region;
    /// otherwise the header's is about the credentials, and the query's about the presigned URL's parameters.
    static let signatureFormatCodes: Set<String> = ["AuthorizationHeaderMalformed", "AuthorizationQueryParametersError"]

    /// Codes for a failure that a later retry may not hit, whatever their status.
    static let transientCodes: Set<String> = [
        "SlowDown", "RequestTimeout", "InternalError", "ServiceUnavailable", "Throttling", "OperationAborted"
    ]

    /// Codes for an object in an archive storage class, which has to be restored first.
    static let archivedCodes: Set<String> = ["InvalidObjectState", "ObjectNotInActiveTierError"]

    private static func response(_ details: S3ResponseDetails, underlying: Error) -> S3Error {
        byCode(details, underlying: underlying) ?? byStatus(details, underlying: underlying)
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
        case let code? where signatureFormatCodes.contains(code):
            return signatureFormat(code, details, underlying: underlying)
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
        case "InvalidRequest" where details.message?.contains("copy source is larger than the maximum allowable size") == true:
            return .service(
                "The source object is larger than 5 GiB, the most one CopyObject request copies. \(summary)",
                "Copy an object of up to 5 GiB (5,368,709,120 bytes) with copy, which makes one CopyObject request and does "
                    + "not copy in parts; copy a larger one with UploadPartCopy through s3Client.",
                underlying
            )
        case let code? where rejectedCredentialsCodes.contains(code):
            return rejectedCredentials(summary, underlying: underlying)
        case let code? where transientCodes.contains(code):
            return .service("S3 could not complete the request. \(summary)", Text.retryLater, underlying)
        case let code? where archivedCodes.contains(code):
            return .service("The object is archived. \(summary)", "Restore the archived object, then try again.", underlying)
        default:
            return nil
        }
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
        case 403 where details.isExpiredPresignedURL:
            return .accessDenied(
                "The presigned URL had expired when S3 got the request. \(summary)",
                "Check that the device's date and time are correct: the client signs its URLs by the device's clock. "
                    + "Then retry the operation.",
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
                    + "invalid credentials, a request signed for another region, or an object encrypted with a "
                    + "customer-provided key (SSE-C), which AmplifyS3Client can't read. Check the credentials provider, "
                    + "the device clock, the bucket's region and the object's encryption.",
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
        case 408, 429, 500, 502, 503, 504:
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

    /// A wrong signing region if S3 blames one; otherwise the presigned query's parameters, or the header's credentials.
    private static func signatureFormat(_ code: String, _ details: S3ResponseDetails, underlying: Error) -> S3Error {
        let summary = details.summary
        if details.blamesRegion {
            return .service(
                "The request was signed for another region than the bucket's. \(summary)\(regionSentence(details))",
                Text.setRegion,
                underlying
            )
        }
        guard code == "AuthorizationQueryParametersError" else {
            return rejectedCredentials(summary, underlying: underlying)
        }
        return .service(
            "S3 refused the presigned request's parameters. \(summary)",
            "Check any endpoint set in configureClient, and that the credentials provider returns a valid access key ID. "
                + "If both are right, this is a bug in AmplifyS3Client: report it with the underlying error, which has "
                + "S3's message.",
            underlying
        )
    }

    private static func rejectedCredentials(_ summary: String, underlying: Error) -> S3Error {
        .accessDenied(
            "S3 did not accept the request's credentials. \(summary)",
            "Check that the credentials provider returns current, valid credentials and that the device clock is "
                + "correct, then retry the operation.",
            underlying
        )
    }

    private static func regionSentence(_ details: S3ResponseDetails) -> String {
        (details.bucketRegion ?? details.expectedRegion).map { " The bucket is in \($0)." } ?? ""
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
