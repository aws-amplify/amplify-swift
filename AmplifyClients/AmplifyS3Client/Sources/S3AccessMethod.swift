//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The HTTP method a presigned URL is signed for.
@_spi(AmplifyExperimental)
public enum S3AccessMethod: Sendable, Hashable {
    /// A download URL.
    case get
    /// An upload URL.
    case put
}
