//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
import AmplifyFoundationBridge
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Smithy
import SmithyIdentity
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

    /// The recording resolver passes the identity properties through, returns the identity and throws the resolver's
    /// errors unchanged, and records outcomes only inside `perform`.
    ///
    /// - Given: a resolver that throws an error of its own, and one that returns an identity with properties of its own
    ///   and keeps the identity properties it gets
    /// - When:
    ///    - each is resolved through `RecordingCredentialIdentityResolver`, with and without a recorder, the second with
    ///      identity properties
    /// - Then:
    ///    - the error comes back unchanged; the second resolver gets the same identity properties, and its identity
    ///      comes back unchanged; the recorder holds the last outcome, and a success clears a failure
    ///
    func testTheRecordingResolverRecordsOutcomes() async throws {
        let failing = RecordingCredentialIdentityResolver(
            resolver: FoundationToSDKCredentialsAdapter(provider: FailingCredentialsProvider(error: URLError(.timedOut)))
        )
        do {
            _ = try await failing.getIdentity(identityProperties: nil)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        let key = AttributeKey<String>(name: "S3ClientTestIdentityProperty")
        var properties = Attributes()
        properties.set(key: key, value: "passed through")
        let capturing = CapturingCredentialIdentityResolver()
        let recorder = CredentialsProviderRecorder()
        try await CredentialsProviderRecorder.$current.withValue(recorder) {
            _ = try? await failing.getIdentity(identityProperties: nil)
            XCTAssertEqual((recorder.lastFailure as? URLError)?.code, .timedOut)
            let identity = try await RecordingCredentialIdentityResolver(resolver: capturing)
                .getIdentity(identityProperties: properties)
            XCTAssertNil(recorder.lastFailure)
            XCTAssertEqual(capturing.receivedProperties?.get(key: key), "passed through")
            XCTAssertEqual(identity.accessKey, capturing.identity.accessKey)
            XCTAssertEqual(identity.secret, capturing.identity.secret)
            XCTAssertEqual(identity.accountID, capturing.identity.accountID)
            XCTAssertEqual(identity.sessionToken, capturing.identity.sessionToken)
            XCTAssertEqual(identity.expiration, capturing.identity.expiration)
            XCTAssertEqual(identity.properties.get(key: CapturingCredentialIdentityResolver.featureKey), "feature")
        }
    }
}

/// Returns `identity`, and keeps the identity properties of its last call.
///
/// - Note: `@unchecked Sendable`: `properties` is only touched while holding `lock`.
private final class CapturingCredentialIdentityResolver: AWSCredentialIdentityResolver, @unchecked Sendable {
    static let featureKey = AttributeKey<String>(name: "S3ClientTestIdentityFeature")

    let identity: AWSCredentialIdentity = {
        var properties = Attributes()
        properties.set(key: CapturingCredentialIdentityResolver.featureKey, value: "feature")
        return AWSCredentialIdentity(
            accessKey: "AKIDCAPTURED",
            secret: "captured-secret",
            accountID: "123456789012",
            expiration: Date(timeIntervalSince1970: 2_000_000_000),
            sessionToken: "captured-token",
            properties: properties
        )
    }()

    private let lock = NSLock()
    private var properties: Attributes?

    var receivedProperties: Attributes? {
        lock.lock()
        defer { lock.unlock() }
        return properties
    }

    func getIdentity(identityProperties: Attributes?) async throws -> AWSCredentialIdentity {
        keep(identityProperties)
        return identity
    }

    private func keep(_ identityProperties: Attributes?) {
        lock.lock()
        properties = identityProperties
        lock.unlock()
    }
}
