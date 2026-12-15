//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Removes objects in batches of up to 1,000; per-object failures are in the result, and so are the keys a cancel
    /// or a failed batch left unanswered after the first batch.
    ///
    /// - Throws: The mapped error if the first batch request fails; a later batch's failure returns the result.
    func removeMany(paths: [S3Path], options: S3RemoveManyOptions = S3RemoveManyOptions()) async throws -> S3RemoveManyResult {
        throw S3Error.notYetImplemented("removeMany")
    }
}
