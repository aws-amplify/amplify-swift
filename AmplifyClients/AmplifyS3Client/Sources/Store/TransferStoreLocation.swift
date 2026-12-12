//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Where a scope's transfer store lives: `<base>/awss3transfer_<hash16>.db`, with its lock file beside it.
struct TransferStoreLocation: Sendable, Equatable {
    /// The base directory, which holds every scope's store.
    let directory: URL
    let storeFile: URL
    /// A store holds an exclusive `flock` on it while it has the file open.
    let lockFile: URL

    init(scope: TransferScope, baseDirectory: URL) {
        self.directory = baseDirectory
        self.storeFile = baseDirectory.appendingPathComponent(scope.storeFileName, isDirectory: false)
        self.lockFile = baseDirectory.appendingPathComponent(scope.storeFileName + ".lock", isDirectory: false)
    }

    /// The base directory when the client is given none; finding it creates nothing.
    static var defaultBaseDirectory: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return defaultBaseDirectory(
            applicationSupport: applicationSupport,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            executableName: ProcessInfo.processInfo.processName,
            isMac: isMac
        )
    }

    /// `<applicationSupport>/amplify-s3/`. On a Mac it is `<applicationSupport>/<bundle identifier, else the executable
    /// name>/amplify-s3/`, since there a process need not be sandboxed, and unsandboxed ones share Application Support.
    static func defaultBaseDirectory(
        applicationSupport: URL,
        bundleIdentifier: String?,
        executableName: String,
        isMac: Bool
    ) -> URL {
        var directory = applicationSupport
        if isMac {
            let name = bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? executableName
            directory.appendPathComponent(name, isDirectory: true)
        }
        return directory.appendingPathComponent("amplify-s3", isDirectory: true)
    }

    /// Whether this is macOS or Mac Catalyst.
    static var isMac: Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }
}
