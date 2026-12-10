//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Lists one page of the objects under a path.
    ///
    /// - Returns: The page, with `nextToken` set when more objects remain.
    func list(path: S3Path, options: S3ListOptions = S3ListOptions()) async throws -> S3ListResult {
        throw S3Error.notYetImplemented("list")
    }
}
