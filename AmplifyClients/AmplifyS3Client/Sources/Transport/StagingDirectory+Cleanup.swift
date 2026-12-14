//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Startup cleanup

extension StagingDirectory {
    /// The names of everything in the directory, hidden ones included; none if it doesn't exist or can't be read. Run it
    /// on the blocking-I/O queue.
    func entries() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    /// The name of `file` if it is in this directory; `nil` for a file elsewhere, or none.
    func name(ofStagedFile file: URL?) -> String? {
        guard let file, file.deletingLastPathComponent().standardizedFileURL.path == url.standardizedFileURL.path else {
            return nil
        }
        return file.lastPathComponent
    }

    /// The transfer whose staged file `name` is: `<transferID>.<part>.<attempt>.<kind>` or `<transferID>.data`, with
    /// the ID spelled as this directory spells it; `nil` for any other name.
    static func transfer(ofFileNamed name: String) -> TransferID? {
        let fields = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let isTaskFile = fields.count == 4 && fields[1 ... 2].allSatisfy(isNumber) && ["download", "response", "part"].contains(fields[3])
        guard isTaskFile || (fields.count == 2 && fields[1] == "data"),
              let decoded = fields[0].removingPercentEncoding, !decoded.isEmpty,
              fileName(of: TransferID(decoded)) == fields[0] else {
            return nil
        }
        return TransferID(decoded)
    }

    /// Whether `field` is a part or an attempt number, as a tag's file name spells one: decimal digits, with no leading 0
    /// but for 0 itself.
    private static func isNumber(_ field: String) -> Bool {
        guard let number = Int(field), number >= 0 else {
            return false
        }
        return String(number) == field
    }
}
