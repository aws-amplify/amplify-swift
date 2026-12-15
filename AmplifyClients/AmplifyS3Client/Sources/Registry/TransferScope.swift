//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The bucket, region and cacheIdentifier transfers run under; each scope gets its own coordinator, transfer store,
/// staging directory and background session.
struct TransferScope: Hashable, Sendable {
    let bucket: String
    let region: String
    let cacheIdentifier: String?
}
