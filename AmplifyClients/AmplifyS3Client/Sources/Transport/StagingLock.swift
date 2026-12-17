//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// A coordinator's hold on its scope's staging directory: a shared `flock` on the directory's lock file,
/// `<base>/<hash16>.lock`. The coordinator takes it before it first stages a file, as `StagingDirectory.create()` runs,
/// and keeps it until it drains. Startup cleanup sweeps the directory only while no other coordinator holds it: a
/// process whose store keeps its records in memory, because this one holds the store's file, still stages its files
/// there (§5.9). A coordinator that can't take it stages nothing, so no file is left unlocked for another process's
/// sweep to delete.
///
/// - Note: `@unchecked Sendable`: `descriptor`, `isReleased` and `hasLoggedFailure` are only touched while holding
///   `lock`.
final class StagingLock: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    /// The lock file's descriptor while the shared lock is held; -1 otherwise.
    private var descriptor: Int32 = -1
    private var isReleased = false
    private var hasLoggedFailure = false

    /// Takes nothing yet: the lock is taken on first use.
    init(file: URL) {
        self.file = file
    }

    deinit {
        if descriptor >= 0 {
            close(descriptor)
        }
    }

    /// Takes the shared lock unless it holds it, creating the lock file and its directory if needed. It waits out
    /// another coordinator's check, which holds the lock exclusively only for a moment, so run it off the cooperative
    /// pool.
    ///
    /// - Throws: What kept it from taking the lock, logged once: the file system's error, or the `POSIXError` of the
    ///   lock file's `open` or `flock`; `POSIXError(.ECANCELED)` once it is released. The caller then stages nothing.
    func hold() throws {
        lock.lock()
        defer { lock.unlock() }
        try takeShared()
    }

    /// Whether no other coordinator, of this process or another, holds the lock: it takes it exclusively without
    /// waiting, then shares it again, which Darwin does without letting go. `false` if another holds it, or it can't be
    /// taken. Run it off the cooperative pool.
    func isSoleHolder() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard (try? takeShared()) != nil, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            return false
        }
        // It can't fail: nothing else holds the lock.
        _ = Self.apply(LOCK_SH, to: descriptor)
        return true
    }

    /// Lets go of the lock for good, as the coordinator drains: it is not taken again.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        isReleased = true
        if descriptor >= 0 {
            close(descriptor)
            descriptor = -1
        }
    }

    /// Takes the shared lock if it doesn't hold it, or throws what kept it from it, which it logs once; a released lock
    /// throws `POSIXError(.ECANCELED)`, unlogged. Call it holding `lock`.
    private func takeShared() throws {
        guard descriptor < 0 else {
            return
        }
        guard !isReleased else {
            throw POSIXError(.ECANCELED)
        }
        do {
            try TransferStoreFiles.createDirectory(file.deletingLastPathComponent())
        } catch {
            // The file system's error, not the store's S3Error, which uploadData's staging failure would pass on.
            throw logged((error as? S3Error)?.underlyingError ?? error)
        }
        let opened = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard opened >= 0 else {
            throw logged(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        TransferStoreFiles.protect(file)
        guard Self.apply(LOCK_SH, to: opened) else {
            let code = errno
            close(opened)
            throw logged(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        }
        descriptor = opened
    }

    /// `flock(descriptor, operation)`, again after a signal interrupts it.
    private static func apply(_ operation: Int32, to descriptor: Int32) -> Bool {
        while flock(descriptor, operation) != 0 {
            guard errno == EINTR else {
                return false
            }
        }
        return true
    }

    /// `error`, a failure to take the lock, which it logs the first time, with the error's domain and code only: no
    /// path.
    private func logged(_ error: Error) -> Error {
        guard !hasLoggedFailure else {
            return error
        }
        hasLoggedFailure = true
        let nsError = error as NSError
        AmplifyLogging.logger(for: "AmplifyS3Client").warn(
            "Transfer staging directory \(file.deletingPathExtension().lastPathComponent) could not be locked: \(nsError.domain) "
                + "\(nsError.code). Until it can be, its startup cleanup leaves it alone, and a transfer that would stage a file "
                + "there fails."
        )
        return error
    }
}
