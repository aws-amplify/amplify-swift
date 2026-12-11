//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class S3ErrorResponseDetailsTests: XCTestCase {

    /// `statusCode` and `s3ErrorCode` come from the S3 response under `.accessDenied`, `.notFound` and `.service`.
    ///
    /// - Given: those three cases over a transfer failure, with and without an error code
    /// - When:
    ///    - `statusCode` and `s3ErrorCode` are read
    /// - Then:
    ///    - they are the response's status and code
    ///
    func testTheResponseCasesReportTheirResponse() {
        let withCode = TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        let withoutCode = TransferResponseFailure(statusCode: 503)
        for error in [
            S3Error.accessDenied("Denied.", "Check the policy.", withCode),
            S3Error.notFound("Missing.", "Check the path.", withCode),
            S3Error.service("Failed.", "Retry.", withCode)
        ] {
            XCTAssertEqual(error.statusCode, 403)
            XCTAssertEqual(error.s3ErrorCode, "AccessDenied")
        }
        let service = S3Error.service("Failed.", "Retry.", withoutCode)
        XCTAssertEqual(service.statusCode, 503)
        XCTAssertNil(service.s3ErrorCode)
    }

    /// The other cases report no status or code, even over an HTTP failure.
    ///
    /// - Given: `.credentials`, `.unknown` and `.transfer` over a transfer failure, and a response case with no error
    ///   underneath
    /// - When:
    ///    - `statusCode` and `s3ErrorCode` are read
    /// - Then:
    ///    - both are `nil`, so a failure under these cases is never reported as S3's
    ///
    func testTheOtherCasesReportNothing() {
        let failure = TransferResponseFailure(statusCode: 400, s3ErrorCode: "NotAuthorizedException")
        for error in [
            S3Error.credentials("No credentials.", "Sign in.", failure),
            S3Error.unknown("Failed.", "Retry.", failure),
            S3Error.transfer("Stalled.", "Retry.", failure),
            S3Error.service("Failed.", "Retry.")
        ] {
            XCTAssertNil(error.statusCode)
            XCTAssertNil(error.s3ErrorCode)
        }
    }

    /// The recording provider throws the provider's errors unchanged, and records outcomes only inside `perform`.
    ///
    /// - Given: providers that return credentials and that throw an error of their own
    /// - When:
    ///    - each is resolved through `RecordingCredentialsProvider`, with and without a recorder
    /// - Then:
    ///    - the error comes back unchanged, the recorder holds the last outcome, and a success clears a failure
    ///
    func testTheRecordingProviderRecordsOutcomes() async throws {
        let failing = RecordingCredentialsProvider(provider: FailingCredentialsProvider(error: URLError(.timedOut)))
        do {
            _ = try await failing.resolve()
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        let recorder = CredentialsProviderRecorder()
        try await CredentialsProviderRecorder.$current.withValue(recorder) {
            _ = try? await failing.resolve()
            XCTAssertEqual((recorder.lastFailure as? URLError)?.code, .timedOut)
            let credentials = try await RecordingCredentialsProvider(provider: TestCredentialsProvider()).resolve()
            XCTAssertEqual(credentials.accessKeyId, "AKIDEXAMPLE")
            XCTAssertNil(recorder.lastFailure)
        }
    }
}
