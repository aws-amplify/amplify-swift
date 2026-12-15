//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferResponseFailureTests: XCTestCase {

    private let url = URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt")!

    /// S3's error XML is read for its code, message and request ID; the headers give the rest.
    ///
    /// - Given: a 403 response with S3's error XML, whose message has entities and non-ASCII text, a request ID header
    ///   and a bucket region header
    /// - When:
    ///    - a failure is built from it
    /// - Then:
    ///    - it has the status, the body's code, fully decoded message and request ID, and the header's region
    ///
    func testReadsTheErrorBodyAndHeaders() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 403,
            httpVersion: nil,
            headerFields: ["X-Amz-Request-Id": "HEADER1", "x-amz-bucket-region": "eu-west-1"]
        ))
        let failure = TransferResponseFailure(
            response: response,
            body: S3Responses.errorXML(
                code: "AccessDenied",
                message: "expecting &quot;&lt;YOUR-AKID&gt;/YYYYMMDD/REGION/SERVICE/aws4_request&quot; für ä",
                requestId: "BODY1"
            )
        )
        XCTAssertEqual(failure, TransferResponseFailure(
            statusCode: 403,
            s3ErrorCode: "AccessDenied",
            message: "expecting \"<YOUR-AKID>/YYYYMMDD/REGION/SERVICE/aws4_request\" für ä",
            requestId: "BODY1",
            bucketRegion: "eu-west-1"
        ))
    }

    /// The body's `Region`, the region S3 expected the signature for, is read apart from the region header.
    ///
    /// - Given: a 400 response with S3's error XML naming the region it expected, and no region header
    /// - When:
    ///    - a failure is built from it
    /// - Then:
    ///    - its expected region is the body's, and it has no bucket region
    ///
    func testReadsTheRegionS3Expected() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: [:]))
        let failure = TransferResponseFailure(
            response: response,
            body: S3Responses.errorXML(
                code: "AuthorizationHeaderMalformed",
                message: "The authorization header is malformed.",
                region: "ap-southeast-2"
            )
        )
        XCTAssertEqual(failure.expectedRegion, "ap-southeast-2")
        XCTAssertNil(failure.bucketRegion)
        XCTAssertEqual(failure, TransferResponseFailure(
            statusCode: 400,
            s3ErrorCode: "AuthorizationHeaderMalformed",
            message: "The authorization header is malformed.",
            requestId: "REQUEST1",
            expectedRegion: "ap-southeast-2"
        ))
    }

    /// The reader keeps the text of a CDATA section, alone or between plain text, which an endpoint set in
    /// `configureClient` may send S3's message in: `XMLParser` passes it to `parser(_:foundCharacters:)`.
    ///
    /// - Given: an error body whose `Code` and `Message` are CDATA sections, the message about the region, and one whose
    ///   `Message` mixes plain text and a CDATA section
    /// - When:
    ///    - each is read, and the first mapped
    /// - Then:
    ///    - the code and messages are the whole text, and the first is a region error, as with plain text
    ///
    func testCDATAInTheErrorBodyIsRead() throws {
        let cdata = Data("""
        <Error><Code><![CDATA[AuthorizationHeaderMalformed]]></Code>\
        <Message><![CDATA[The authorization header is malformed; the region 'us-east-1' is wrong]]></Message>\
        <RequestId>REQUEST1</RequestId></Error>
        """.utf8)
        let body = try XCTUnwrap(S3ErrorBody(xml: cdata))
        XCTAssertEqual(body.code, "AuthorizationHeaderMalformed")
        XCTAssertEqual(body.message, "The authorization header is malformed; the region 'us-east-1' is wrong")
        let failure = TransferResponseFailure(statusCode: 400, header: { _ in nil }, body: cdata)
        XCTAssertEqual(
            (S3ErrorMapper.map(failure, action: "x") as? S3Error)?.errorDescription,
            "The request was signed for another region than the bucket's. S3 returned HTTP 400 AuthorizationHeaderMalformed."
        )

        let mixed = Data("<Error><Code>AccessDenied</Code><Message>Access <![CDATA[<Denied>]]> here</Message></Error>".utf8)
        XCTAssertEqual(try XCTUnwrap(S3ErrorBody(xml: mixed)).message, "Access <Denied> here")
    }

    /// A body that is not S3's error XML gives no code, and the request ID comes from the header.
    ///
    /// - Given: a 502 response whose body is HTML, one with no body, one with XML whose root is not `<Error>`, and one
    ///   with malformed XML, each with a request ID header
    /// - When:
    ///    - failures are built from them
    /// - Then:
    ///    - each has only the status and the header's request ID
    ///
    func testABodyThatIsNotS3ErrorXMLGivesNoCode() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 502,
            httpVersion: nil,
            headerFields: ["x-amz-request-id": "HEADER1"]
        ))
        let bodies: [Data?] = [
            Data("<html><body>Bad Gateway</body></html>".utf8),
            nil,
            Data("<ListBucketResult><Code>NoSuchKey</Code></ListBucketResult>".utf8),
            Data("<Error><Code>NoSuchKey</Code>".utf8)
        ]
        for body in bodies {
            XCTAssertEqual(
                TransferResponseFailure(response: response, body: body),
                TransferResponseFailure(statusCode: 502, requestId: "HEADER1")
            )
        }
    }

    /// Headers are read whatever their case.
    ///
    /// - Given: a 301 response with no body, whose request ID and region headers are in upper case
    /// - When:
    ///    - a failure is built from it
    /// - Then:
    ///    - it has both headers' values
    ///
    func testHeadersAreReadWhateverTheirCase() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 301,
            httpVersion: nil,
            headerFields: ["X-AMZ-REQUEST-ID": "HEADER1", "X-AMZ-BUCKET-REGION": "eu-west-1"]
        ))
        XCTAssertEqual(
            TransferResponseFailure(response: response, body: nil),
            TransferResponseFailure(statusCode: 301, requestId: "HEADER1", bucketRegion: "eu-west-1")
        )
    }

    /// The reader neither expands entities nor parses a body far larger than an error.
    ///
    /// - Given: an error body whose message is an internal entity, and a well-formed error body padded past 64 KiB
    /// - When:
    ///    - each is read
    /// - Then:
    ///    - no entity text reaches the fields, and the large body gives no code
    ///
    func testTheReaderIgnoresEntitiesAndLargeBodies() throws {
        let entity = Data("""
        <?xml version="1.0"?>
        <!DOCTYPE Error [<!ENTITY leak "EXPANDED">]>
        <Error><Code>AccessDenied</Code><Message>&leak;</Message></Error>
        """.utf8)
        let body = try XCTUnwrap(S3ErrorBody(xml: entity))
        XCTAssertEqual(body.code, "AccessDenied")
        XCTAssertNil(body.message)

        let padding = String(repeating: " ", count: S3ErrorBody.maximumSize)
        let large = Data("<Error><Code>AccessDenied</Code><Message>Denied\(padding)</Message></Error>".utf8)
        XCTAssertNil(S3ErrorBody(xml: large))
    }

    /// A presigned URL that S3 refuses as expired names the device clock, by which the client signs its URLs, not the
    /// IAM and bucket policies.
    ///
    /// - Given: transfer failures with S3's 403 `AccessDenied` "Request has expired", alone and with more text after
    ///   it, and with 403 `AccessDenied` "Access Denied"
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - the expired ones are `.accessDenied` saying the presigned URL had expired and to check the device's date and
    ///      time, with status 403, the code and the failure underneath; the other says S3 denied access, as before
    ///
    func testAnExpiredPresignedURLNamesTheDeviceClock() {
        let expired = ExpectedS3Error(
            caseName: "accessDenied",
            description: "The presigned URL had expired when S3 got the request. S3 returned HTTP 403 AccessDenied.",
            suggestion: "Check that the device's date and time are correct: the client signs its URLs by the device's clock. "
                + "Then retry the operation.",
            statusCode: 403,
            s3ErrorCode: "AccessDenied"
        )
        for message in ["Request has expired", "Request has expired since 12:00"] {
            let failure = TransferResponseFailure(
                statusCode: 403,
                header: { _ in nil },
                body: S3Responses.errorXML(code: "AccessDenied", message: message)
            )
            let error = S3ErrorMapper.map(failure, action: "download the file")
            assertS3Error(error, expired)
            XCTAssertEqual((error as? S3Error)?.underlyingError as? TransferResponseFailure, failure)
        }
        let denied = TransferResponseFailure(
            statusCode: 403,
            header: { _ in nil },
            body: S3Responses.errorXML(code: "AccessDenied", message: "Access Denied")
        )
        XCTAssertEqual(
            (S3ErrorMapper.map(denied, action: "download the file") as? S3Error)?.errorDescription,
            "S3 denied access. S3 returned HTTP 403 AccessDenied."
        )
    }

    /// Transfer failures map like the SDK's for S3's XML and bodiless responses, by code first and then by status.
    ///
    /// - Given: responses with HTTP 301, 307, 401, 403, 404, 409 and 503, each with S3's error XML and without a body,
    ///   and 400 `ExpiredToken`, 404 `NoSuchUpload`, 400 `AuthorizationHeaderMalformed` about the credential's form
    ///   with the bucket's region header, a body with 400 `AuthorizationQueryParametersError` about `X-Amz-Expires`, a
    ///   body with 400 `AuthorizationHeaderMalformed` about the region, a 301 with the bucket's region, and 400
    ///   `InvalidRequest` about Transfer Acceleration and about something else
    /// - When:
    ///    - each is read and mapped
    /// - Then:
    ///    - each is the expected case, with its status and code, and the code rules give their own texts; neither the
    ///      header nor the `REGION` placeholder in S3's message makes the malformed header a region error, the
    ///      `X-Amz-Expires` error is `.service` about the presigned request's parameters, with the failure underneath,
    ///      the body's region message is a region error, the 301 names the bucket's region, and only the acceleration
    ///      `InvalidRequest` names acceleration
    ///
    func testTransferFailuresMapByCodeThenStatus() {
        let cases: [(Int, String, String)] = [
            (301, "PermanentRedirect", "service"), (307, "TemporaryRedirect", "service"),
            (401, "Unauthorized", "accessDenied"), (403, "AccessDenied", "accessDenied"),
            (404, "NoSuchKey", "notFound"), (409, "OperationAborted", "service"), (503, "SlowDown", "service")
        ]
        for (status, code, caseName) in cases {
            for body in [S3Responses.errorXML(code: code, message: "It happened."), nil] {
                let failure = TransferResponseFailure(statusCode: status, header: { _ in nil }, body: body)
                let error = S3ErrorMapper.map(failure, action: "upload the file") as? S3Error
                XCTAssertEqual(error?.caseName, caseName, "\(status) \(body == nil ? "no body" : code)")
                XCTAssertEqual(error?.statusCode, status)
                XCTAssertEqual(error?.s3ErrorCode, body == nil ? nil : code)
                XCTAssertEqual(error?.underlyingError as? TransferResponseFailure, failure)
            }
        }
        let expired = S3ErrorMapper.map(TransferResponseFailure(statusCode: 400, s3ErrorCode: "ExpiredToken"), action: "x") as? S3Error
        XCTAssertEqual(expired?.errorDescription, "S3 did not accept the request's credentials. S3 returned HTTP 400 ExpiredToken.")
        let upload = S3ErrorMapper.map(TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload"), action: "x") as? S3Error
        XCTAssertEqual(upload?.errorDescription, "The multipart upload no longer exists. S3 returned HTTP 404 NoSuchUpload.")
        XCTAssertEqual(upload?.recoverySuggestion, "Start the upload again.")
        let malformed = TransferResponseFailure(
            statusCode: 400,
            s3ErrorCode: "AuthorizationHeaderMalformed",
            message: "The authorization header is malformed; the Credential is mal-formed; expecting "
                + "\"<YOUR-AKID>/YYYYMMDD/REGION/SERVICE/aws4_request\".",
            bucketRegion: "eu-west-1"
        )
        let credential = S3ErrorMapper.map(malformed, action: "x") as? S3Error
        XCTAssertEqual(credential?.caseName, "accessDenied")
        XCTAssertEqual(
            credential?.errorDescription,
            "S3 did not accept the request's credentials. S3 returned HTTP 400 AuthorizationHeaderMalformed."
        )
        let expires = TransferResponseFailure(
            statusCode: 400,
            header: { _ in nil },
            body: S3Responses.errorXML(code: "AuthorizationQueryParametersError", message: "X-Amz-Expires must be non-negative")
        )
        let parameters = S3ErrorMapper.map(expires, action: "x")
        assertS3Error(parameters, ExpectedS3Error(
            caseName: "service",
            description: "S3 refused the presigned request's parameters. S3 returned HTTP 400 AuthorizationQueryParametersError.",
            suggestion: "Check any endpoint set in configureClient, and that the credentials provider returns a valid access "
                + "key ID. If both are right, this is a bug in AmplifyS3Client: report it with the underlying error, which "
                + "has S3's message.",
            statusCode: 400,
            s3ErrorCode: "AuthorizationQueryParametersError"
        ))
        XCTAssertEqual((parameters as? S3Error)?.underlyingError as? TransferResponseFailure, expires)
        let bodiless = S3ErrorMapper.map(TransferResponseFailure(statusCode: 404), action: "download the file") as? S3Error
        XCTAssertEqual(bodiless?.errorDescription, "The object or its bucket does not exist. S3 returned HTTP 404 with no error code.")

        let setRegion = "Set the bucket's region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in the options."
        let region = TransferResponseFailure(
            statusCode: 400,
            header: { _ in nil },
            body: S3Responses.errorXML(
                code: "AuthorizationHeaderMalformed",
                message: "The authorization header is malformed; the region 'us-east-1' is wrong; expecting 'eu-west-1'"
            )
        )
        assertS3Error(S3ErrorMapper.map(region, action: "x"), ExpectedS3Error(
            caseName: "service",
            description: "The request was signed for another region than the bucket's. S3 returned HTTP 400 "
                + "AuthorizationHeaderMalformed.",
            suggestion: setRegion,
            statusCode: 400,
            s3ErrorCode: "AuthorizationHeaderMalformed"
        ))
        let redirect = TransferResponseFailure(statusCode: 301, s3ErrorCode: "PermanentRedirect", bucketRegion: "eu-west-1")
        assertS3Error(S3ErrorMapper.map(redirect, action: "x"), ExpectedS3Error(
            caseName: "service",
            description: "S3 redirected the request, which the client does not follow. S3 returned HTTP 301 "
                + "PermanentRedirect. The bucket is in eu-west-1.",
            suggestion: setRegion,
            statusCode: 301,
            s3ErrorCode: "PermanentRedirect"
        ))
        let acceleration = TransferResponseFailure(
            statusCode: 400,
            s3ErrorCode: "InvalidRequest",
            message: "S3 Transfer Acceleration is not configured on this bucket"
        )
        assertS3Error(S3ErrorMapper.map(acceleration, action: "x"), ExpectedS3Error(
            caseName: "service",
            description: "S3 Transfer Acceleration is not on for this bucket. S3 returned HTTP 400 InvalidRequest.",
            suggestion: "Turn on Transfer Acceleration for the bucket, or turn off useAccelerateEndpoint.",
            statusCode: 400,
            s3ErrorCode: "InvalidRequest"
        ))
        let invalid = TransferResponseFailure(statusCode: 400, s3ErrorCode: "InvalidRequest", message: "Missing required header")
        assertS3Error(S3ErrorMapper.map(invalid, action: "x"), ExpectedS3Error(
            caseName: "service",
            description: "S3 refused the request. S3 returned HTTP 400 InvalidRequest.",
            suggestion: "The description has S3's status and error code: check the request against them before retrying.",
            statusCode: 400,
            s3ErrorCode: "InvalidRequest"
        ))
    }

    /// A signature error whose body names the region S3 expected is a wrong region, whatever S3's message says.
    ///
    /// - Given: 400 `AuthorizationHeaderMalformed` and 400 `AuthorizationQueryParametersError`, each with a message that
    ///   doesn't say "region", a body naming eu-west-1 and no region header
    /// - When:
    ///    - each is read and mapped
    /// - Then:
    ///    - each is `.service` saying the request was signed for another region, naming eu-west-1, with the suggestion
    ///      to set the bucket's region and the failure underneath
    ///
    func testTheErrorBodysRegionMarksAWrongRegion() {
        let cases = [
            ("AuthorizationHeaderMalformed", "The authorization header is malformed."),
            ("AuthorizationQueryParametersError", "Error parsing the X-Amz-Credential parameter.")
        ]
        for (code, message) in cases {
            let failure = TransferResponseFailure(
                statusCode: 400,
                header: { _ in nil },
                body: S3Responses.errorXML(code: code, message: message, region: "eu-west-1")
            )
            let error = S3ErrorMapper.map(failure, action: "upload the file")
            assertS3Error(error, ExpectedS3Error(
                caseName: "service",
                description: "The request was signed for another region than the bucket's. S3 returned HTTP 400 \(code). "
                    + "The bucket is in eu-west-1.",
                suggestion: "Set the bucket's region in AmplifyS3ClientConfiguration, or in the S3Bucket passed in the options.",
                statusCode: 400,
                s3ErrorCode: code
            ))
            XCTAssertEqual((error as? S3Error)?.underlyingError as? TransferResponseFailure, failure)
        }
    }
}
