//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// The local file `downloadFile` writes: the checks on its URL, the move of a finished download's staged file there, and
/// the errors a move fails with. No text names the file. A move never leaves the file less protected than its new
/// directory asks: one that can't give it that class yet changes nothing, and waits.
enum DownloadDestination {
    /// A move the file system refuses for a reason the download's error names, or one that must wait.
    enum Failure: Error, Equatable {
        /// Nothing is at the local file's directory's path.
        case missingDirectory
        /// A file, not a directory, is at the local file's directory's path, or on the way to it.
        case notADirectory
        /// A directory is at the local file's URL.
        case directory
        /// The file can't take its directory's protection class yet, as `complete` while the device is locked, and its
        /// own class is weaker: the move changed neither file. The download tries it again; it never ends with this.
        case protectionUnavailable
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
    /// It never replaces a directory; a symbolic link there is replaced, not what it points to. Run it on the
    /// blocking-I/O queue.
    ///
    /// First the file gets the protection class and the backup of a file the app writes in `destination`'s directory,
    /// so it is at `destination` with them from the start: where the platform protects files, it takes the directory's
    /// class, or that of the file it replaces if stronger (`protect(_:for:replacing:with:)`), and it stops being
    /// excluded from backup, as the staging directory's files are. Its POSIX permissions stay the ones URLSession gave
    /// it, as in V2. A class it can't take yet, and its own is weaker, throws `Failure.protectionUnavailable` before
    /// anything changes.
    ///
    /// - Parameters:
    ///   - transfer: The download's transfer, whose ID names its copy across volumes.
    ///   - protection: How classes are read and set: the file system's, unless a test gives its own.
    ///   - rename: Renames the file over `destination`: `rename(2)`, unless a test gives its own; its `EXDEV`, for
    ///     another volume, makes the move a copy.
    /// - Returns: The moved file's size, in bytes.
    /// - Throws: `Failure`, or the file system's error.
    static func move(
        _ file: URL,
        to destination: URL,
        for transfer: TransferID,
        protection: ProtectionClasses = .system,
        rename: (URL, URL) throws -> Void = { try renameFile($0, to: $1) }
    ) throws -> Int64 {
        let directory = destination.deletingLastPathComponent()
        if let problem = problem(with: directory) {
            throw problem
        }
        // A symbolic link there is replaced, as `rename` replaces it, and what it points to is left alone.
        let replaced = fileType(at: destination)
        guard replaced != S_IFDIR else {
            throw Failure.directory
        }
        let size = try (FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        try protect(file, for: directory, replacing: replaced == S_IFREG ? destination : nil, with: protection)
        // A file left out of backup isn't less protected, so a flag that can't be cleared only logs a warning.
        set(.isExcludedFromBackupKey, to: false, on: file)
        do {
            try rename(file, destination)
        } catch let error as POSIXError where error.code == .EXDEV {
            try copy(file, to: destination, for: transfer)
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
        case .notADirectory:
            return .localFile(
                "The local URL's directory is not a directory.",
                "Pass a local URL in a directory that exists, then start the download again."
            )
        case .directory:
            return .localFile(
                "The local URL is a directory, which a download doesn't replace.",
                "Pass the URL of a file to write, then start the download again."
            )
        case .protectionUnavailable:
            // The machine waits instead, so no download ends with this.
            return .localFile(
                "The downloaded file could not be given its directory's protection class.",
                "Unlock the device, then start the download again."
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

    /// Moves `file` to `destination` on another volume, where `rename` can't: copies it to
    /// `crossVolumeCopy(of:beside:)`, on that volume, then renames the copy over `destination`. So a file there is still
    /// replaced in one step, and a directory there is refused, even one that appears during the copy. A file a killed
    /// copy of the transfer left at the copy's name is deleted first, and a failure deletes only the copy; neither
    /// deletes a directory.
    ///
    /// Where the app may write only `destination` itself, as a sandboxed app may a file the user picked, the copy beside
    /// it is refused for permission. The copy is then made under the same name in a scratch directory on that volume,
    /// renamed over `destination` from there, and the directory is deleted, whether or not that worked. The refusal is
    /// thrown if no scratch directory comes, or if its rename crosses volumes after all; any other failure there as it
    /// is. A copy beside `destination` that fails for another reason isn't tried elsewhere.
    ///
    /// It is one step on the blocking-I/O queue, so a large copy holds up the bucket's other file work until it ends,
    /// and a cancel can't stop it; a move across volumes is rare enough for that.
    ///
    /// - Parameters:
    ///   - copyItem: Copies a file to a new one: `FileManager`'s copy, unless a test gives its own.
    ///   - scratchDirectory: A new directory on `destination`'s volume, or `nil`: `replacementDirectory(for:)`, unless a
    ///     test gives its own.
    static func copy(
        _ file: URL,
        to destination: URL,
        for transfer: TransferID,
        copyItem: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
        scratchDirectory: (URL) -> URL? = { replacementDirectory(for: $0) }
    ) throws {
        let duplicate = crossVolumeCopy(of: transfer, beside: destination)
        do {
            try copyAndRename(file, through: duplicate, to: destination, with: copyItem)
        } catch let refusal where isRefusal(refusal) {
            guard let scratch = scratchDirectory(destination) else {
                throw refusal
            }
            defer { try? FileManager.default.removeItem(at: scratch) }
            let inScratch = scratch.appendingPathComponent(duplicate.lastPathComponent, isDirectory: false)
            do {
                try copyAndRename(file, through: inScratch, to: destination, with: copyItem)
            } catch let error as POSIXError where error.code == .EXDEV {
                throw refusal
            }
        }
        try? FileManager.default.removeItem(at: file)
    }

    /// Copies `file` to `duplicate`, after deleting a file left there, then renames the copy over `destination`. A
    /// failure deletes the copy.
    private static func copyAndRename(
        _ file: URL,
        through duplicate: URL,
        to destination: URL,
        with copyItem: (URL, URL) throws -> Void
    ) throws {
        removeFile(at: duplicate)
        do {
            try copyItem(file, duplicate)
            try renameFile(duplicate, to: destination)
        } catch {
            removeFile(at: duplicate)
            throw error
        }
    }

    /// Whether `error` refuses a write for permission, as the App Sandbox refuses one outside the app's grants: Cocoa's
    /// no-permission write error, or POSIX's `EPERM` or `EACCES`, also as the error underneath.
    static func isRefusal(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.Code.fileWriteNoPermission.rawValue {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EPERM) || error.code == Int(EACCES) {
            return true
        }
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error else {
            return false
        }
        return isRefusal(underlying)
    }

    /// A new directory for a copy across volumes refused beside `destination`: `FileManager`'s item replacement
    /// directory for `destination`'s directory, which on a Mac volume is under its `/.TemporaryItems`, where the App
    /// Sandbox lets every app write. One on another volume than `destination`'s is deleted, and `nil` returned, as when
    /// none can be made; when a volume can't be told, the rename from it decides.
    static func replacementDirectory(for destination: URL) -> URL? {
        let directory = destination.deletingLastPathComponent()
        guard let scratch = try? FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: directory,
            create: true
        ) else {
            return nil
        }
        let volumes = [scratch, directory].map { try? $0.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier }
        if let scratchVolume = volumes[0], let localVolume = volumes[1], !scratchVolume.isEqual(localVolume) {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        return scratch
    }

    /// Where a copy across volumes is made, then renamed over `destination`: `.<transfer ID>.download` beside it, with
    /// the ID as `StagingDirectory.fileName(of:)` gives it, so every attempt of the transfer uses the one name, and no
    /// ID can name a file outside `destination`'s directory.
    static func crossVolumeCopy(of transfer: TransferID, beside destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".\(StagingDirectory.fileName(of: transfer)).download", isDirectory: false)
    }

    /// Deletes the file at `url` with `unlink(2)`, which never deletes a directory; a failure is left to what comes next.
    private static func removeFile(at url: URL) {
        _ = url.withUnsafeFileSystemRepresentation { path in
            unlink(path)
        }
    }

    /// Why `directory` can't hold the local file: nothing is there, or a file is there or on the way to it; `nil` if it
    /// can. A directory `stat` can't reach for another reason, such as one under a folder the app may not search, is
    /// left to the move, which then fails with the file system's own error.
    private static func problem(with directory: URL) -> Failure? {
        var info = stat()
        let code = directory.withUnsafeFileSystemRepresentation { path in
            stat(path, &info) == 0 ? 0 : errno
        }
        switch code {
        case 0:
            return (info.st_mode & S_IFMT) == S_IFDIR ? nil : .notADirectory
        case ENOENT:
            return .missingDirectory
        case ENOTDIR:
            return .notADirectory
        default:
            return nil
        }
    }

    /// The type of what is itself at `url`, from `lstat(2)`, as `rename` sees it: a symbolic link is a link, whatever it
    /// points to; `nil` if nothing is there.
    private static func fileType(at url: URL) -> mode_t? {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            lstat(path, &info) == 0
        }
        return found ? info.st_mode & S_IFMT : nil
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

    private static func set(_ key: URLResourceKey, to value: Any, on url: URL) {
        do {
            try (url as NSURL).setResourceValue(value, forKey: key)
        } catch {
            AmplifyLogging.logger(for: "AmplifyS3Client").warn("Could not set \(key.rawValue) on a downloaded file.")
        }
    }
}
