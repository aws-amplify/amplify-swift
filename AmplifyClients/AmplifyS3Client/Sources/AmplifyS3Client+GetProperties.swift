//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Reads an object's size, dates, ETag, content type, metadata and version ID without downloading it.
    func getProperties(path: S3Path, options: S3GetPropertiesOptions = S3GetPropertiesOptions()) async throws -> S3Item {
        throw S3Error.notYetImplemented("getProperties")
    }
}
