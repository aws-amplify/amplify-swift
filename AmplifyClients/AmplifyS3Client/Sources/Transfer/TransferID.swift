//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Identifies one transfer. `stringValue` is its public `transferId`, stable across launches.
struct TransferID: Hashable, Sendable {
    let stringValue: String

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    /// A new transfer's ID: a UUID string.
    static func new() -> TransferID {
        TransferID(UUID().uuidString)
    }
}
