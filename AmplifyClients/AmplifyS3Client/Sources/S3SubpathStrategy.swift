//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Whether `list` and `listAll` return objects under nested prefixes (V2's shape).
@_spi(AmplifyExperimental)
public enum S3SubpathStrategy: Sendable, Hashable {
    /// Return objects under nested prefixes too.
    case include
    /// Return only objects directly under the path; deeper prefixes go to `excludedSubpaths`. An empty delimiter is
    /// `S3Error.validation`.
    case exclude(delimitedBy: String = "/")

    /// Exclude with the `/` delimiter.
    public static var exclude: S3SubpathStrategy {
        .exclude()
    }
}
