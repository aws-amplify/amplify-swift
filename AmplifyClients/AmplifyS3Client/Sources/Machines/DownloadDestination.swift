//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// The local file `downloadFile` writes: the checks on its URL, the move of a finished download's staged file there, and
/// the errors a move fails with. No text names the file.
enum DownloadDestination {
    /// A move the file system refuses for a reason the download's error names.
    enum Failure: Error, Equatable {
        /// The local file's directory doesn't exist, or isn't a directory.
        case missingDirectory
        /// A directory is at the local file's URL.
        case directory
    }

    /// `S3Error.validation` for a local URL no file can be moved to: one that isn't a file URL, has a relative path, or
    /// is a directory's.
    static func validate(_ local: URL) -> S3Error? {
        guard local.isFileURL else {
            return .validation(
                "The local URL is not a file URL.",
                "Pass a file URL, such as FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
            )
        }
        // As the store requires; a relative path, as in `file:photo.jpg`, resolves against the working directory.
        guard local.path.hasPrefix("/") else {
            return .validation(
                "The local URL's path is not absolute.",
                "Pass a file URL with an absolute path, such as "
                    + "FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
            )
        }
        guard !local.hasDirectoryPath else {
            return .validation(
                "The local URL names a directory.",
                "Pass the URL of the file to write, such as directory.appendingPathComponent(\"photo.jpg\")."
            )
        }
        return nil
    }

    /// Moves `file` to `destination`, replacing a file there in one step, so a failed move leaves that file as it was.
    /// It never replaces a directory. Run it on the blocking-I/O queue.
    ///
    /// First the file gets what a file the app writes in `destination`'s directory has, so it is at `destination` with
    /// it from the start: it stops being excluded from backup, as the staging directory's files are, and where the
    /// platform protects files, it takes the directory's protection class.
    ///
    /// - Returns: The moved file's size, in bytes.
    /// - Throws: `Failure`, or the file system's error.
    static func move(_ file: URL, to destination: URL) throws -> Int64 {
        let directory = destination.deletingLastPathComponent()
        guard !lacks(directory) else {
            throw Failure.missingDirectory
        }
        guard !isDirectory(destination) else {
            throw Failure.directory
        }
        let size = try (FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        prepare(file, for: directory)
        do {
            try renameFile(file, to: destination)
        } catch let error as POSIXError where error.code == .EXDEV {
            try copy(file, to: destination)
        }
        return size
    }

    /// `S3Error.localFile` for what `move` threw; an `S3Error` passes through.
    static func failure(_ error: Error) -> S3Error {
        if let error = error as? S3Error {
            return error
        }
        switch error as? Failure {
        case .missingDirectory:
            return .localFile(
                "The local URL's directory does not exist.",
                "Create the directory, or pass a local URL in one that exists, then start the download again."
            )
        case .directory:
            return .localFile(
                "The local URL is a directory, which a download doesn't replace.",
                "Pass the URL of a file to write, then start the download again."
            )
        case nil:
            return .localFile(
                "The downloaded file could not be moved to the local URL.",
                "Check that the app can write there, and that the device has free storage, then start the download "
                    + "again.",
                error
            )
        }
    }

    /// Moves `file` to `destination` on another volume, where `rename` can't: copies it to a new file beside
    /// `destination`, on that volume, then renames the copy over `destination`. So a file there is still replaced in
    /// one step, and a directory there is refused, even one that appears during the copy. A failure deletes only the
    /// copy.
    static func copy(_ file: URL, to destination: URL) throws {
        let duplicate = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).download", isDirectory: false)
        do {
            try FileManager.default.copyItem(at: file, to: duplicate)
            try renameFile(duplicate, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: duplicate)
            throw error
        }
        try? FileManager.default.removeItem(at: file)
    }

    /// Whether `directory` can't hold the local file: nothing is there, or something that isn't a directory. A
    /// directory `stat` can't reach for another reason, such as one under a folder the app may not search, is left to
    /// the move, which then fails with the file system's own error.
    private static func lacks(_ directory: URL) -> Bool {
        var info = stat()
        let code = directory.withUnsafeFileSystemRepresentation { path in
            stat(path, &info) == 0 ? 0 : errno
        }
        switch code {
        case 0:
            return (info.st_mode & S_IFMT) != S_IFDIR
        case ENOENT, ENOTDIR:
            return true
        default:
            return false
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `rename(2)`, which replaces a file at `destination` in one step and fails for a directory there.
    ///
    /// - Throws: `Failure.directory` for a directory at `destination`, else the `POSIXError` it failed with.
    private static func renameFile(_ file: URL, to destination: URL) throws {
        let code = file.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                rename(source, target) == 0 ? 0 : errno
            }
        }
        switch code {
        case 0:
            return
        case EISDIR:
            throw Failure.directory
        default:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Gives `file` what a file the app writes in `directory` has: it is backed up, unless the directory isn't, and
    /// where the platform has file protection, it has `directory`'s protection class. A failure, such as the `complete`
    /// class, which a file can't take while the device is locked, is logged as a warning, and the move goes on: the
    /// download has its bytes.
    private static func prepare(_ file: URL, for directory: URL) {
        set(.isExcludedFromBackupKey, to: false, on: file)
        #if !os(macOS)
        if let protection = try? directory.resourceValues(forKeys: [.fileProtectionKey]).fileProtection {
            set(.fileProtectionKey, to: protection, on: file)
        }
        #endif
    }

    private static func set(_ key: URLResourceKey, to value: Any, on url: URL) {
        do {
            try (url as NSURL).setResourceValue(value, forKey: key)
        } catch {
            AmplifyLogging.logger(for: "AmplifyS3Client").warn("Could not set \(key.rawValue) on a downloaded file.")
        }
    }
}
