//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `downloadFile`.
@_spi(AmplifyExperimental)
public struct S3DownloadFileOptions: Sendable, Equatable {
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// Overrides the client's `useAccelerateEndpoint`; `nil` inherits it.
    public let useAccelerateEndpoint: Bool?
    /// Downloads only these bytes; `nil` downloads the whole object.
    public let bytesRange: S3ByteRange?

    public init(
        bucket: S3Bucket? = nil,
        useAccelerateEndpoint: Bool? = nil,
        bytesRange: S3ByteRange? = nil
    ) {
        self.bucket = bucket
        self.useAccelerateEndpoint = useAccelerateEndpoint
        self.bytesRange = bytesRange
    }
}
