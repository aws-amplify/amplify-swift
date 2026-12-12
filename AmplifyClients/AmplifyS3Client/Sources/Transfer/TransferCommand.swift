//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// What `S3Operation`'s controls ask of a transfer.
enum TransferCommand: Sendable {
    case pause, resume, cancel
}
