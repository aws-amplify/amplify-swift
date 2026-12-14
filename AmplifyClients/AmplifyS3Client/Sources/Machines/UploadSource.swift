//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The local file `uploadFile` reads, or `uploadData`'s staged copy of its data: the checks on its URL and on the file,
/// its size, modification date and inode number when the upload starts, and the errors its checks, its parts' copies
/// and URLSession's reads of it fail with. No text names the file.
enum UploadSource {
    /// What the file has when the upload inspects it.
    struct Attributes: Sendable, Equatable {
        /// In bytes.
        let size: Int64
        let modificationDate: Date
        /// The file's inode number. Another file put in its place has another, as when `replaceItemAt` runs, or a copy
        /// keeps the modification date.
        let inode: UInt64
    }

    /// A check on the file that it fails, for a reason the upload's error names.
    enum Failure: Error, Equatable {
        /// Nothing is at the local URL.
        case missing
        /// A directory is at the local URL.
        case directory
        /// Something else that is not a regular file is there, such as a named pipe or a socket.
        case notAFile
        /// The file isn't the one the upload inspected, or its size or modification date isn't what it was then.
        case changed
    }

    /// `S3Error.validation` for a local URL that can't name a file to read: one that isn't a file URL, or has a
    /// relative path. A directory is the inspection's to find, however its URL is spelled.
    static func validate(_ local: URL) -> S3Error? {
        guard local.isFileURL else {
            return .validation(
                "The local URL is not a file URL.",
                "Pass the file URL of the file to upload, such as "
                    + "FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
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
        return nil
    }

    /// The size, modification date and inode number of `file`, once it is found to be a regular file that the app can
    /// open for reading, as URLSession will. Run it on the blocking-I/O queue. On a network volume that stops
    /// answering, its `stat(2)` or `open(2)` holds that queue, and so the bucket's other file work, until the volume
    /// gives up, and a cancel can't stop it.
    ///
    /// - Throws: `Failure`, or the `POSIXError` of a file the app can't reach or read.
    static func inspect(_ file: URL) throws -> Attributes {
        let found = try attributes(of: file)
        try openForReading(file)
        return found
    }

    /// The size, modification date and inode number of `file`, once it is found to be a regular file, as `inspect`
    /// checks it but without opening it, so a file the device's lock keeps closed passes. Run it on the blocking-I/O
    /// queue.
    ///
    /// - Throws: `Failure`, or the `POSIXError` of a file the app can't reach.
    static func attributes(of file: URL) throws -> Attributes {
        var info = stat()
        let code = file.withUnsafeFileSystemRepresentation { path in
            stat(path, &info) == 0 ? 0 : errno
        }
        switch code {
        case 0:
            break
        case ENOENT, ENOTDIR:
            throw Failure.missing
        default:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            break
        case S_IFDIR:
            throw Failure.directory
        default:
            throw Failure.notAFile
        }
        let modified = info.st_mtimespec
        return Attributes(
            size: Int64(info.st_size),
            modificationDate: Date(
                timeIntervalSince1970: TimeInterval(modified.tv_sec) + TimeInterval(modified.tv_nsec) / 1_000_000_000
            ),
            inode: UInt64(info.st_ino)
        )
    }

    /// `S3Error.localFile` for what `inspect` threw, with the texts of `kind`'s file (`dataCopyFailure(_:)` for
    /// `uploadData`'s); an `S3Error` passes through.
    static func failure(_ error: Error, of kind: TransferKind = .uploadFile) -> S3Error {
        if let error = error as? S3Error {
            return error
        }
        if kind == .uploadData {
            return dataCopyFailure(error)
        }
        switch error as? Failure {
        case .missing:
            // As when the file goes missing before its upload task is made.
            return LiveSession.missingUploadFile
        case .directory:
            return directory()
        case .notAFile:
            return .localFile(
                "The local URL is not a regular file.",
                "Pass the URL of a regular file, such as one the app wrote, then start the upload again."
            )
        case .changed:
            return .localFile(
                "The file to upload changed after the upload started.",
                "Start the upload again once nothing is writing to the file."
            )
        case nil:
            return unreadable(error)
        }
    }

    /// `S3Error.localFile` for URLSession's error for a file it couldn't send, with the texts the inspection gives `kind`'s
    /// file for the same problem and the URL error underneath; `nil` for any other error. For `uploadData`, the session's
    /// refusal of a missing file is one too.
    static func sendFailure(_ error: Error, of kind: TransferKind = .uploadFile) -> S3Error? {
        if kind == .uploadData, case .localFile? = error as? S3Error {
            // An upload's only such refusal (`TransferSession.makeTask`).
            return dataCopyFailure(Failure.missing)
        }
        let nsError = error as NSError
        let fileCodes = [NSURLErrorFileDoesNotExist, NSURLErrorFileIsDirectory, NSURLErrorNoPermissionsToReadFile]
        guard nsError.domain == NSURLErrorDomain, fileCodes.contains(nsError.code) else {
            return nil
        }
        if kind == .uploadData {
            return dataCopyFailure(error)
        }
        switch nsError.code {
        case NSURLErrorFileDoesNotExist:
            let missing = LiveSession.missingUploadFile
            return .localFile(missing.errorDescription, missing.recoverySuggestion, error)
        case NSURLErrorFileIsDirectory:
            return directory(error)
        default:
            return unreadable(error)
        }
    }

    /// `S3Error.localFile` for what a part's copy threw: as `failure(_:of:)` maps the file's errors, but the staged
    /// copy's, a `StagingFailure` or a write that found no storage, have a text of their own, with the error underneath.
    static func copyFailure(_ error: Error, of kind: TransferKind = .uploadFile) -> S3Error {
        let staged = (error as? StagingFailure)?.underlying
        guard staged != nil || isOutOfStorage(error) else {
            return failure(error, of: kind)
        }
        let underlying = staged ?? error
        return .localFile(
            kind == .uploadData
                ? "A part of the data to upload could not be copied into the transfer's staging directory."
                : "A part of the file to upload could not be copied into the transfer's staging directory.",
            stagingSuggestion(for: underlying),
            underlying
        )
    }

    /// `uploadData`'s `S3Error.localFile` for a failure of its file or of a part's copy of it: the client's copies of
    /// the data, which the app never had, so the texts name them, and only starting again helps. The error stays
    /// underneath, but a `Failure`.
    private static func dataCopyFailure(_ error: Error) -> S3Error {
        let nsError = error as NSError
        switch error as? Failure {
        case .changed:
            return .localFile("The client's copy of the data to upload changed after the upload started.", "Start the upload again.")
        case .missing, .directory, .notAFile:
            return dataCopyMissing
        case nil where nsError.domain == NSURLErrorDomain && nsError.code != NSURLErrorNoPermissionsToReadFile:
            // URLSession found no file, or a directory, in its place.
            return .localFile(dataCopyMissing.errorDescription, dataCopyMissing.recoverySuggestion, error)
        case nil:
            return .localFile("The client's copy of the data to upload could not be read.", "Start the upload again.", error)
        }
    }

    private static let dataCopyMissing = S3Error.localFile(
        "The client's copy of the data to upload is missing.",
        "Start the upload again."
    )

    /// The suggestion for a staged file that could not be written: to free storage if `error` found none left.
    static func stagingSuggestion(for error: Error) -> String {
        isOutOfStorage(error) ? "Check that the device has free storage, then start the upload again." : "Start the upload again."
    }

    /// Whether `error` is a write that found no storage left: POSIX's `ENOSPC` or `EDQUOT`, or Cocoa's out of space.
    private static func isOutOfStorage(_ error: Error) -> Bool {
        let nsError = error as NSError
        switch nsError.domain {
        case NSPOSIXErrorDomain:
            return nsError.code == Int(ENOSPC) || nsError.code == Int(EDQUOT)
        case NSCocoaErrorDomain:
            return nsError.code == NSFileWriteOutOfSpaceError
        default:
            return false
        }
    }

    private static func directory(_ underlying: Error? = nil) -> S3Error {
        .localFile(
            "The local URL is a directory, which can't be uploaded.",
            "Pass the URL of a file, then start the upload again.",
            underlying
        )
    }

    private static func unreadable(_ underlying: Error) -> S3Error {
        .localFile(
            "The file to upload could not be read.",
            "Check that the app can read the file, and that its protection lets it be read when the upload runs, "
                + "then start the upload again.",
            underlying
        )
    }

    /// Opens `file` for reading and closes it again. Not blocking, so a named pipe that takes the file's place can't
    /// hold the queue.
    ///
    /// - Throws: `Failure.missing` if nothing is there by then, as for a file deleted since its `stat`; otherwise the
    ///   `POSIXError` `open(2)` failed with, such as `EACCES`, or `EPERM` for a file its protection class keeps closed
    ///   while the device is locked.
    static func openForReading(_ file: URL) throws {
        let code = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                return EINVAL
            }
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                return errno
            }
            close(descriptor)
            return 0
        }
        switch code {
        case 0:
            return
        case ENOENT, ENOTDIR:
            throw Failure.missing
        default:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
