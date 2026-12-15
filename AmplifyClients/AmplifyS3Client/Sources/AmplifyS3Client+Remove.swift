//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Removes one object.
    ///
    /// - Returns: The removed object's path and version ID.
    @discardableResult
    func remove(path: S3Path, options: S3RemoveOptions = S3RemoveOptions()) async throws -> S3Item {
        throw S3Error.notYetImplemented("remove")
    }
}
