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

    /// `awss3transfer_<hash16>.db`.
    var storeFileName: String {
        Self.storeFileName(hash16: hash16)
    }

    /// The store file name of the scope whose `hash16` is `hash16`.
    static func storeFileName(hash16: String) -> String {
        "awss3transfer_\(hash16).db"
    }

    /// The scope's background `URLSession` identifier, `com.amazonaws.amplify.storage.<hash16>`.
    var sessionIdentifier: String {
        AmplifyS3Client.backgroundSessionIdentifierPrefix + hash16
    }
}
