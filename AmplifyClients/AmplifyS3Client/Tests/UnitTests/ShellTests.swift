//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

// The behaviour of the APIs that are not implemented yet. Each implementing PR removes its part.
final class ShellTests: XCTestCase {

    /// The client initializer is not implemented yet.
    ///
    /// - Given: a configuration and a credentials provider
    /// - When:
    ///    - the client is created
    /// - Then:
    ///    - it throws `.unknown` naming the initializer
    ///
    func testInitThrowsNotYetImplemented() {
        XCTAssertThrowsError(
            try AmplifyS3Client(
                credentialsProvider: StaticCredentialsProvider(),
                clientConfiguration: AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket")
            )
        ) { error in
            assertNotYetImplemented(error, "AmplifyS3Client.init")
        }
    }

    /// Loading the configuration from `amplify_outputs` is not implemented yet.
    ///
    /// - Given: the default resource name
    /// - When:
    ///    - the configuration is loaded
    /// - Then:
    ///    - it throws `.unknown` naming the initializer
    ///
    func testConfigurationFromResourceThrowsNotYetImplemented() {
        XCTAssertThrowsError(try AmplifyS3ClientConfiguration()) { error in
            assertNotYetImplemented(error, "AmplifyS3ClientConfiguration.init(from:bundle:)")
        }
    }

    /// The failing handle the transfer APIs return until they are implemented.
    ///
    /// - Given: a handle built with `init(failedWith:)`
    /// - When:
    ///    - its controls are called and its progress, state and value are read
    /// - Then:
    ///    - progress yields one `.failed` snapshot and finishes, state is `.failed`, and value throws the error
    ///
    func testFailedHandle() async {
        let operation = S3Operation<S3UploadResult>(failedWith: .notYetImplemented("uploadFile"))
        operation.pause()
        operation.resume()
        operation.cancel()

        var snapshots: [S3TransferProgress] = []
        for await snapshot in operation.progress {
            snapshots.append(snapshot)
        }
        XCTAssertEqual(snapshots, [S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .failed)])
        XCTAssertEqual(operation.state, .failed)
        XCTAssertFalse(operation.transferID.isEmpty)

        do {
            _ = try await operation.value
            XCTFail("Expected an error")
        } catch {
            assertNotYetImplemented(error, "uploadFile")
        }
    }

    /// The background-session statics find no bucket yet.
    ///
    /// - Given: an identifier with this client's prefix, and another app's identifier
    /// - When:
    ///    - the first one's bucket is looked up, and each one's events are handled
    /// - Then:
    ///    - the lookup returns `nil`
    ///    - handling returns `.deferred` for the first, whose events wait, and `.unrecognized` for the other
    ///
    func testBackgroundStaticsRecognizeNothingYet() async {
        let identifier = "com.amazonaws.amplify.storage.7854079d79d63ca3"
        let bucketInfo = await AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier: identifier)
        XCTAssertNil(bucketInfo)
        let result = await AmplifyS3Client.handleBackgroundEvents(identifier: identifier)
        XCTAssertEqual(result, .deferred)
        let other = await AmplifyS3Client.handleBackgroundEvents(identifier: "com.example.app.session")
        XCTAssertEqual(other, .unrecognized)
    }

    /// An error's HTTP details are not mapped yet.
    ///
    /// - Given: a service error
    /// - When:
    ///    - `statusCode` and `s3ErrorCode` are read
    /// - Then:
    ///    - both are `nil`
    ///
    func testHTTPDetailsAreNotMappedYet() {
        let error = S3Error.service("Service error.", "Retry.", URLError(.badServerResponse))
        XCTAssertNil(error.statusCode)
        XCTAssertNil(error.s3ErrorCode)
    }

    private func assertNotYetImplemented(_ error: Error, _ api: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case .unknown(let description, let suggestion, nil) = error as? S3Error else {
            return XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
        XCTAssertEqual(description, "\(api) is not implemented yet.", file: file, line: line)
        XCTAssertEqual(suggestion, "Do not use this API until it is implemented.", file: file, line: line)
    }
}

private struct StaticCredentials: AWSCredentials {
    let accessKeyId = "AKIDEXAMPLE"
    let secretAccessKey = "secret"
}

private struct StaticCredentialsProvider: AWSCredentialsProvider {
    func resolve() async throws -> AWSCredentials {
        StaticCredentials()
    }
}
