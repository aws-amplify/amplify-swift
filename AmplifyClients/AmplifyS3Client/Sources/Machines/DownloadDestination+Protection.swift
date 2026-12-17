//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

// MARK: - Protection classes

extension DownloadDestination {
    /// How a move reads and sets protection classes: the file system's, or a test's.
    struct ProtectionClasses: Sendable {
        /// The class of the file or directory at a URL; `nil` for none. It throws when the class can't be read.
        let classOf: @Sendable (URL) throws -> URLFileProtection?
        /// Gives the file at a URL a class.
        let set: @Sendable (URLFileProtection, URL) throws -> Void

        /// The file system's: a URL's protection class, which macOS doesn't report, so there a move sets none.
        static let system = ProtectionClasses(
            classOf: { url in
                #if os(macOS)
                return nil
                #else
                return try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                #endif
            },
            set: { protection, url in
                try (url as NSURL).setResourceValue(protection, forKey: .fileProtectionKey)
            }
        )
    }

    /// Gives `file` `directory`'s protection class, so it is protected as a file the app writes there would be, or the
    /// class of the file it replaces, `replaced`, if that is stronger, so a download never leaves the app's file less
    /// protected than it was. A directory that reports no class counts for nothing, and so does one whose class can't
    /// be read, with a warning that names no path; with no class from either, the file is left as it is.
    ///
    /// When the class can't be set, as `complete` can't while the device is locked, the move goes on only if the file's
    /// own class is as strong; otherwise this throws, before anything changes, and the download waits to try again
    /// rather than leave the file weaker than its directory. A file class that can't be read counts as the weakest, so
    /// a doubt waits rather than weakens.
    ///
    /// - Throws: `Failure.protectionUnavailable`.
    static func protect(_ file: URL, for directory: URL, replacing replaced: URL?, with classes: ProtectionClasses) throws {
        let directoryClass: URLFileProtection?
        do {
            directoryClass = try classes.classOf(directory)
        } catch {
            AmplifyLogging.logger(for: "AmplifyS3Client").warn("Could not read the protection class of a downloaded file's directory.")
            directoryClass = nil
        }
        let replacedClass = replaced.flatMap { try? classes.classOf($0) }
        let found = [directoryClass, replacedClass].compactMap { $0 }
        guard let wanted = found.max(by: { strength(of: $0) < strength(of: $1) }) else {
            return
        }
        do {
            try classes.set(wanted, file)
        } catch {
            guard let own = try? classes.classOf(file), strength(of: own) >= strength(of: wanted) else {
                throw Failure.protectionUnavailable
            }
            AmplifyLogging.logger(for: "AmplifyS3Client")
                .debug("Could not set the protection class of a downloaded file, whose own class is as strong.")
        }
    }

    /// How strongly `protection` protects a file: `none`, then `completeUntilFirstUserAuthentication`,
    /// `completeUnlessOpen` and `complete`. A class this doesn't know ranks above them all, so a doubt waits rather
    /// than weakens.
    static func strength(of protection: URLFileProtection) -> Int {
        switch protection {
        case URLFileProtection.none:
            0
        case .completeUntilFirstUserAuthentication:
            1
        case .completeUnlessOpen:
            2
        case .complete:
            3
        default:
            4
        }
    }
}
