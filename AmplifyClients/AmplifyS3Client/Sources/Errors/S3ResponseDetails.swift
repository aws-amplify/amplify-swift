//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSClientRuntime
import ClientRuntime
import Foundation
import SmithyHTTPAPI

/// What an S3 error response said, read from an SDK HTTP error or a `TransferResponseFailure`.
struct S3ResponseDetails: Equatable, Sendable {
    let statusCode: Int
    /// S3's error code. For a response without an error body the SDK reports `NotFound` on a 404 and nothing otherwise.
    let errorCode: String?
    let message: String?
    let requestId: String?
    let bucketRegion: String?

    /// `nil` for an error that is neither an SDK HTTP error nor a transfer failure.
    init?(_ error: Error) {
        if let failure = error as? TransferResponseFailure {
            self.statusCode = failure.statusCode
            self.errorCode = failure.s3ErrorCode
            self.message = failure.message
            self.requestId = failure.requestId
            self.bucketRegion = failure.bucketRegion
            return
        }
        guard let response = (error as? HTTPError)?.httpResponse else {
            return nil
        }
        self.statusCode = response.statusCode.rawValue
        self.errorCode = (error as? AWSServiceError)?.errorCode ?? (error as? ServiceError)?.typeName
        self.message = (error as? ServiceError)?.message
        self.requestId = (error as? AWSServiceError)?.requestID ?? response.requestID
        self.bucketRegion = response.headers.value(for: "x-amz-bucket-region")
    }

    /// "S3 returned HTTP 404 NoSuchKey." S3's message is left out: it can hold the key or the identity ID.
    var summary: String {
        guard let errorCode else {
            return "S3 returned HTTP \(statusCode) with no error code."
        }
        return "S3 returned HTTP \(statusCode) \(errorCode)."
    }

    /// Whether S3's message blames the signing region, as in "the region 'us-east-1' is wrong". Case-sensitive, since
    /// S3's message for a malformed credential holds a `REGION` placeholder.
    var mentionsRegion: Bool {
        message?.contains("region") ?? false
    }
}
