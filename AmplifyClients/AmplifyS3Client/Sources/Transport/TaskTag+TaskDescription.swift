//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension TaskTag {
    /// The prefix of every tagged task's description; the `1` is the format's version.
    static let taskDescriptionPrefix = "amplify-s3/1/"

    /// `amplify-s3/1/<transferId>/<part>/<attempt>`, the `taskDescription` a task is made with. URLSession keeps it
    /// across a relaunch, so tasks that `getAllTasks` finds can be linked to their transfers.
    var taskDescription: String {
        "\(Self.taskDescriptionPrefix)\(transfer.stringValue)/\(part)/\(attempt)"
    }

    /// The tag `taskDescription` names; `nil` for a task this format did not tag.
    init?(taskDescription: String?) {
        guard let taskDescription, taskDescription.hasPrefix(Self.taskDescriptionPrefix) else {
            return nil
        }
        let fields = taskDescription.dropFirst(Self.taskDescriptionPrefix.count)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count >= 3,
              let part = Int(fields[fields.count - 2]), part >= 0,
              let attempt = Int(fields[fields.count - 1]), attempt >= 1 else {
            return nil
        }
        let transfer = fields.dropLast(2).joined(separator: "/")
        guard !transfer.isEmpty else {
            return nil
        }
        self.init(transfer: TransferID(transfer), part: part, attempt: attempt)
    }
}
