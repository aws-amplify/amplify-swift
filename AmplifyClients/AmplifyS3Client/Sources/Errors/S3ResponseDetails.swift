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
    /// From the error body's `Region`: the region S3 expected the signature for.
    let expectedRegion: String?

    /// `nil` for an error that is neither an SDK HTTP error nor a transfer failure.
    init?(_ error: Error) {
        if let failure = error as? TransferResponseFailure {
            self.statusCode = failure.statusCode
            self.errorCode = failure.s3ErrorCode
            self.message = failure.message
            self.requestId = failure.requestId
            self.bucketRegion = failure.bucketRegion
            self.expectedRegion = failure.expectedRegion
            return
        }
        guard let response = (error as? HTTPError)?.httpResponse else {
            return nil
        }
        let errorCode = (error as? AWSServiceError)?.errorCode ?? (error as? ServiceError)?.typeName
        self.statusCode = response.statusCode.rawValue
        self.errorCode = errorCode
        self.message = (error as? ServiceError)?.message
        self.requestId = (error as? AWSServiceError)?.requestID ?? response.requestID
        self.bucketRegion = response.headers.value(for: "x-amz-bucket-region")
        // The SDK keeps the body it decoded as data; parsed for these codes only, as S3Error rebuilds this on every read.
        if let errorCode, S3ErrorMapper.signatureFormatCodes.contains(errorCode), case .data(let body?) = response.body {
            self.expectedRegion = S3ErrorBody(xml: body)?.region
        } else {
            self.expectedRegion = nil
        }
    }

    /// "S3 returned HTTP 404 NoSuchKey." S3's message is left out: it can hold the key or the identity ID.
    var summary: String {
        guard let errorCode else {
            return "S3 returned HTTP \(statusCode) with no error code."
        }
        return "S3 returned HTTP \(statusCode) \(errorCode)."
    }

    /// Whether S3 blames the signing region: the body names the region S3 expected or, failing that, S3's message says
    /// "region", case-sensitively because a malformed credential's message holds a `REGION` placeholder. The
    /// `x-amz-bucket-region` header alone doesn't count: it says where the bucket is, not that the signature named
    /// another region.
    var blamesRegion: Bool {
        expectedRegion != nil || message?.contains("region") == true
    }

    /// Whether S3 refused a presigned URL because it had expired: its 403 `AccessDenied` "Request has expired".
    var isExpiredPresignedURL: Bool {
        statusCode == 403 && errorCode == "AccessDenied" && message?.hasPrefix("Request has expired") == true
    }
}
