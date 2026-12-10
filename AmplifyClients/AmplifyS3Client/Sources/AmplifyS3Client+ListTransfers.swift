//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Returns a bucket's unfinished uploads and file downloads, including those started by earlier app sessions,
    /// and finished ones no handle has seen yet. `downloadData` transfers are never listed.
    func listTransfers(options: S3ListTransfersOptions = S3ListTransfersOptions()) async throws -> [S3Transfer] {
        throw S3Error.notYetImplemented("listTransfers")
    }
}
