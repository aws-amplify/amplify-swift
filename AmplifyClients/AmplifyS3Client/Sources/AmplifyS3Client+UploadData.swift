//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Uploads in-memory data, with multipart upload above `multipartUploadThreshold`.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`.
    @discardableResult
    func uploadData(path: S3Path, data: Data, options: S3UploadDataOptions = S3UploadDataOptions()) -> S3Operation<S3UploadResult> {
        S3Operation(failedWith: .notYetImplemented("uploadData"))
    }
}
