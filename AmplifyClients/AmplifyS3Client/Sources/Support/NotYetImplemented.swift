//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension S3Error {
    static func notYetImplemented(_ api: StaticString) -> S3Error {
        .unknown("\(api) is not implemented yet.", "Do not use this API until it is implemented.")
    }
}
