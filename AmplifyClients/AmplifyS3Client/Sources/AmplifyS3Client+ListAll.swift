//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Lists every object under a path, following continuation tokens.
    func listAll(path: S3Path, options: S3ListAllOptions = S3ListAllOptions()) async throws -> S3ListAllResult {
        throw S3Error.notYetImplemented("listAll")
    }
}
