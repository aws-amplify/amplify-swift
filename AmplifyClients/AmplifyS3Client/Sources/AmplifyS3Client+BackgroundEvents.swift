//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Whether a background `URLSession` identifier starts with `com.amazonaws.amplify.storage.`, the prefix of
    /// `AmplifyS3Client`'s sessions. It checks only the prefix, not what follows it.
    static func isBackgroundSessionIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(backgroundSessionIdentifierPrefix)
    }

    /// The bucket and region a background `URLSession` identifier belongs to,
    /// or `nil` if it is not this client's or its transfer store cannot be read.
    static func bucketInfo(forBackgroundSessionIdentifier identifier: String) async -> S3BucketInfo? {
        nil
    }

    /// Handles the events the system delivers to an `AmplifyS3Client` background `URLSession` after it relaunches or
    /// wakes the app.
    ///
    /// Call it for each identifier `isBackgroundSessionIdentifier(_:)` accepts, from
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, then call the completion handler,
    /// whatever it returns.
    /// - Returns: `.unrecognized` if the identifier isn't an `AmplifyS3Client` session's.
    @discardableResult
    static func handleBackgroundEvents(identifier: String) async -> S3BackgroundEventsResult {
        isBackgroundSessionIdentifier(identifier) ? .deferred : .unrecognized
    }
}

extension AmplifyS3Client {
    static let backgroundSessionIdentifierPrefix = "com.amazonaws.amplify.storage."
}
