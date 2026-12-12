//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import ClientRuntime
import Smithy
import SmithyHTTPAPI
import SmithySerialization
import XCTest

final class S3ErrorMapperTests: XCTestCase {

    private enum Call {
        case head, get, list
    }

    private let accessDenied = "Check that the IAM policy of the credentials, and the bucket policy, allow this action on this path. "
        + "S3 also answers 403 to a read of an object that does not exist when the credentials cannot list the bucket."
    private let rejectedCredentials = "Check that the credentials provider returns current, valid credentials and that "
        + "the device clock is correct, then retry the operation."
    private let retryLater = "This is usually temporary. Retry the operation later."
    private let setRegion = "Set the bucket's region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in the options."
    private let checkNetwork = "Check the network connection, then retry the operation."
    private let providerFailed = "Check the credentials provider passed to AmplifyS3Client, or the resolver set in configureClient; "
        + "the underlying error is the one it threw."
    private let checkEndpoint = "Check the region, the bucket name and useAccelerateEndpoint, and any endpoint setting made in "
        + "configureClient."

    /// S3's not-found responses map to `.notFound`, saying what is missing.
    ///
    /// - Given: S3 answering a GetObject with `NoSuchKey`, a HeadObject with a bodiless 404, and a ListObjectsV2 with
    ///   `NoSuchBucket`
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - each is `.notFound` naming the object or bucket, with S3's status and code but not S3's message, and the
    ///      SDK's error underneath
    ///
    func testNotFoundResponses() async throws {
        let noSuchKey = try await failure(.get, S3Responses.respond(
            status: 404,
            body: S3Responses.errorXML(code: "NoSuchKey", message: "The specified key does not exist.")
        ))
        assertS3Error(noSuchKey, ExpectedS3Error(
            caseName: "notFound",
            description: "The object does not exist. S3 returned HTTP 404 NoSuchKey.",
            suggestion: "Check the path, and that the object was uploaded to this bucket.",
            statusCode: 404,
            s3ErrorCode: "NoSuchKey"
        ))
        XCTAssertTrue((noSuchKey as? S3Error)?.underlyingError is AWSS3.NoSuchKey)

        assertS3Error(try await failure(.head, S3Responses.respond(status: 404)), ExpectedS3Error(
            caseName: "notFound",
            description: "The object or its bucket does not exist. S3 returned HTTP 404 NotFound.",
            suggestion: "Check the path, and the bucket's name and region.",
            statusCode: 404,
            s3ErrorCode: "NotFound"
        ))

        assertS3Error(try await failure(.list, S3Responses.respond(
            status: 404,
            body: S3Responses.errorXML(code: "NoSuchBucket", message: "The specified bucket does not exist")
        )), ExpectedS3Error(
            caseName: "notFound",
            description: "The bucket does not exist. S3 returned HTTP 404 NoSuchBucket.",
            suggestion: "Check the bucket's name and region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in "
                + "the options.",
            statusCode: 404,
            s3ErrorCode: "NoSuchBucket"
        ))
    }

    /// S3's refusals map to `.accessDenied`, by status or by a code that rejects the credentials.
    ///
    /// - Given: S3 answering with 403 `AccessDenied`, 400 `ExpiredToken`, 400 `InvalidToken`, 400
    ///   `TokenRefreshRequired`, 403 `InvalidAccessKeyId`, 403 `SignatureDoesNotMatch`, 403 `InvalidSecurity`, 403
    ///   `RequestTimeTooSkewed`, 400 `AuthorizationHeaderMalformed` about the access key and about the credential's
    ///   form (whose message has a `REGION` placeholder), a bodiless HEAD 403 and a bodiless HEAD 401
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - each is `.accessDenied`; the rejected-credentials codes, and the unauthenticated 401, get their own texts,
    ///      and the bodiless 403 adds that, with no error code, it can also be the clock or the credentials
    ///
    func testAccessDeniedResponses() async throws {
        func rejected(_ status: Int, _ code: String) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 did not accept the request's credentials. S3 returned HTTP \(status) \(code).",
                suggestion: rejectedCredentials,
                statusCode: status,
                s3ErrorCode: code
            )
        }
        let cases: [(Call, Int, Data?, ExpectedS3Error)] = [
            (.get, 403, S3Responses.errorXML(code: "AccessDenied", message: "Access Denied"), ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 denied access. S3 returned HTTP 403 AccessDenied.",
                suggestion: accessDenied,
                statusCode: 403,
                s3ErrorCode: "AccessDenied"
            )),
            (.get, 400, S3Responses.errorXML(code: "ExpiredToken", message: "The provided token has expired."), rejected(400, "ExpiredToken")),
            (.get, 400, S3Responses.errorXML(code: "InvalidToken", message: "The token is malformed."), rejected(400, "InvalidToken")),
            (
                .get,
                400,
                S3Responses.errorXML(code: "TokenRefreshRequired", message: "The provided token must be refreshed."),
                rejected(400, "TokenRefreshRequired")
            ),
            (.get, 403, S3Responses.errorXML(code: "InvalidAccessKeyId", message: "The key does not exist."), rejected(403, "InvalidAccessKeyId")),
            (
                .get,
                403,
                S3Responses.errorXML(code: "SignatureDoesNotMatch", message: "The signature does not match."),
                rejected(403, "SignatureDoesNotMatch")
            ),
            (
                .get,
                403,
                S3Responses.errorXML(code: "InvalidSecurity", message: "The provided security credentials are not valid."),
                rejected(403, "InvalidSecurity")
            ),
            (.get, 403, S3Responses.errorXML(code: "RequestTimeTooSkewed", message: "Too large."), rejected(403, "RequestTimeTooSkewed")),
            (
                .get,
                400,
                S3Responses.errorXML(code: "AuthorizationHeaderMalformed", message: "A non-empty Access Key must be provided"),
                rejected(400, "AuthorizationHeaderMalformed")
            ),
            (
                .get,
                400,
                S3Responses.errorXML(
                    code: "AuthorizationHeaderMalformed",
                    message: "The authorization header is malformed; the Credential is mal-formed; expecting "
                        + "&quot;&lt;YOUR-AKID&gt;/YYYYMMDD/REGION/SERVICE/aws4_request&quot;."
                ),
                rejected(400, "AuthorizationHeaderMalformed")
            ),
            (.head, 403, nil, ExpectedS3Error(
                caseName: "accessDenied",
                description: "S3 denied access. S3 returned HTTP 403 with no error code.",
                suggestion: accessDenied + " S3 sent no error code (a HEAD response never has one), so this can also be a "
                    + "wrong device clock or rejected credentials.",
                statusCode: 403,
                s3ErrorCode: nil
            )),
            (.head, 401, nil, ExpectedS3Error(
                caseName: "accessDenied",
                description: "The request was not authenticated. S3 returned HTTP 401 with no error code.",
                suggestion: "Check the credentials provider, and any endpoint set in configureClient.",
                statusCode: 401,
                s3ErrorCode: nil
            ))
        ]
        for (call, status, body, expected) in cases {
            assertS3Error(try await failure(call, S3Responses.respond(status: status, body: body)), expected)
        }
    }

    /// Other S3 responses map to `.service`, saying whether to retry, set the region or restore the object.
    ///
    /// - Given: S3 answering with 500 `InternalError`, 503 `SlowDown`, 400 `RequestTimeout`, 409 `OperationAborted`, 301
    ///   `PermanentRedirect`, 400 `AuthorizationHeaderMalformed` about the region and 400
    ///   `IllegalLocationConstraintException`, each with the bucket's region, 400 `AuthorizationHeaderMalformed` whose
    ///   message doesn't say "region" but whose body names the region S3 expected, with no region header, 400
    ///   `AuthorizationQueryParametersError` about the region, about `X-Amz-Expires` and about the credential's form,
    ///   403 `InvalidObjectState`, 403 `ObjectNotInActiveTierError`, a bodiless 408, 429 and 304, a bodiless 400 with
    ///   the bucket's region, 400 `InvalidArgument`, 501 `NotImplemented` and a bodiless 412, with no retries
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - each is `.service` with the text for its code or status, naming the bucket's region where S3 gave it, in the
    ///      header or the error body; the presigned query errors that don't blame the region say S3 refused the
    ///      presigned request's parameters, the bodiless 400 points at the credentials, the clock, the region and
    ///      SSE-C, and the default text names the error code only when there is one
    ///
    func testServiceResponses() async throws {
        func expected(_ description: String, _ suggestion: String, _ status: Int, _ code: String?) -> ExpectedS3Error {
            ExpectedS3Error(caseName: "service", description: description, suggestion: suggestion, statusCode: status, s3ErrorCode: code)
        }
        let archived = "Restore the archived object, then try again."
        let checkWithCode = "The description has S3's status and error code: check the request against them before retrying."
        let presignedParameters = expected(
            "S3 refused the presigned request's parameters. S3 returned HTTP 400 AuthorizationQueryParametersError.",
            "Check any endpoint set in configureClient, and that the credentials provider returns a valid access key ID. "
                + "If both are right, this is a bug in AmplifyS3Client: report it with the underlying error, which has "
                + "S3's message.",
            400,
            "AuthorizationQueryParametersError"
        )
        let cases: [(Int, [String: String], Data?, ExpectedS3Error)] = [
            (500, [:], S3Responses.errorXML(code: "InternalError", message: "We encountered an internal error."), expected(
                "S3 could not complete the request. S3 returned HTTP 500 InternalError.", retryLater, 500, "InternalError"
            )),
            (503, [:], S3Responses.errorXML(code: "SlowDown", message: "Please reduce your request rate."), expected(
                "S3 could not complete the request. S3 returned HTTP 503 SlowDown.", retryLater, 503, "SlowDown"
            )),
            (400, [:], S3Responses.errorXML(code: "RequestTimeout", message: "Your socket connection timed out."), expected(
                "S3 could not complete the request. S3 returned HTTP 400 RequestTimeout.", retryLater, 400, "RequestTimeout"
            )),
            (409, [:], S3Responses.errorXML(code: "OperationAborted", message: "Try again."), expected(
                "S3 could not complete the request. S3 returned HTTP 409 OperationAborted.", retryLater, 409, "OperationAborted"
            )),
            (301, ["x-amz-bucket-region": "eu-west-1"], S3Responses.errorXML(code: "PermanentRedirect", message: "Use the endpoint."), expected(
                "S3 redirected the request, which the client does not follow. S3 returned HTTP 301 PermanentRedirect. The "
                    + "bucket is in eu-west-1.",
                setRegion,
                301,
                "PermanentRedirect"
            )),
            (
                400,
                ["x-amz-bucket-region": "eu-west-1"],
                S3Responses.errorXML(code: "AuthorizationHeaderMalformed", message: "The region 'us-east-1' is wrong"),
                expected(
                    "The request was signed for another region than the bucket's. S3 returned HTTP 400 "
                        + "AuthorizationHeaderMalformed. The bucket is in eu-west-1.",
                    setRegion,
                    400,
                    "AuthorizationHeaderMalformed"
                )
            ),
            (
                400,
                [:],
                S3Responses.errorXML(
                    code: "AuthorizationHeaderMalformed",
                    message: "The authorization header is malformed.",
                    region: "eu-west-1"
                ),
                expected(
                    "The request was signed for another region than the bucket's. S3 returned HTTP 400 "
                        + "AuthorizationHeaderMalformed. The bucket is in eu-west-1.",
                    setRegion,
                    400,
                    "AuthorizationHeaderMalformed"
                )
            ),
            (
                400,
                ["x-amz-bucket-region": "af-south-1"],
                S3Responses.errorXML(
                    code: "IllegalLocationConstraintException",
                    message: "The af-south-1 location constraint is incompatible for the region specific endpoint this "
                        + "request was sent to."
                ),
                expected(
                    "The request was sent to another region than the bucket's. S3 returned HTTP 400 "
                        + "IllegalLocationConstraintException. The bucket is in af-south-1.",
                    setRegion,
                    400,
                    "IllegalLocationConstraintException"
                )
            ),
            (
                400,
                [:],
                S3Responses.errorXML(
                    code: "AuthorizationQueryParametersError",
                    message: "Error parsing the X-Amz-Credential parameter; the region 'us-east-1' is wrong; expecting "
                        + "'eu-west-1'"
                ),
                expected(
                    "The request was signed for another region than the bucket's. S3 returned HTTP 400 "
                        + "AuthorizationQueryParametersError.",
                    setRegion,
                    400,
                    "AuthorizationQueryParametersError"
                )
            ),
            (
                400,
                [:],
                S3Responses.errorXML(
                    code: "AuthorizationQueryParametersError",
                    message: "X-Amz-Expires must be less than a week (in seconds) that is 604800"
                ),
                presignedParameters
            ),
            (
                400,
                [:],
                S3Responses.errorXML(
                    code: "AuthorizationQueryParametersError",
                    message: "Error parsing the X-Amz-Credential parameter; the Credential is mal-formed; expecting "
                        + "&quot;&lt;YOUR-AKID&gt;/YYYYMMDD/REGION/SERVICE/aws4_request&quot;."
                ),
                presignedParameters
            ),
            (403, [:], S3Responses.errorXML(code: "InvalidObjectState", message: "Not valid for the storage class"), expected(
                "The object is archived. S3 returned HTTP 403 InvalidObjectState.", archived, 403, "InvalidObjectState"
            )),
            (403, [:], S3Responses.errorXML(code: "ObjectNotInActiveTierError", message: "Not in the active tier"), expected(
                "The object is archived. S3 returned HTTP 403 ObjectNotInActiveTierError.", archived, 403, "ObjectNotInActiveTierError"
            )),
            (408, [:], nil, expected(
                "S3 could not complete the request. S3 returned HTTP 408 with no error code.", retryLater, 408, nil
            )),
            (429, [:], nil, expected(
                "S3 could not complete the request. S3 returned HTTP 429 with no error code.", retryLater, 429, nil
            )),
            (304, [:], nil, expected(
                "S3 reported the object as not modified. S3 returned HTTP 304 with no error code.",
                "Retry the operation without a conditional header.",
                304,
                nil
            )),
            (400, ["x-amz-bucket-region": "eu-west-1"], nil, expected(
                "S3 refused the request. S3 returned HTTP 400 with no error code. The bucket is in eu-west-1.",
                "S3 sent no error code (a HEAD response never has one); a 400 without one usually means expired or invalid "
                    + "credentials, a request signed for another region, or an object encrypted with a customer-provided key "
                    + "(SSE-C), which AmplifyS3Client can't read. Check the credentials provider, the device clock, the "
                    + "bucket's region and the object's encryption.",
                400,
                nil
            )),
            (400, [:], S3Responses.errorXML(code: "InvalidArgument", message: "Invalid Argument"), expected(
                "S3 refused the request. S3 returned HTTP 400 InvalidArgument.", checkWithCode, 400, "InvalidArgument"
            )),
            (501, [:], S3Responses.errorXML(code: "NotImplemented", message: "A header implies functionality that is not implemented."), expected(
                "S3 refused the request. S3 returned HTTP 501 NotImplemented.", checkWithCode, 501, "NotImplemented"
            )),
            (412, [:], nil, expected(
                "S3 refused the request. S3 returned HTTP 412 with no error code.",
                "The description has S3's status: check the request against it before retrying.",
                412,
                nil
            ))
        ]
        for (status, headers, body, expected) in cases {
            let call: Call = body == nil ? .head : .get
            assertS3Error(try await failure(call, S3Responses.respond(status: status, headers: headers, body: body)), expected)
        }
    }

    /// A failed precondition, which only a resumed download's `If-Match` asks for, says the object changed.
    ///
    /// - Given: a transfer's 412 with S3's `PreconditionFailed` XML, and an SDK GET that S3 answers the same way
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - both are `.service` saying the object changed while it was being downloaded, with the status and code, and
    ///      the transfer's keeps its failure underneath
    ///
    func testAFailedPreconditionSaysTheObjectChanged() async throws {
        let expected = ExpectedS3Error(
            caseName: "service",
            description: "The object changed while it was being downloaded. S3 returned HTTP 412 PreconditionFailed.",
            suggestion: "Start the download again.",
            statusCode: 412,
            s3ErrorCode: "PreconditionFailed"
        )
        let xml = S3Responses.errorXML(code: "PreconditionFailed", message: "At least one of the pre-conditions you specified did not hold")
        let transfer = TransferResponseFailure(statusCode: 412, header: { _ in nil }, body: xml)

        let mapped = S3ErrorMapper.map(transfer, action: "download the object")
        assertS3Error(mapped, expected)
        XCTAssertEqual((mapped as? S3Error)?.underlyingError as? TransferResponseFailure, transfer)
        assertS3Error(try await failure(.get, S3Responses.respond(status: 412, body: xml)), expected)
    }

    /// Failures without an S3 response map by what failed, keeping the error underneath.
    ///
    /// - Given: an engine that throws network failures in the URL, CFNetwork and POSIX domains, -1200, a broken pipe
    ///   and a protocol error among them, host-lookup failures in the URL and CFNetwork domains, a cancellation, one the
    ///   system made in the background, the server-certificate errors -1201 to -1204, the unreadable-response codes,
    ///   the file errors, a download's file errors -3000 to -3005 and the content-decoding error -3006 after them,
    ///   POSIX's `ENOSPC` and `EDQUOT` and Cocoa's out-of-space error, an App Transport Security error, the
    ///   background-session errors -995, -996 and -997, and an error of its own; and S3 answering with a body that is
    ///   not XML
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - network failures say to check the network, host-lookup failures to also check the region, the bucket name
    ///      and any endpoint, a cancellation to check a TLS certificate set in `configureClient` unless the system
    ///      made it, the certificate errors to check the device clock and any proxy, -995 and -996 are
    ///      `.configuration`, the file errors are `.localFile`, a download's file errors and a device with no storage
    ///      left are `.localFile` saying to free storage, other URL errors, -3006 among them, quote the system's text,
    ///      and none has a status or code; the body that is not XML has the SDK's decoding error underneath
    ///
    func testFailuresWithoutAResponse() async throws {
        let unreadable = ExpectedS3Error(caseName: "unknown", description: "S3's response could not be read.", suggestion: retryLater)
        let network = ExpectedS3Error(
            caseName: "unknown",
            description: "A network problem stopped the request. It may not have reached S3.",
            suggestion: checkNetwork
        )
        let host = ExpectedS3Error(
            caseName: "unknown",
            description: "S3's host could not be found.",
            suggestion: "Check the network connection, and the region, the bucket name and any endpoint set in configureClient."
        )
        let localFile = ExpectedS3Error(
            caseName: "localFile",
            description: "The file to send could not be read.",
            suggestion: "Check that the file exists, is not a folder, and that the app can read it."
        )
        let downloadFile = ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded data could not be written to the device's storage.",
            suggestion: "Check that the device has free storage, then start the download again."
        )
        let noStorage = ExpectedS3Error(
            caseName: "localFile",
            description: "The device has no free storage left.",
            suggestion: "Free some storage on the device, then start the transfer again."
        )
        func certificate(_ code: Int) -> ExpectedS3Error {
            ExpectedS3Error(
                caseName: "unknown",
                description: "The server's TLS certificate could not be trusted (NSURLErrorDomain \(code)).",
                suggestion: "Check that the device's date and time are correct, and that no proxy or filter intercepts HTTPS, "
                    + "then retry the operation."
            )
        }
        let ats = URLError(.appTransportSecurityRequiresSecureConnection)
        let decoding = URLError(.downloadDecodingFailedMidStream)
        let systemCancel = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [
            NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonInsufficientSystemResources
        ])
        let cases: [(Error, ExpectedS3Error)] = [
            (URLError(.notConnectedToInternet), network),
            (URLError(.timedOut), network),
            (URLError(.networkConnectionLost), network),
            (NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorTimedOut), network),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)), network),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE)), network),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EPROTO)), network),
            (URLError(.cannotFindHost), host),
            (URLError(.dnsLookupFailed), host),
            (NSError(domain: "kCFErrorDomainCFNetwork", code: 1), host),
            (NSError(domain: "kCFErrorDomainCFNetwork", code: 2), host),
            (NSError(domain: "kCFErrorDomainCFNetwork", code: NSURLErrorCannotFindHost), host),
            (URLError(.secureConnectionFailed), network),
            (URLError(.cancelled), ExpectedS3Error(
                caseName: "unknown",
                description: "The request was cancelled before S3 answered, as it is when the server's certificate fails "
                    + "the trust check of a TLS certificate set in configureClient.",
                suggestion: "Check any TLS certificate set in configureClient against the endpoint's, then retry the operation."
            )),
            (systemCancel, ExpectedS3Error(
                caseName: "unknown",
                description: "The system cancelled the background request before S3 answered.",
                suggestion: "Retry the transfer."
            )),
            (URLError(.serverCertificateHasBadDate), certificate(NSURLErrorServerCertificateHasBadDate)),
            (URLError(.serverCertificateUntrusted), certificate(NSURLErrorServerCertificateUntrusted)),
            (URLError(.serverCertificateHasUnknownRoot), certificate(NSURLErrorServerCertificateHasUnknownRoot)),
            (URLError(.serverCertificateNotYetValid), certificate(NSURLErrorServerCertificateNotYetValid)),
            (URLError(.badServerResponse), unreadable),
            (URLError(.cannotParseResponse), unreadable),
            (URLError(.cannotDecodeContentData), unreadable),
            (URLError(.fileDoesNotExist), localFile),
            (URLError(.noPermissionsToReadFile), localFile),
            (URLError(.fileIsDirectory), localFile),
            (URLError(.cannotCreateFile), downloadFile),
            (URLError(.cannotOpenFile), downloadFile),
            (URLError(.cannotCloseFile), downloadFile),
            (URLError(.cannotWriteToFile), downloadFile),
            (URLError(.cannotRemoveFile), downloadFile),
            (URLError(.cannotMoveFile), downloadFile),
            (decoding, ExpectedS3Error(
                caseName: "unknown",
                description: "The request to S3 failed: \(decoding.localizedDescription)",
                suggestion: "Retry the operation; the underlying error says what failed."
            )),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), noStorage),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT)), noStorage),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError), noStorage),
            (ats, ExpectedS3Error(
                caseName: "unknown",
                description: "The request to S3 failed: \(ats.localizedDescription)",
                suggestion: "Retry the operation; the underlying error says what failed."
            )),
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorBackgroundSessionRequiresSharedContainer), ExpectedS3Error(
                caseName: "configuration",
                description: "Background transfers from an app extension need a shared container, which the client does "
                    + "not set up (NSURLErrorDomain -995).",
                suggestion: "Start the transfer from the app: AmplifyS3Client does not support transfers from app extensions."
            )),
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorBackgroundSessionInUseByAnotherProcess), ExpectedS3Error(
                caseName: "configuration",
                description: "Another process is connected to this bucket's background session (NSURLErrorDomain -996).",
                suggestion: "Transfer this bucket and region from one process at a time."
            )),
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorBackgroundSessionWasDisconnected), ExpectedS3Error(
                caseName: "unknown",
                description: "The system's background transfer service disconnected (NSURLErrorDomain -997).",
                suggestion: "Retry the transfer."
            )),
            (FixtureError(), ExpectedS3Error(
                caseName: "unknown",
                description: "The client could not get the object's properties.",
                suggestion: "Retry the operation."
            ))
        ]
        for (thrown, expected) in cases {
            let error = try await failure(.head, S3Responses.fail(with: thrown))
            assertS3Error(error, expected)
            let underlying = try XCTUnwrap((error as? S3Error)?.underlyingError)
            if thrown is FixtureError {
                XCTAssertTrue(underlying is FixtureError)
            } else {
                XCTAssertEqual((underlying as NSError).domain, (thrown as NSError).domain)
                XCTAssertEqual((underlying as NSError).code, (thrown as NSError).code)
            }
        }

        let plainText = try await failure(.get, S3Responses.respond(status: 500, body: Data("Internal Server Error".utf8)))
        assertS3Error(plainText, unreadable)
        XCTAssertTrue((plainText as? S3Error)?.underlyingError is ResponseDecodingError)
    }

    /// A URL loading failure goes underneath with its domain, code and description, but without the request's URL,
    /// which names the key and the identity ID.
    ///
    /// - Given: an engine that throws an error shaped as URLSession's for a lost connection, whose failing URL, task and
    ///   underlying error hold the URL of a `fromIdentityID` path
    /// - When:
    ///    - a HeadObject through `perform` fails with it
    /// - Then:
    ///    - it is the network failure, whose error underneath has the same domain, code, description and stream error,
    ///      and an underlying error of the same domain and code; no printed form of the `S3Error` holds the key or the
    ///      identity ID, which the thrown error's did
    ///
    func testAURLErrorGoesUnderneathWithoutTheRequestsURL() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let address = "https://my-app-bucket.s3.us-east-1.amazonaws.com/private/us-east-1%3A1b2c3d4e-0000/tax-2025.pdf"
        let url = try XCTUnwrap(URL(string: address))
        let task = session.dataTask(with: url)
        let stream: [String: Any] = ["_kCFStreamErrorCodeKey": 57, "_kCFStreamErrorDomainKey": 1]
        let cause = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: NSURLErrorNetworkConnectionLost,
            userInfo: stream.merging([NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: address]) { $1 }
        )
        let thrown = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: stream.merging([
            NSLocalizedDescriptionKey: "The network connection was lost.",
            NSUnderlyingErrorKey: cause,
            NSURLErrorFailingURLErrorKey: url,
            NSURLErrorFailingURLStringErrorKey: address,
            "_NSURLErrorFailingURLSessionTaskErrorKey": task,
            "_NSURLErrorRelatedURLSessionTaskErrorKey": [task]
        ]) { $1 })
        XCTAssertTrue("\(thrown)".contains("tax-2025.pdf"))

        let error = try await failure(.head, S3Responses.fail(with: thrown))

        assertS3Error(error, ExpectedS3Error(
            caseName: "unknown",
            description: "A network problem stopped the request. It may not have reached S3.",
            suggestion: checkNetwork
        ))
        let kept = try XCTUnwrap((error as? S3Error)?.underlyingError) as NSError
        XCTAssertEqual(kept.domain, NSURLErrorDomain)
        XCTAssertEqual(kept.code, NSURLErrorNetworkConnectionLost)
        XCTAssertEqual(kept.localizedDescription, "The network connection was lost.")
        XCTAssertEqual(kept.userInfo["_kCFStreamErrorCodeKey"] as? Int, 57)
        let keptCause = try XCTUnwrap(kept.userInfo[NSUnderlyingErrorKey] as? NSError)
        XCTAssertEqual(keptCause.domain, "kCFErrorDomainCFNetwork")
        XCTAssertEqual(keptCause.code, NSURLErrorNetworkConnectionLost)
        for text in ["\(error)", String(reflecting: error), "\(kept)", String(reflecting: kept)] {
            for secret in ["tax-2025.pdf", "1b2c3d4e-0000"] {
                XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
            }
        }
    }

    /// Every failure of the credentials provider maps to `.credentials`, and no request is sent.
    ///
    /// - Given: providers that throw a `CredentialsError`, an error of their own, and a `URLError`
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - the `CredentialsError` keeps its texts, the others get the generic `.credentials` with their error
    ///      underneath, and the engine sends nothing
    ///
    func testCredentialsProviderFailures() async throws {
        let expired = CredentialsError.sessionExpired("The session expired.", "Sign in again.")
        let generic = ExpectedS3Error(
            caseName: "credentials",
            description: "The credentials provider could not provide credentials.",
            suggestion: providerFailed
        )
        let cases: [(Error, ExpectedS3Error)] = [
            (expired, ExpectedS3Error(caseName: "credentials", description: "The session expired.", suggestion: "Sign in again.")),
            (FixtureError(), generic),
            (URLError(.notConnectedToInternet), generic)
        ]
        for (thrown, expected) in cases {
            let (error, engine) = try await failureAndEngine(.head, provider: FailingCredentialsProvider(error: thrown))
            assertS3Error(error, expected)
            let underlying = (error as? S3Error)?.underlyingError
            XCTAssertEqual(underlying.map { String(describing: type(of: $0)) }, String(describing: type(of: thrown)))
            XCTAssertTrue(engine.requests.isEmpty)
        }
    }

    /// A credentials resolver set in `configureClient` fails as the client's own provider does: as `.credentials`,
    /// never as S3's answer, and before anything is sent.
    ///
    /// - Given: resolvers set in `configureClient`, with no retries, that throw a Cognito-style HTTP 400
    ///   `NotAuthorizedException`, an STS-style HTTP 403 `AccessDenied`, an error of their own, and a `URLError`
    /// - When:
    ///    - each client sends a HeadObject through `perform`
    /// - Then:
    ///    - each is the generic `.credentials`, with no status or code and the resolver's error underneath, and the
    ///      engine sends nothing
    ///
    func testAResolverSetInConfigureClientFailsAsCredentials() async throws {
        let noRetries = try XCTUnwrap(AmplifyS3ClientOptions.noRetries.configureClient)
        let errors: [Error] = [
            ResolverServiceError(status: 400, typeName: "NotAuthorizedException"),
            ResolverServiceError(status: 403, typeName: "AccessDenied"),
            FixtureError(),
            URLError(.notConnectedToInternet)
        ]
        for thrown in errors {
            let options = AmplifyS3ClientOptions(configureClient: { configuration in
                noRetries(&configuration)
                configuration.awsCredentialIdentityResolver = FoundationToSDKCredentialsAdapter(
                    provider: FailingCredentialsProvider(error: thrown)
                )
            })
            let (error, engine) = try await failureAndEngine(.head, options: options)
            assertS3Error(error, ExpectedS3Error(
                caseName: "credentials",
                description: "The credentials provider could not provide credentials.",
                suggestion: providerFailed
            ))
            let underlying = (error as? S3Error)?.underlyingError
            XCTAssertEqual(underlying.map { String(describing: type(of: $0)) }, String(describing: type(of: thrown)))
            XCTAssertEqual((underlying as? ResolverServiceError)?.typeName, (thrown as? ResolverServiceError)?.typeName)
            XCTAssertTrue(engine.requests.isEmpty)
        }
    }

    /// Credentials with an empty key fail as the credentials' fault, not as a call to retry: the SDK's signer refuses
    /// them before anything is sent.
    ///
    /// - Given: providers that return an empty access key ID, and an empty secret access key
    /// - When:
    ///    - each client sends a HeadObject through `perform`
    /// - Then:
    ///    - each is `.credentials` naming the empty key, with a `CredentialsError` underneath, and nothing is sent
    ///
    func testCredentialsWithAnEmptyKeyAreACredentialsFailure() async throws {
        let cases: [(KeyCredentials, String)] = [
            (KeyCredentials(accessKeyId: "", secretAccessKey: "secret"), "access key ID"),
            (KeyCredentials(accessKeyId: "AKIDEXAMPLE", secretAccessKey: ""), "secret access key")
        ]
        for (credentials, key) in cases {
            let (error, engine) = try await failureAndEngine(.head, provider: KeyCredentialsProvider(credentials: credentials))
            assertS3Error(error, ExpectedS3Error(
                caseName: "credentials",
                description: "The credentials provider returned an empty \(key).",
                suggestion: "Check the credentials provider passed to AmplifyS3Client, or the resolver set in configureClient; "
                    + "it must return an access key ID and a secret access key."
            ))
            guard case .notConfigured? = (error as? S3Error)?.underlyingError as? CredentialsError else {
                return XCTFail("No CredentialsError underneath: \(error)")
            }
            XCTAssertTrue(engine.requests.isEmpty)
        }
    }

    /// Each call to a directory bucket resolves the credentials in its own task, so each sees the provider's failure.
    ///
    /// - Given: a directory bucket, and a provider that holds its answer until the test lets it go and then fails, with
    ///   no retries
    /// - When:
    ///    - a second HeadObject starts while the first waits for the provider, and then the provider answers
    /// - Then:
    ///    - both calls reach the provider, both are the generic `.credentials` with its error underneath, and nothing is
    ///      sent
    ///
    func testEachCallToADirectoryBucketResolvesItsOwnCredentials() async throws {
        let gate = Gate()
        let provider = ScriptedCredentialsProvider([FixtureError(), FixtureError()], gate: gate)
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine), credentialsProvider: provider)
        let headObject = {
            Task {
                try await client.core.perform("get the object's properties") {
                    try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket--use1-az4--x-s3", key: "a.txt"))
                }
            }
        }
        let first = headObject()
        let firstResolving = await waitUntil { provider.calls == 1 }
        XCTAssertTrue(firstResolving)
        let second = headObject()
        let secondResolving = await waitUntil { provider.calls == 2 }
        XCTAssertTrue(secondResolving)
        await gate.open()

        for task in [first, second] {
            do {
                _ = try await task.value
                XCTFail("Expected an error")
            } catch {
                assertS3Error(error, ExpectedS3Error(
                    caseName: "credentials",
                    description: "The credentials provider could not provide credentials.",
                    suggestion: providerFailed
                ))
                XCTAssertTrue((error as? S3Error)?.underlyingError is FixtureError)
            }
        }
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// The SDK still retries a provider's lost connection, and a later success clears the earlier failure.
    ///
    /// - Given: a provider that fails with a lost connection on every call, and one that fails once and then succeeds
    ///   while S3 answers 403
    /// - When:
    ///    - each call fails, with the SDK's retries on
    /// - Then:
    ///    - the first provider is called three times and the call is `.credentials`; the second is called twice and
    ///      the call is `.accessDenied`, S3's answer
    ///
    func testProviderRetriesAreKeptAndASuccessClearsTheFailure() async throws {
        let lost = URLError(.networkConnectionLost)
        let alwaysLost = ScriptedCredentialsProvider([lost, lost, lost, lost])
        let first = try await failureAndEngine(.head, provider: alwaysLost, options: AmplifyS3ClientOptions()).error
        XCTAssertEqual((first as? S3Error)?.caseName, "credentials")
        XCTAssertEqual(alwaysLost.calls, 3)

        let lostOnce = ScriptedCredentialsProvider([lost])
        let second = try await failureAndEngine(
            .head,
            respond: S3Responses.respond(status: 403),
            provider: lostOnce,
            options: AmplifyS3ClientOptions()
        ).error
        XCTAssertEqual((second as? S3Error)?.caseName, "accessDenied")
        XCTAssertEqual(lostOnce.calls, 2)
    }

    /// The public `s3Client` sees the provider's own error, unmapped and unwrapped.
    ///
    /// - Given: a provider that throws an error of its own
    /// - When:
    ///    - `s3Client` sends a HeadObject directly
    /// - Then:
    ///    - it throws the provider's error itself
    ///
    func testTheEscapeHatchSeesTheProvidersOwnError() async throws {
        let client = try AmplifyS3Client.test(
            options: .noRetries,
            dependencies: .test(engine: CapturingHTTPClient()),
            credentialsProvider: FailingCredentialsProvider(error: FixtureError())
        )
        do {
            _ = try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is FixtureError, "\(error)")
        }
    }

    /// Endpoint rules that refuse the request map to `.configuration`.
    ///
    /// - Given: the accelerated client asked for a bucket whose name contains a dot, and one configured for FIPS
    /// - When:
    ///    - each call fails
    /// - Then:
    ///    - each is `.configuration` with the rules' message and a suggestion for that rule, and nothing is sent
    ///
    func testEndpointErrorsAreConfigurationErrors() async throws {
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(options: .noRetries, dependencies: .test(engine: engine))
        let accelerated = client.core.context.clients.client(for: ServiceClientCache.Key(region: "us-east-1", accelerate: true))
        do {
            _ = try await client.core.perform("get the object's properties") {
                try await accelerated.headObject(input: HeadObjectInput(bucket: "my.dotted.bucket", key: "a.txt"))
            }
            XCTFail("Expected an error")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "configuration",
                description: "No S3 endpoint fits this request: Path-style addressing cannot be used with S3 Accelerate.",
                suggestion: "Turn off useAccelerateEndpoint for this bucket: S3 Transfer Acceleration cannot be used with "
                    + "path-style addressing or a bucket name that contains a dot."
            ))
        }

        let fips = try AmplifyS3Client.test(
            options: AmplifyS3ClientOptions(configureClient: { $0.useFIPS = true }),
            dependencies: .test(engine: engine)
        )
        let acceleratedFIPS = fips.core.context.clients.client(for: ServiceClientCache.Key(region: "us-east-1", accelerate: true))
        do {
            _ = try await fips.core.perform("get the object's properties") {
                try await acceleratedFIPS.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
            }
            XCTFail("Expected an error")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "configuration",
                description: "No S3 endpoint fits this request: Accelerate cannot be used with FIPS.",
                suggestion: "Turn off useAccelerateEndpoint, or FIPS in configureClient: S3 Transfer Acceleration has no "
                    + "FIPS endpoint."
            ))
        }
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// A region that isn't a valid host label is a configuration error whatever the bucket: the endpoint rules refuse it
    /// for a bucket the SDK addresses virtual-hosted, and the SDK's own check for one it addresses path-style.
    ///
    /// - Given: a client for the region "eu-west-1-", which passes the client's own region check
    /// - When:
    ///    - it sends a HeadObject through `perform` for "my-app-bucket", and for "my.dotted.bucket", which the SDK
    ///      addresses path-style
    /// - Then:
    ///    - both are `.configuration` with the invalid-region text, the first with the rules' `EndpointError` underneath
    ///      and the second with the SDK's `ClientError`, and nothing is sent
    ///
    func testAnInvalidRegionIsAConfigurationErrorWhateverTheBucket() async throws {
        let engine = CapturingHTTPClient()
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-west-1-", bucket: "my-app-bucket"),
            options: .noRetries,
            dependencies: .test(engine: engine)
        )
        var underlying: [Error] = []
        for bucket in ["my-app-bucket", "my.dotted.bucket"] {
            do {
                _ = try await client.core.perform("get the object's properties") {
                    try await client.s3Client.headObject(input: HeadObjectInput(bucket: bucket, key: "a.txt"))
                }
                XCTFail("Expected an error for \(bucket)")
            } catch {
                assertS3Error(error, ExpectedS3Error(
                    caseName: "configuration",
                    description: "No S3 endpoint fits this request: Invalid region: region was not a valid DNS name.",
                    suggestion: checkEndpoint
                ))
                underlying.append(try XCTUnwrap((error as? S3Error)?.underlyingError))
            }
        }
        XCTAssertTrue(underlying.first is EndpointError, "\(underlying)")
        XCTAssertTrue(underlying.last is ClientError, "\(underlying)")
        XCTAssertTrue(engine.requests.isEmpty)
    }

    /// The mapper passes `S3Error` and `CancellationError` through, and maps errors the wire tests cannot produce.
    ///
    /// - Given: an `S3Error`, a `CancellationError`, a bare `CredentialsError`, and `EndpointError`s of every case: the
    ///   invalid-region rule's, messages the mapper does not recognize, and two with a missing or an empty message
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - the first two come back as they are, the `CredentialsError` is `.credentials`, and the endpoint errors are
    ///      `.configuration`, with the fixed invalid-region text or else the generic one; each stays underneath
    ///
    func testTheMapperPassesThroughAndMapsDirectErrors() {
        let validation = S3Error.validation("The path is empty.", "Pass a path.")
        guard case .validation("The path is empty.", "Pass a path.", nil) = S3ErrorMapper.map(validation, action: "list") as? S3Error else {
            return XCTFail("The S3Error did not pass through")
        }
        XCTAssertTrue(S3ErrorMapper.map(CancellationError(), action: "list the objects") is CancellationError)
        assertS3Error(
            S3ErrorMapper.map(CredentialsError.notSignedIn("Not signed in.", "Sign in."), action: "list the objects"),
            ExpectedS3Error(caseName: "credentials", description: "Not signed in.", suggestion: "Sign in.")
        )
        let endpointErrors: [(EndpointError, String)] = [
            (
                .unresolved("Invalid region: region was not a valid DNS name."),
                "No S3 endpoint fits this request: Invalid region: region was not a valid DNS name."
            ),
            (.authScheme("Unknown auth scheme: sigv5."), "No S3 endpoint fits this request."),
            (.hostnameIsNil("No host"), "No S3 endpoint fits this request."),
            (.partitionsEmpty("No partitions"), "No S3 endpoint fits this request."),
            (.unresolved(nil), "No S3 endpoint fits this request."),
            (.authScheme(""), "No S3 endpoint fits this request.")
        ]
        for (endpointError, description) in endpointErrors {
            let error = S3ErrorMapper.map(endpointError, action: "list the objects")
            assertS3Error(error, ExpectedS3Error(caseName: "configuration", description: description, suggestion: checkEndpoint))
            XCTAssertTrue((error as? S3Error)?.underlyingError is EndpointError)
        }
    }

    /// The SDK's and the endpoint rules' messages stay out of descriptions: they can hold the key, the identity ID or
    /// the bucket's ARN.
    ///
    /// - Given: the SDK's `ClientError`s with messages, among them an `invalid url` whose path is a `fromIdentityID`
    ///   key, and an endpoint rule's message naming an access point ARN with its account ID
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - the `ClientError`s are `.unknown` and the endpoint error `.configuration`, each with the generic text; no
    ///      description holds the key, the identity ID or the account ID, and each error underneath keeps its message
    ///
    func testSDKAndEndpointMessagesStayOutOfDescriptions() {
        func message(_ error: Error?) -> String? {
            switch error as? ClientError {
            case .serializationFailed(let text)?, .dataNotFound(let text)?, .unknownError(let text)?, .authError(let text)?,
                 .invalidValue(let text)?:
                text
            case nil:
                nil
            }
        }
        let privateValues = ["photo.jpg", "us-east-1:1b2c3d4e-0000", "123456789012"]
        let clientErrors: [ClientError] = [
            .unknownError("invalid url https://my-app-bucket.s3.us-east-1.amazonaws.com/private/us-east-1:1b2c3d4e-0000/photo.jpg"),
            .serializationFailed("The body for private/us-east-1:1b2c3d4e-0000/photo.jpg could not be written."),
            .dataNotFound("No data for photo.jpg."),
            .authError("No identity for us-east-1:1b2c3d4e-0000."),
            .invalidValue("The checksum of photo.jpg is not valid.")
        ]
        for clientError in clientErrors {
            let error = S3ErrorMapper.map(clientError, action: "list the objects")
            assertS3Error(error, ExpectedS3Error(
                caseName: "unknown",
                description: "The client could not list the objects.",
                suggestion: "Retry the operation."
            ))
            let description = (error as? S3Error)?.errorDescription ?? ""
            XCTAssertFalse(privateValues.contains { description.contains($0) }, description)
            XCTAssertEqual(message((error as? S3Error)?.underlyingError), message(clientError))
        }

        let arn = "Invalid ARN: `arn:aws:s3:us-west-2:123456789012:accesspoint/photos` was not a valid ARN"
        let endpoint = S3ErrorMapper.map(EndpointError.unresolved(arn), action: "list the objects")
        assertS3Error(endpoint, ExpectedS3Error(
            caseName: "configuration",
            description: "No S3 endpoint fits this request.",
            suggestion: checkEndpoint
        ))
        let description = (endpoint as? S3Error)?.errorDescription ?? ""
        XCTAssertFalse(privateValues.contains { description.contains($0) }, description)
        guard case .unresolved(let text?)? = (endpoint as? S3Error)?.underlyingError as? EndpointError else {
            return XCTFail("The endpoint error is not underneath")
        }
        XCTAssertEqual(text, arn)
    }

    // MARK: - Helpers

    private func failure(
        _ call: Call,
        _ respond: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) async throws -> Error {
        try await failureAndEngine(call, respond: respond).error
    }

    private func failureAndEngine(
        _ call: Call,
        respond: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse = S3Responses.respond(status: 200),
        provider: any AWSCredentialsProvider = TestCredentialsProvider(),
        options: AmplifyS3ClientOptions = .noRetries
    ) async throws -> (error: Error, engine: CapturingHTTPClient) {
        let engine = CapturingHTTPClient(respond: respond)
        let client = try AmplifyS3Client.test(options: options, dependencies: .test(engine: engine), credentialsProvider: provider)
        do {
            switch call {
            case .head:
                _ = try await client.core.perform("get the object's properties") {
                    try await client.s3Client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
                }
            case .get:
                _ = try await client.core.perform("download the object") {
                    try await client.s3Client.getObject(input: GetObjectInput(bucket: "my-app-bucket", key: "a.txt"))
                }
            case .list:
                _ = try await client.core.perform("list the objects") {
                    try await client.s3Client.listObjectsV2(input: ListObjectsV2Input(bucket: "my-app-bucket", prefix: "a/"))
                }
            }
        } catch {
            return (error, engine)
        }
        XCTFail("Expected the call to fail")
        throw FixtureError()
    }
}

/// Credentials with the given keys, which may be empty.
private struct KeyCredentials: AWSCredentials {
    let accessKeyId: String
    let secretAccessKey: String
}

/// Resolves `credentials`.
private struct KeyCredentialsProvider: AWSCredentialsProvider {
    let credentials: KeyCredentials

    func resolve() async throws -> AWSCredentials {
        credentials
    }
}

/// An error that a credentials resolver's own service call throws, such as Cognito's or STS's: an HTTP status and a
/// code, as an S3 error response has.
private struct ResolverServiceError: Error, HTTPError, ServiceError {
    var httpResponse: HTTPResponse
    var typeName: String?
    var message: String?

    init(status: Int, typeName: String) {
        self.httpResponse = HTTPResponse(body: .noStream, statusCode: HTTPStatusCode(rawValue: status) ?? .internalServerError)
        self.typeName = typeName
        self.message = "The resolver's service refused the request."
    }
}
