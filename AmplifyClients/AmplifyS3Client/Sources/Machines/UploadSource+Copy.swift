//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - A part's copy

extension UploadSource {
    /// The bytes a part's copy reads and writes at a time.
    static let copyChunkSize = 1_024 * 1_024
    /// The bytes one step of a part's copy, or of `uploadData`'s staging, moves on the blocking-I/O queue: the bucket's
    /// other file work runs between steps, and a copy or a staging its upload no longer wants stops before its next.
    static let copyStepSize: Int64 = 8 * 1_024 * 1_024

    /// What the staged side of a part's copy threw, its directory's or its file's, which `copyFailure` reports as the
    /// staging directory's, not as the file to upload's.
    struct StagingFailure: Error {
        let underlying: Error
    }

    /// Copies the next step of `slice`'s bytes, from `start` bytes into the slice, to the same place in `file`, and
    /// returns how many of the slice's bytes the file then holds. The first step, from 0, replaces a file there; the
    /// last checks that the source still has the slice's attributes, so a part never holds the bytes of a file that
    /// changed during the upload. Run it on the blocking-I/O queue. A copy it can't finish is deleted.
    ///
    /// - Parameter stepSize: The most bytes it copies; more than 0.
    /// - Throws: `Failure.missing`, `.directory` or `.notAFile` for a source that is no longer the file;
    ///   `Failure.changed` for one that ends before the slice does, that is another file, or whose size or modification
    ///   date changed; the `POSIXError` of a read that failed, such as `EACCES` for a source the app can't open; and
    ///   `StagingFailure` for a write that failed, such as `ENOSPC` for a copy the device has no storage for.
    static func copyStep(
        of slice: MultipartUploadMachine.PartSlice,
        from start: Int64,
        to file: URL,
        stepSize: Int64 = copyStepSize
    ) throws -> Int64 {
        do {
            let end = start + min(stepSize, slice.length - start)
            try copyBytes(of: slice, from: start, to: end, into: file)
            if end == slice.length {
                guard try inspect(slice.source) == slice.attributes else {
                    throw Failure.changed
                }
            }
            return end
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// Runs `work`, which writes the staged copy, throwing what it throws as a `StagingFailure`.
    static func staged<Value>(_ work: () throws -> Value) throws -> Value {
        do {
            return try work()
        } catch {
            throw StagingFailure(underlying: error)
        }
    }

    /// Copies the slice's bytes from `start` to `end`, counted from the slice's first byte, to the same place in `file`.
    /// From 0 it creates the file or empties one there; after that the file must be there.
    private static func copyBytes(
        of slice: MultipartUploadMachine.PartSlice,
        from start: Int64,
        to end: Int64,
        into file: URL
    ) throws {
        let source = try openSource(slice.source)
        defer { close(source) }
        let flags = start == 0 ? O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC : O_WRONLY | O_CLOEXEC
        let target = try staged { try openDescriptor(file, flags, mode: 0o600) }
        do {
            var buffer = [UInt8](repeating: 0, count: copyChunkSize)
            var offset = start
            while offset < end {
                let wanted = Int(min(Int64(buffer.count), end - offset))
                let position = off_t(slice.offset + offset)
                let bytesRead = buffer.withUnsafeMutableBytes { pread(source, $0.baseAddress, wanted, position) }
                guard bytesRead >= 0 else {
                    let code = errno
                    if code == EINTR {
                        continue
                    }
                    throw posixError(code)
                }
                guard bytesRead > 0 else {
                    // The file ends before the part does.
                    throw Failure.changed
                }
                try staged { try writeAll(buffer, count: bytesRead, to: target, at: offset) }
                offset += Int64(bytesRead)
            }
        } catch {
            close(target)
            throw error
        }
        guard close(target) == 0 else {
            throw StagingFailure(underlying: posixError(errno))
        }
    }

    /// `source` open for reading, once it is found to be a regular file. The open doesn't block, so a named pipe that
    /// took the file's place can't hold the queue.
    private static func openSource(_ source: URL) throws -> Int32 {
        let descriptor: Int32
        do {
            descriptor = try openDescriptor(source, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
            throw Failure.missing
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw posixError(code)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            return descriptor
        case S_IFDIR:
            close(descriptor)
            throw Failure.directory
        default:
            close(descriptor)
            throw Failure.notAFile
        }
    }

    private static func openDescriptor(_ file: URL, _ flags: Int32, mode: mode_t = 0) throws -> Int32 {
        var code: Int32 = 0
        let descriptor = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                code = EINVAL
                return -1
            }
            let descriptor = open(path, flags, mode)
            if descriptor < 0 {
                code = errno
            }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw posixError(code)
        }
        return descriptor
    }

    /// Writes the first `count` bytes of `buffer` to `descriptor` from `offset`, however many calls that takes.
    private static func writeAll(_ buffer: [UInt8], count: Int, to descriptor: Int32, at offset: Int64) throws {
        try buffer.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else {
                return
            }
            var written = 0
            while written < count {
                let result = pwrite(descriptor, base + written, count - written, off_t(offset) + off_t(written))
                guard result >= 0 else {
                    let code = errno
                    if code == EINTR {
                        continue
                    }
                    throw posixError(code)
                }
                written += result
            }
        }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
