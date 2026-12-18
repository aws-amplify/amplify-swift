//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A coordinator's serial queue for blocking file work: writing an `uploadData` transfer's bytes to a staged file and
/// copying a multipart upload's parts to staged files, each a step of at most `UploadSource.copyStepSize` bytes at a
/// time, inspecting an upload's local file, mapping a staged download into memory, moving one to its local file, and
/// deleting staged files. Work there waits for the disk on a dispatch thread, never on one of the cooperative pool's
/// few threads, as in Cognito's `runBlocking`. It is the second of the two queues the client makes, beside each
/// session's delegate queue.
struct BlockingIO: Sendable {
    let queue: DispatchQueue
    /// How a move reads and sets protection classes: the file system's, unless a test gives its own.
    let protection: DownloadDestination.ProtectionClasses

    init(label: String, protection: DownloadDestination.ProtectionClasses = .system) {
        self.queue = DispatchQueue(label: label)
        self.protection = protection
    }

    /// Runs `work` on the queue; the caller suspends until it returns. A cancelled caller still waits for it.
    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// The attributes of `file`, an upload's local file, as `UploadSource.inspect` checks and reads them. It runs
    /// before an upload's first attempt and each later one, after the work queued here before it, so it waits for a
    /// download's copy to another volume, however large.
    func inspect(_ file: URL) async throws -> UploadSource.Attributes {
        try await run {
            try UploadSource.inspect(file)
        }
    }

    /// Maps `file` into memory where the system allows, so its pages stay clean and file-backed and don't count toward
    /// the app's footprint, then deletes it, whether or not it could be read; the mapping keeps the deleted file's
    /// bytes, and its disk space, until the data is released.
    func readAndRemove(_ file: URL) async throws -> Data {
        try await run {
            defer { try? FileManager.default.removeItem(at: file) }
            return try Data(contentsOf: file, options: .mappedIfSafe)
        }
    }

    /// Moves `file` to `destination` as `DownloadDestination.move` does for `transfer`. A file it can't move is deleted,
    /// unless the move must wait for its protection class: that one changed nothing, and the file stays for the next
    /// try. A copy to another volume is one step here too, however large, so the queue's other work waits for it.
    ///
    /// - Returns: The size of the moved file, in bytes.
    func moveOrRemove(_ file: URL, to destination: URL, for transfer: TransferID) async throws -> Int64 {
        try await run { [protection] in
            do {
                return try DownloadDestination.move(file, to: destination, for: transfer, protection: protection)
            } catch DownloadDestination.Failure.protectionUnavailable {
                throw DownloadDestination.Failure.protectionUnavailable
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
    }

    /// Deletes `file`, if it exists, on the queue, and returns at once.
    func remove(_ file: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Deletes the file at `file`, if there is one, on the queue, as `unlink(2)` does, so never a directory, and
    /// returns at once.
    func removeFile(_ file: URL) {
        queue.async {
            _ = file.withUnsafeFileSystemRepresentation { path in
                path.map { unlink($0) }
            }
        }
    }

    /// Returns once the work queued before the call has run; tests wait for deletions with it.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }
}
