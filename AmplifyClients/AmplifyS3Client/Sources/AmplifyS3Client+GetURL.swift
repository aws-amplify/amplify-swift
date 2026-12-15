//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Presigns a GET or PUT URL for an object.
    ///
    /// - Throws: `S3Error.validation` for an invalid expiry; `S3Error.notFound` if `validateObjectExistence` finds no object.
    func getURL(path: S3Path, options: S3GetURLOptions = S3GetURLOptions()) async throws -> S3GetURLResult {
        throw S3Error.notYetImplemented("getURL")
    }
}
