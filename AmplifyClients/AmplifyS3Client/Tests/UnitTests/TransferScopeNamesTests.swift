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

    /// A cacheIdentifier names a store and a background session of its own, and no identifier keeps the bucket and
    /// region's names.
    ///
    /// - Given: the `my-photos` scope in `us-east-1` with no identifier, with "user-a", with "user-b", and with an
    ///   identifier spelled with a composed é and with a decomposed one
    /// - When:
    ///    - their hashes, store file names and session identifiers are read
    /// - Then:
    ///    - no identifier keeps `7854079d79d63ca3`; "user-a" has the first 16 lowercase hex characters of
    ///      `printf 'my-photos|us-east-1|user-a' | shasum -a 256`, and its own store file and session; "user-b" has
    ///      others; the two spellings are one scope with one hash, the decomposed form's
    ///
    func testACacheIdentifierNamesAStoreAndSessionOfItsOwn() {
        let userA = TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "user-a")
        let userB = TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "user-b")
        let composed = TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "caf\u{E9}")
        let decomposed = TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "cafe\u{301}")

        XCTAssertEqual(TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: nil).hash16, "7854079d79d63ca3")
        XCTAssertEqual(userA.hash16, "73e6b5130bd6be3d")
        XCTAssertEqual(userA.storeFileName, "awss3transfer_73e6b5130bd6be3d.db")
        XCTAssertEqual(userA.sessionIdentifier, "com.amazonaws.amplify.storage.73e6b5130bd6be3d")
        XCTAssertEqual(userB.hash16, "05a525d5025a41a5")
        XCTAssertNotEqual(userB.storeFileName, userA.storeFileName)
        XCTAssertNotEqual(userB.sessionIdentifier, userA.sessionIdentifier)
        XCTAssertEqual(composed, decomposed)
        // The composed form's would be c3bee79468a55a35.
        XCTAssertEqual(composed.hash16, "07a766e6826939ed")
        XCTAssertEqual(decomposed.hash16, composed.hash16)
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

    /// A `Hash16` is made only of exactly 16 lowercase hex characters, which every scope's hash is, so a store path
    /// made from one stays in its directory.
    ///
    /// - Given: the `my-photos` scope's hash as bytes; four scopes, one spelled with a composed é and one with a
    ///   cacheIdentifier; and values that are not such a hash: empty, a character short or long, uppercase, with a
    ///   letter past `f`, in fullwidth digits and letters, the hash followed by a combining mark, `/` or a NUL, and
    ///   four 16-byte values that hold `..`, `/` or a space
    /// - When:
    ///    - a `Hash16` is made from each
    /// - Then:
    ///    - the bytes give the `my-photos` scope's `Hash16`, each scope's hash gives its own back, and every other
    ///      value gives `nil`
    ///
    func testAHash16IsOnly16LowercaseHexCharacters() {
        XCTAssertEqual(TransferScope.Hash16(utf8: "7854079d79d63ca3".utf8), TransferScope.Hash16(of: .photos))
        let scopes = [
            TransferScope.photos,
            TransferScope(bucket: "caf\u{E9}-uploads", region: "r\u{E9}gion-1"),
            TransferScope(bucket: "my-app-bucket", region: "us-east-1"),
            TransferScope(bucket: "my-photos", region: "us-east-1", cacheIdentifier: "user-a")
        ]
        for scope in scopes {
            let hash16 = TransferScope.Hash16(of: scope)
            XCTAssertEqual(TransferScope.Hash16(utf8: hash16.stringValue.utf8), hash16, scope.bucket)
        }

        let hash = TransferScope.photos.hash16
        // Each ASCII character's fullwidth form, which `Character.isHexDigit` accepts.
        let fullwidth = String(String.UnicodeScalarView(hash.unicodeScalars.compactMap { Unicode.Scalar($0.value + 0xfee0) }))
        let pathLike = ["../../../../abcd", "7854079d/79d63ca", "7854079d..9d63ca", "7854079d79d63ca "]
        XCTAssertEqual(pathLike.map(\.utf8.count), [16, 16, 16, 16])
        let invalid = [
            "",
            String(hash.dropLast()),
            hash + "0",
            hash.uppercased(),
            "7854079d79d63cag",
            fullwidth,
            hash + "\u{301}",
            hash + "/",
            hash + "\u{0}"
        ] + pathLike
        for value in invalid {
            XCTAssertNil(TransferScope.Hash16(utf8: value.utf8), value.debugDescription)
        }
    }
}
