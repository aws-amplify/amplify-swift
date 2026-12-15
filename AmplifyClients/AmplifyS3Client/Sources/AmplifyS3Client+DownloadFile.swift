//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Downloads an object to a local file, replacing any file already there.
    ///
    /// Errors, including validation errors, arrive through the returned operation's `value`.
    @discardableResult
    func downloadFile(path: S3Path, local: URL, options: S3DownloadFileOptions = S3DownloadFileOptions()) -> S3Operation<S3DownloadResult> {
        S3Operation(failedWith: .notYetImplemented("downloadFile"))
    }
}
