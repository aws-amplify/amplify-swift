//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `getProperties`.
@_spi(AmplifyExperimental)
public struct S3GetPropertiesOptions: Sendable, Equatable {
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?

    public init(bucket: S3Bucket? = nil) {
        self.bucket = bucket
    }
}
