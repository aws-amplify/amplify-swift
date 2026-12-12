//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class StoredErrorTests: XCTestCase {

    /// Every `S3Error` case comes back from the store with its texts.
    ///
    /// - Given: an error of each case, with its own description and suggestion
    /// - When:
    ///    - each is stored and rebuilt
    /// - Then:
    ///    - each rebuilds to its case, description and suggestion, with no error underneath
    ///
    func testEveryCaseRoundTrips() {
        let errors: [S3Error] = [
            .accessDenied("accessDenied text", "accessDenied fix"),
            .credentials("credentials text", "credentials fix", FixtureError()),
            .notFound("notFound text", "notFound fix"),
            .service("service text", "service fix"),
            .validation("validation text", "validation fix"),
            .localFile("localFile text", "localFile fix"),
            .transfer("transfer text", "transfer fix", FixtureError()),
            .cancelled("cancelled text", "cancelled fix"),
            .configuration("configuration text", "configuration fix"),
            .unknown("unknown text", "unknown fix")
        ]
        for error in errors {
            let rebuilt = StoredError(error).error
            assertS3Error(
                rebuilt,
                ExpectedS3Error(
                    caseName: error.caseName,
                    description: "\(error.caseName) text",
                    suggestion: "\(error.caseName) fix"
                )
            )
            XCTAssertNil(rebuilt.underlyingError, error.caseName)
        }
    }

    /// An error with S3's status and code keeps them through the store.
    ///
    /// - Given: a `.notFound` and a `.service` error over S3's responses, and a `.transfer` error over one
    /// - When:
    ///    - each is stored and rebuilt
    /// - Then:
    ///    - the first two keep their status and code, in a `TransferResponseFailure` underneath, and the `.transfer`
    ///      one, whose case reports neither, keeps none
    ///
    func testS3sStatusAndCodeRoundTrip() {
        let notFound = StoredError(.notFound("No key.", "Check it.", TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchKey")))
        let service = StoredError(.service("Busy.", "Retry.", TransferResponseFailure(statusCode: 503)))
        let transfer = StoredError(.transfer("Aborted.", "Retry.", TransferResponseFailure(statusCode: 500)))

        XCTAssertEqual(notFound.error.statusCode, 404)
        XCTAssertEqual(notFound.error.s3ErrorCode, "NoSuchKey")
        XCTAssertEqual(notFound.error.underlyingError as? TransferResponseFailure, TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchKey"))
        XCTAssertEqual(service.error.statusCode, 503)
        XCTAssertNil(service.error.s3ErrorCode)
        XCTAssertNil(transfer.statusCode)
        XCTAssertNil(transfer.error.underlyingError)
    }

    /// A case this version doesn't know rebuilds as `.unknown`.
    ///
    /// - Given: a stored error whose case is one this version doesn't have
    /// - When:
    ///    - it is rebuilt
    /// - Then:
    ///    - it is `.unknown`, with its texts
    ///
    func testAnUnknownCaseRebuildsAsUnknown() throws {
        let json = #"{"case":"network","description":"Offline.","suggestion":"Reconnect."}"#
        let stored = try JSONDecoder().decode(StoredError.self, from: Data(json.utf8))

        assertS3Error(stored.error, ExpectedS3Error(caseName: "unknown", description: "Offline.", suggestion: "Reconnect."))
    }
}
