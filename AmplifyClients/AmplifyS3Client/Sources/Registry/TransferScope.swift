//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The bucket and region transfers run against; each scope gets its own coordinator and transfer store.
struct TransferScope: Hashable, Sendable {
    let bucket: String
    let region: String
}
