//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// An exclusive `flock` on a store's lock file, held until `release()` or deinit. It is taken without waiting.
final class TransferStoreLock {
    private var descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    /// Creates the lock file if it is missing, and locks it.
    ///
    /// - Returns: `nil` if another holder has the lock: another process, or another store in this one.
    /// - Throws: `S3Error.transfer` if the file can't be opened or locked.
    static func acquire(at url: URL) throws -> TransferStoreLock? {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw TransferStoreFailure.lock(posixError(errno))
        }
        TransferStoreFiles.protect(url)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                return nil
            }
            throw TransferStoreFailure.lock(posixError(code))
        }
        return TransferStoreLock(descriptor: descriptor)
    }

    /// Whether `failure`, which `acquire` threw, says the file system can't lock files at all, as on a network volume
    /// mounted without locks: no retry gets the lock then.
    static func isUnsupported(_ failure: S3Error) -> Bool {
        guard let code = (failure.underlyingError as? POSIXError)?.code else {
            return false
        }
        return code == .ENOTSUP || code == .EOPNOTSUPP
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Closes the file, which releases the lock. Calling it again does nothing.
    func release() {
        guard descriptor >= 0 else {
            return
        }
        close(descriptor)
        descriptor = -1
    }
}

/// The store's directory and the attributes of its files.
enum TransferStoreFiles {
    /// Creates `directory` and its parents if they are missing, and protects it, so the files created in it are
    /// protected too.
    static func createDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw TransferStoreFailure.directory(error)
        }
        protect(directory)
    }

    /// Removes a store's file and the files SQLite keeps beside it, the store's file last; never its lock file, which
    /// keeps every other holder out while the store is replaced. A file that isn't there is skipped.
    static func removeStore(_ storeFile: URL) {
        // The WAL before the database: a WAL left beside a new database would be replayed into it.
        for suffix in ["-wal", "-shm", "-journal", ""] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: storeFile.path + suffix, isDirectory: false))
        }
    }

    /// Excludes `url` from backup, unless `excludingFromBackup` is false, and, where the platform has file protection,
    /// makes it readable from the device's first unlock on, so a background launch on a locked device can open it. A
    /// store, and a staging directory, work without these, so a failure is only logged.
    ///
    /// A staged download passes false: its directory's exclusion covers it, and a flag of its own, which macOS sets
    /// asynchronously, could land on the app's file after the move.
    static func protect(_ url: URL, excludingFromBackup: Bool = true) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        // One at a time, so a protection class the file system refuses can't keep the file in backups.
        if excludingFromBackup {
            set(.isExcludedFromBackupKey, to: true, on: url)
        }
        #if !os(macOS)
        set(.fileProtectionKey, to: URLFileProtection.completeUntilFirstUserAuthentication, on: url)
        #endif
    }

    private static func set(_ key: URLResourceKey, to value: Any, on url: URL) {
        do {
            try (url as NSURL).setResourceValue(value, forKey: key)
        } catch {
            AmplifyLogging.logger(for: "AmplifyS3Client").debug("Could not set \(key.rawValue) on a transfer file.")
        }
    }
}
