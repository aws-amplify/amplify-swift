//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Server-side encryption for uploads.
@_spi(AmplifyExperimental)
public struct S3ServerSideEncryption: Sendable, Hashable {
    let algorithm: String
    let keyId: String?

    /// SSE-S3, "AES256".
    public static let aes256 = S3ServerSideEncryption(algorithm: "AES256", keyId: nil)

    /// SSE-KMS, AWS managed key.
    public static let awsKms = S3ServerSideEncryption(algorithm: "aws:kms", keyId: nil)

    /// SSE-KMS, customer managed key. An upload with it is a multipart upload, so the credentials need
    /// `kms:GenerateDataKey` and `kms:Decrypt` on the key.
    public static func awsKms(keyId: String) -> S3ServerSideEncryption {
        S3ServerSideEncryption(algorithm: "aws:kms", keyId: keyId)
    }
}
