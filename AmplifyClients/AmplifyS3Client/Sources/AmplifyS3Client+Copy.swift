//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Copies an object on the server side, keeping its metadata.
    ///
    /// - Returns: The destination object.
    @discardableResult
    func copy(source: S3Path, destination: S3Path, options: S3CopyOptions = S3CopyOptions()) async throws -> S3Item {
        throw S3Error.notYetImplemented("copy")
    }
}
