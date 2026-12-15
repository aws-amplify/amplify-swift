//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Options for `getURL`.
@_spi(AmplifyExperimental)
public struct S3GetURLOptions: Sendable, Equatable {
    /// How long the URL is valid, in seconds, from 1 to 2^63, which is `TimeInterval(Int64.max)`; `nil` uses
    /// `defaultURLExpiration`. URLs are signed in whole seconds. S3 refuses a URL valid for more than 604,800 seconds
    /// (7 days); the client signs one anyway, and logs a warning.
    public let expires: TimeInterval?
    /// The bucket; `nil` means `clientConfiguration.bucket`.
    public let bucket: S3Bucket?
    /// The HTTP method the URL is signed for. A `.put` URL carries no server-side encryption, so S3 refuses its upload
    /// where a bucket policy requires encryption headers; `uploadFile` and `uploadData` can send them.
    public let method: S3AccessMethod
    /// Checks that the object exists, with one HeadObject, before presigning; ignored for `.put`, whose object need
    /// not exist yet.
    public let validateObjectExistence: Bool
    /// Overrides the client's `useAccelerateEndpoint`; `nil` inherits it.
    public let useAccelerateEndpoint: Bool?

    public init(
        expires: TimeInterval? = nil,
        bucket: S3Bucket? = nil,
        method: S3AccessMethod = .get,
        validateObjectExistence: Bool = false,
        useAccelerateEndpoint: Bool? = nil
    ) {
        self.expires = expires
        self.bucket = bucket
        self.method = method
        self.validateObjectExistence = validateObjectExistence
        self.useAccelerateEndpoint = useAccelerateEndpoint
    }
}
