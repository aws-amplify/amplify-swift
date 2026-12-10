//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class S3ErrorTests: XCTestCase {

    /// Every case exposes its payload through `AmplifyError`.
    ///
    /// - Given: each of the ten cases, built with a description, a suggestion and an underlying error
    /// - When:
    ///    - `errorDescription`, `recoverySuggestion` and `underlyingError` are read
    /// - Then:
    ///    - each returns the value the case was built with
    ///
    func testEveryCaseExposesItsPayload() {
        let cases: [(String, String, Error?) -> S3Error] = [
            S3Error.accessDenied,
            S3Error.credentials,
            S3Error.notFound,
            S3Error.service,
            S3Error.validation,
            S3Error.localFile,
            S3Error.transfer,
            S3Error.cancelled,
            S3Error.configuration,
            S3Error.unknown
        ]
        for (index, makeError) in cases.enumerated() {
            let error = makeError("description \(index)", "suggestion \(index)", URLError(.timedOut))
            XCTAssertEqual(error.errorDescription, "description \(index)")
            XCTAssertEqual(error.recoverySuggestion, "suggestion \(index)")
            XCTAssertEqual((error.underlyingError as? URLError)?.code, .timedOut)
        }
    }

    /// The underlying error defaults to `nil`.
    ///
    /// - Given: a case built without an underlying error
    /// - When:
    ///    - `underlyingError` is read
    /// - Then:
    ///    - it is `nil`
    ///
    func testUnderlyingErrorDefaultsToNil() {
        XCTAssertNil(S3Error.validation("Invalid path.", "Use a path without a leading slash.").underlyingError)
    }

    /// The `AmplifyError` initializer passes an `S3Error` through and wraps anything else.
    ///
    /// - Given: an `S3Error` and a `URLError`
    /// - When:
    ///    - each is passed to `init(errorDescription:recoverySuggestion:error:)`
    /// - Then:
    ///    - the `S3Error` comes back unchanged
    ///    - the `URLError` is wrapped in `.unknown` with the given description and suggestion
    ///
    func testAmplifyErrorInitializer() {
        let original = S3Error.notFound("No such key.", "Check the path.")
        guard case .notFound("No such key.", "Check the path.", nil) = S3Error(
            errorDescription: "ignored",
            recoverySuggestion: "ignored",
            error: original
        ) else {
            return XCTFail("The S3Error was not passed through")
        }

        let wrapped = S3Error(errorDescription: "Request failed.", recoverySuggestion: "Retry.", error: URLError(.notConnectedToInternet))
        guard case .unknown("Request failed.", "Retry.", let underlying?) = wrapped else {
            return XCTFail("The URLError was not wrapped in .unknown")
        }
        XCTAssertEqual((underlying as? URLError)?.code, .notConnectedToInternet)

        guard case .unknown("Request failed.", "Retry.", nil) = S3Error(
            errorDescription: "Request failed.",
            recoverySuggestion: "Retry.",
            error: nil
        ) else {
            return XCTFail("A nil error was not mapped to .unknown")
        }
    }

    /// The not-yet-implemented error names the API.
    ///
    /// - Given: an API name
    /// - When:
    ///    - `notYetImplemented` builds the error
    /// - Then:
    ///    - it is `.unknown`, naming the API, with no underlying error
    ///
    func testNotYetImplemented() {
        guard case .unknown(let description, let suggestion, nil) = S3Error.notYetImplemented("getURL") else {
            return XCTFail("Expected .unknown")
        }
        XCTAssertEqual(description, "getURL is not implemented yet.")
        XCTAssertEqual(suggestion, "Do not use this API until it is implemented.")
    }
}
