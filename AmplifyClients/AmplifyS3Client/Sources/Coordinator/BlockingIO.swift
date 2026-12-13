//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A coordinator's serial queue for blocking file work: writing an `uploadData` transfer's bytes to a staged file and
/// copying a multipart upload's parts to staged files, each a step of at most `UploadSource.copyStepSize` bytes at a
/// time, inspecting an upload's local file, reading a staged download into memory, moving one to its local file, and
/// deleting staged files. Work there waits for the disk on a dispatch thread, never on one of the cooperative pool's
/// few threads, as in Cognito's `runBlocking`. It is the second of the two queues the client makes, beside each
/// session's delegate queue.
struct BlockingIO: Sendable {
    let queue: DispatchQueue

    init(label: String) {
        self.queue = DispatchQueue(label: label)
    }

    /// Runs `work` on the queue; the caller suspends until it returns. A cancelled caller still waits for it.
    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// The attributes of `file`, an upload's local file, as `UploadSource.inspect` checks and reads them.
    func inspect(_ file: URL) async throws -> UploadSource.Attributes {
        try await run {
            try UploadSource.inspect(file)
        }
    }

    /// Reads `file` into memory, then deletes it, whether or not it could be read.
    func readAndRemove(_ file: URL) async throws -> Data {
        try await run {
            defer { try? FileManager.default.removeItem(at: file) }
            return try Data(contentsOf: file)
        }
    }

    /// Moves `file` to `destination` as `DownloadDestination.move` does; a file it can't move is deleted.
    ///
    /// - Returns: The size of the moved file, in bytes.
    func moveOrRemove(_ file: URL, to destination: URL) async throws -> Int64 {
        try await run {
            do {
                return try DownloadDestination.move(file, to: destination)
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

    /// Returns once the work queued before the call has run; tests wait for deletions with it.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }
}
