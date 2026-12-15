//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class ValueTypesTests: XCTestCase {

    /// The path factories store what they are given.
    ///
    /// - Given: a literal path and an identity-based path
    /// - When:
    ///    - each factory builds an `S3Path`
    /// - Then:
    ///    - the literal is kept as given, and the resolver builds the key from an identity ID
    ///
    func testPathFactories() {
        guard case .string("public/photo.jpg") = S3Path.fromString("public/photo.jpg").source else {
            return XCTFail("Expected the literal path")
        }
        guard case .identityID(let resolver) = S3Path.fromIdentityID({ "private/\($0)/photo.jpg" }).source else {
            return XCTFail("Expected an identity-based path")
        }
        XCTAssertEqual(resolver("us-east-1:1234"), "private/us-east-1:1234/photo.jpg")
    }

    /// The bucket factories store what they are given.
    ///
    /// - Given: a bucket named in the configuration and a bucket given by name and region
    /// - When:
    ///    - each factory builds an `S3Bucket`
    /// - Then:
    ///    - each keeps its reference, and equality follows it
    ///
    func testBucketFactories() {
        let info = S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")
        XCTAssertEqual(S3Bucket.fromOutputs(name: "photos").reference, .outputs(name: "photos"))
        XCTAssertEqual(S3Bucket.fromBucketInfo(info).reference, .bucketInfo(info))
        XCTAssertEqual(S3Bucket.fromOutputs(name: "photos"), .fromOutputs(name: "photos"))
        XCTAssertNotEqual(S3Bucket.fromOutputs(name: "photos"), .fromBucketInfo(info))
    }

    /// `.exclude` is V2's shorthand for excluding with the `/` delimiter.
    ///
    /// - Given: the subpath strategies
    /// - When:
    ///    - they are compared
    /// - Then:
    ///    - `.exclude` equals `.exclude(delimitedBy: "/")`, and the others differ
    ///
    func testSubpathStrategy() {
        XCTAssertEqual(S3SubpathStrategy.exclude, .exclude(delimitedBy: "/"))
        XCTAssertNotEqual(S3SubpathStrategy.exclude, .exclude(delimitedBy: "-"))
        XCTAssertNotEqual(S3SubpathStrategy.exclude, .include)
    }

    /// Server-side encryption values carry S3's algorithm names.
    ///
    /// - Given: SSE-S3, SSE-KMS with the AWS managed key, and SSE-KMS with a customer managed key
    /// - When:
    ///    - their algorithm and key are read
    /// - Then:
    ///    - they are `AES256`, `aws:kms` and `aws:kms` with the key, and all three differ
    ///
    func testServerSideEncryption() {
        XCTAssertEqual(S3ServerSideEncryption.aes256.algorithm, "AES256")
        XCTAssertNil(S3ServerSideEncryption.aes256.keyID)
        XCTAssertEqual(S3ServerSideEncryption.awsKMS.algorithm, "aws:kms")
        XCTAssertNil(S3ServerSideEncryption.awsKMS.keyID)
        XCTAssertEqual(S3ServerSideEncryption.awsKMS(keyID: "alias/my-key").algorithm, "aws:kms")
        XCTAssertEqual(S3ServerSideEncryption.awsKMS(keyID: "alias/my-key").keyID, "alias/my-key")
        XCTAssertNotEqual(S3ServerSideEncryption.awsKMS, .awsKMS(keyID: "alias/my-key"))
        XCTAssertNotEqual(S3ServerSideEncryption.awsKMS, .aes256)
    }

    /// A stall timeout that is off never equals one of some seconds.
    ///
    /// - Given: stall timeouts of the same seconds, and `.disabled` beside `.seconds(0)`
    /// - When:
    ///    - they are compared
    /// - Then:
    ///    - the same seconds are equal, and `.disabled` differs from `.seconds(0)`
    ///
    func testStallTimeoutEquality() {
        XCTAssertEqual(S3StallTimeout.seconds(30), .seconds(30))
        XCTAssertNotEqual(S3StallTimeout.disabled, .seconds(0))
    }

    /// Byte ranges are equal only with the same case and bounds.
    ///
    /// - Given: closed ranges and ranges from an offset, and a range from 0 beside the closed range to `Int64.max`
    /// - When:
    ///    - they are compared
    /// - Then:
    ///    - the same bounds are equal, other bounds differ, and `.from(0)` differs from `.closed(0 ... .max)`
    ///
    func testByteRangeEquality() {
        XCTAssertEqual(S3ByteRange.closed(0 ... 1_023), .closed(0 ... 1_023))
        XCTAssertNotEqual(S3ByteRange.closed(0 ... 1_023), .closed(0 ... 1_024))
        XCTAssertEqual(S3ByteRange.from(1_024), .from(1_024))
        XCTAssertNotEqual(S3ByteRange.from(1_024), .from(1_023))
        XCTAssertNotEqual(S3ByteRange.from(0), .closed(0 ... .max))
    }

    /// The completed fraction of a transfer.
    ///
    /// - Given: progress with an unknown, a zero, a partial and an overshooting total, and completed transfers of no
    ///   bytes, of an unknown total and short of their total
    /// - When:
    ///    - `fractionCompleted` is read
    /// - Then:
    ///    - it is `nil` without a positive total until the transfer completes, and is clamped to 1
    ///    - a completed transfer's is 1, so an empty upload's progress bar ends full
    ///
    func testFractionCompleted() {
        XCTAssertNil(S3TransferProgress(transferredBytes: 10, totalBytes: nil, state: .inProgress).fractionCompleted)
        XCTAssertNil(S3TransferProgress(transferredBytes: 10, totalBytes: 0, state: .inProgress).fractionCompleted)
        XCTAssertNil(S3TransferProgress(transferredBytes: 0, totalBytes: 0, state: .failed).fractionCompleted)
        XCTAssertEqual(S3TransferProgress(transferredBytes: 25, totalBytes: 100, state: .inProgress).fractionCompleted, 0.25)
        XCTAssertEqual(S3TransferProgress(transferredBytes: 150, totalBytes: 100, state: .completed).fractionCompleted, 1)

        XCTAssertEqual(S3TransferProgress(transferredBytes: 0, totalBytes: 0, state: .completed).fractionCompleted, 1)
        XCTAssertEqual(S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .completed).fractionCompleted, 1)
        XCTAssertEqual(S3TransferProgress(transferredBytes: 50, totalBytes: 100, state: .completed).fractionCompleted, 1)
    }

    /// Whether a list page has a successor.
    ///
    /// - Given: a page with a continuation token and one without
    /// - When:
    ///    - `hasNextPage` is read
    /// - Then:
    ///    - it is true only with a token
    ///
    func testHasNextPage() {
        XCTAssertTrue(S3ListResult(items: [], excludedSubpaths: [], nextToken: "token").hasNextPage)
        XCTAssertFalse(S3ListResult(items: [], excludedSubpaths: [], nextToken: nil).hasNextPage)
    }

    /// Recognizing this client's background session identifiers.
    ///
    /// - Given: an identifier with this client's prefix, V2's identifier and an unrelated one
    /// - When:
    ///    - `isBackgroundSessionIdentifier` checks each
    /// - Then:
    ///    - only the first is recognized
    ///
    func testIsBackgroundSessionIdentifier() {
        XCTAssertTrue(AmplifyS3Client.isBackgroundSessionIdentifier("com.amazonaws.amplify.storage.7854079d79d63ca3"))
        XCTAssertFalse(AmplifyS3Client.isBackgroundSessionIdentifier("com.amazon.aws.default.identifier.my-photos"))
        XCTAssertFalse(AmplifyS3Client.isBackgroundSessionIdentifier("com.example.app.downloads"))
    }
}
