//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Whether a background `URLSession` identifier belongs to an `AmplifyS3Client`.
    static func isBackgroundSessionIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(backgroundSessionIdentifierPrefix)
    }

    /// The bucket and region a background `URLSession` identifier belongs to,
    /// or `nil` if it is not this client's or its transfer store cannot be read.
    static func bucketInfo(forBackgroundSessionIdentifier identifier: String) async -> S3BucketInfo? {
        nil
    }

    /// Delivers a relaunched app's background `URLSession` events.
    ///
    /// Call it from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, then call the completion handler.
    /// - Returns: `false` if the identifier is not this client's.
    static func handleBackgroundEvents(identifier: String) async -> Bool {
        false
    }
}

extension AmplifyS3Client {
    static let backgroundSessionIdentifierPrefix = "com.amazonaws.amplify.storage."
}
