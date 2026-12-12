//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferScopeNamesTests: XCTestCase {

    /// A scope's hash is the start of the SHA-256 of its bucket and region.
    ///
    /// - Given: two scopes
    /// - When:
    ///    - their hashes are read
    /// - Then:
    ///    - each is the first 16 lowercase hex characters of `printf 'bucket|region' | shasum -a 256`
    ///
    func testTheHashIsTheStartOfTheSHA256OfTheBucketAndRegion() {
        XCTAssertEqual(TransferScope(bucket: "my-photos", region: "us-east-1").hash16, "7854079d79d63ca3")
        XCTAssertEqual(TransferScope(bucket: "my-app-bucket", region: "us-east-1").hash16, "2fb793783d5b04bc")
    }

    /// Composed and decomposed spellings of one name give one hash, that of the decomposed form, and other names other
    /// hashes.
    ///
    /// - Given: a bucket and region spelled with a composed é (NFC), the same spelled with a decomposed one (NFD), and
    ///   a third scope
    /// - When:
    ///    - their hashes are read
    /// - Then:
    ///    - the two spellings, equal as `String`s but not in their UTF-8, have one hash, the first 16 lowercase hex
    ///      characters of `printf 'cafe\xcc\x81-uploads|re\xcc\x81gion-1' | shasum -a 256`, and the third scope another
    ///
    func testComposedAndDecomposedSpellingsHaveOneHash() {
        let composed = TransferScope(bucket: "caf\u{E9}-uploads", region: "r\u{E9}gion-1")
        let decomposed = TransferScope(bucket: "cafe\u{301}-uploads", region: "re\u{301}gion-1")
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.bucket.utf8), Array(decomposed.bucket.utf8))

        // The composed form's would be 325c6a5a1aad4517.
        XCTAssertEqual(composed.hash16, "6bd624370850ce7d")
        XCTAssertEqual(composed.hash16, decomposed.hash16)
        XCTAssertNotEqual(composed.hash16, TransferScope(bucket: "cafe-uploads", region: "region-1").hash16)
        XCTAssertNotEqual(TransferScope.photos.hash16, TransferScope(bucket: "my-photos", region: "us-west-2").hash16)
    }

    /// The store file and the background session are named after the hash.
    ///
    /// - Given: the `my-photos` scope in `us-east-1`
    /// - When:
    ///    - its store file name and session identifier are read
    /// - Then:
    ///    - they are `awss3transfer_7854079d79d63ca3.db` and `com.amazonaws.amplify.storage.7854079d79d63ca3`, which
    ///      `isBackgroundSessionIdentifier` recognizes
    ///
    func testTheStoreFileAndSessionAreNamedAfterTheHash() {
        XCTAssertEqual(TransferScope.photos.storeFileName, "awss3transfer_7854079d79d63ca3.db")
        XCTAssertEqual(TransferScope.photos.sessionIdentifier, "com.amazonaws.amplify.storage.7854079d79d63ca3")
        XCTAssertTrue(AmplifyS3Client.isBackgroundSessionIdentifier(TransferScope.photos.sessionIdentifier))
    }
}
