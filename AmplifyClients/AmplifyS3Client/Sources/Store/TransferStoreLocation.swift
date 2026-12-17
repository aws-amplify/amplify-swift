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
        self.init(hash16: TransferScope.Hash16(of: scope), baseDirectory: baseDirectory)
    }

    /// The location of the store of the scope whose `hash16` is `hash16`, which is all a background session's
    /// identifier says of its scope. A `Hash16` is 16 lowercase hex characters, so the files stay in `baseDirectory`.
    init(hash16: TransferScope.Hash16, baseDirectory: URL) {
        let name = TransferScope.storeFileName(hash16: hash16)
        self.directory = baseDirectory
        self.storeFile = baseDirectory.appendingPathComponent(name, isDirectory: false)
        self.lockFile = baseDirectory.appendingPathComponent(name + ".lock", isDirectory: false)
    }

    /// The base directory when the client is given none; finding it creates nothing.
    static var defaultBaseDirectory: URL {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Caches", isDirectory: true)
        return defaultBaseDirectory(
            applicationSupport: applicationSupport,
            caches: caches,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            executableName: ProcessInfo.processInfo.processName,
            layout: layout
        )
    }

    /// `<applicationSupport>/amplify-s3/`, with two exceptions:
    /// - On a Mac it is `<applicationSupport>/<bundle identifier, else the executable name>/amplify-s3/`, since there a
    ///   process need not be sandboxed, and unsandboxed ones share Application Support. So two command-line tools with
    ///   no bundle identifier and one executable name share their stores, and each other's saved transfers.
    /// - On tvOS it is `<caches>/amplify-s3/`, since tvOS keeps only purgeable local data: the system can purge it
    ///   between launches, and with it the saved transfers and staged files.
    static func defaultBaseDirectory(
        applicationSupport: URL,
        caches: URL,
        bundleIdentifier: String?,
        executableName: String,
        layout: Layout
    ) -> URL {
        switch layout {
        case .mac:
            let name = bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? executableName
            return applicationSupport.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("amplify-s3", isDirectory: true)
        case .tvOS:
            return caches.appendingPathComponent("amplify-s3", isDirectory: true)
        case .other:
            return applicationSupport.appendingPathComponent("amplify-s3", isDirectory: true)
        }
    }

    /// Which default base directory a platform has.
    enum Layout: Sendable, Equatable {
        /// macOS and Mac Catalyst.
        case mac
        case tvOS
        /// iOS, watchOS and visionOS.
        case other
    }

    /// This platform's layout.
    static var layout: Layout {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return .mac
        #elseif os(tvOS)
        return .tvOS
        #else
        return .other
        #endif
    }
}
