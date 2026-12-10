//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
@testable import InternalAWSPinpoint

/// Works on the real file system, but reports `applicationSupportDirectory` as the Application Support directory.
class MockFileManager: FileManagerBehaviour {
    let applicationSupportDirectory: URL

    /// Thrown by every `removeItem` call when set
    var removeItemError: Error?
    var removedPaths: [String] = []

    init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    func removeItem(atPath path: String) throws {
        removedPaths.append(path)
        if let removeItemError {
            throw removeItemError
        }
        try FileManager.default.removeItem(atPath: path)
    }

    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        [applicationSupportDirectory]
    }

    func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    var removedDirectories: [String] = []
    func removeEmptyDirectory(atPath path: String) throws {
        removedDirectories.append(path)
        try FileManager.default.removeEmptyDirectory(atPath: path)
    }
}
