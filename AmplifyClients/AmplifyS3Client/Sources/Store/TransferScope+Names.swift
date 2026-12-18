//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import CryptoKit
import Foundation

extension TransferScope {
    /// The first 16 lowercase hex characters of the SHA-256 of `"bucket|region"`, or `"bucket|region|cacheIdentifier"`
    /// for a scope with one, in Unicode's canonical decomposed form (NFD), so spellings that compare equal as `String`s
    /// give one hash. Bucket names and regions hold no "|", so an identifier can hold anything. It names the scope's
    /// store, staging directory and background session: it keeps those names short and safe for the file system, and
    /// hides nothing.
    var hash16: String {
        let name = cacheIdentifier.map { "\(bucket)|\(region)|\($0)" } ?? "\(bucket)|\(region)"
        let canonical = name.decomposedStringWithCanonicalMapping
        return SHA256.hash(data: Data(canonical.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A `hash16`. Only a scope or a byte check makes one, so a file name made from it is one path component.
    struct Hash16: Hashable, Sendable {
        let stringValue: String

        init(of scope: TransferScope) {
            self.stringValue = scope.hash16
        }

        /// `nil` unless `utf8` is exactly 16 lowercase hex characters.
        init?(utf8: some Collection<UInt8>) {
            guard utf8.count == 16, utf8.allSatisfy(Self.isLowercaseHexDigit) else {
                return nil
            }
            self.stringValue = String(decoding: utf8, as: UTF8.self)
        }

        private static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
        }
    }

    /// `awss3transfer_<hash16>.db`.
    var storeFileName: String {
        Self.storeFileName(hash16: Hash16(of: self))
    }

    /// The store file name of the scope whose `hash16` is `hash16`.
    static func storeFileName(hash16: Hash16) -> String {
        "awss3transfer_\(hash16.stringValue).db"
    }

    /// The scope's background `URLSession` identifier, `com.amazonaws.amplify.storage.<hash16>`.
    var sessionIdentifier: String {
        AmplifyS3Client.backgroundSessionIdentifierPrefix + hash16
    }
}
