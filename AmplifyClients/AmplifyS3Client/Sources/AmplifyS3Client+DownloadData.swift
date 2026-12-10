//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Downloads an object into memory. Not persisted: it does not survive an app restart.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`.
    func downloadData(path: S3Path, options: S3DownloadDataOptions = S3DownloadDataOptions()) -> S3Operation<S3DownloadDataResult> {
        S3Operation(failedWith: .notYetImplemented("downloadData"))
    }
}
