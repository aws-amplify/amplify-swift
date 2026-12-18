//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// A scope's staging directory, `<base>/<hash16>/`, beside its store. Its coordinator owns it, so two scopes never
/// share one. The scope's session keeps each download's file there until the transfer takes it, each upload's response
/// body until the upload's completion is reported, and each upload task's link to its file until the task's completion;
/// a multipart upload keeps each part's copy there until S3 has the part or the attempt ends; and an `uploadData`
/// transfer keeps its bytes there until its result is delivered.
///
/// Nothing creates it until a file is first staged or an upload linked. It is then excluded from backup and protected
/// as the store is. Its file names come from task tags, so each attempt has its own, but for an `uploadData`
/// transfer's bytes, which are one file for the whole transfer. Every coordinator of the scope, of any process, stages
/// there only while it holds the directory's lock (`StagingLock`); startup cleanup deletes the files no transfer
/// needs, and any other entry, while no other coordinator holds it.
struct StagingDirectory: Sendable, Equatable {
    let url: URL
    /// The lock its coordinator holds, which `create()` takes before anything is staged; `nil` for none.
    private(set) var lock: StagingLock?

    init(scope: TransferScope, baseDirectory: URL) {
        self.url = baseDirectory.appendingPathComponent(scope.hash16, isDirectory: true)
    }

    /// The directory's lock file, `<base>/<hash16>.lock`, beside it.
    var lockFile: URL {
        url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).lock", isDirectory: false)
    }

    /// This directory, in which `create()` takes `lock` first.
    func held(by lock: StagingLock) -> StagingDirectory {
        var held = self
        held.lock = lock
        return held
    }

    /// The same directory, whatever lock it is held by.
    static func == (lhs: StagingDirectory, rhs: StagingDirectory) -> Bool {
        lhs.url == rhs.url
    }

    /// Where a download task's file is staged: `<transferID>.<part>.<attempt>.download`.
    func downloadFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "download")
    }

    /// Where an upload task's response body is collected: `<transferID>.<part>.<attempt>.response`.
    func responseFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "response")
    }

    /// Where an upload task's link to its file is: `<transferID>.<part>.<attempt>.upload`.
    func uploadLink(for tag: TaskTag) -> URL {
        file(for: tag, kind: "upload")
    }

    /// Where a multipart upload's attempt copies its part: `<transferID>.<part>.<attempt>.part`.
    func partFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "part")
    }

    /// Whether `file` is directly in the directory, as the files the client stages are.
    func contains(_ file: URL) -> Bool {
        file.standardizedFileURL.deletingLastPathComponent().path == url.standardizedFileURL.path
    }

    /// Where an `uploadData` transfer's bytes are staged, for the whole transfer: `<transferID>.data`.
    func dataFile(for transfer: TransferID) -> URL {
        url.appendingPathComponent("\(Self.fileName(of: transfer)).data", isDirectory: false)
    }

    /// Writes the next step of `data`, from `start` bytes into it, to the same place in `transfer`'s data file, and
    /// returns how many of its bytes the file then holds. The first step, from 0, creates the directory if needed, then
    /// writes nothing if the volume reports less room than `data` needs; otherwise it creates the file, or empties one
    /// there, readable and writable by its owner only. The last step then flushes the file, so the bytes reach the
    /// device's storage before a record that names the file can. Run it on the blocking-I/O queue. A file it can't
    /// finish is deleted.
    ///
    /// - Parameters:
    ///   - stepSize: The most bytes it writes; more than 0, and at most `Int32.max`, the most Darwin writes in
    ///     one call.
    ///   - availableCapacity: The room the volume reports for a count of bytes in a directory, or `nil` if it reports
    ///     none; the first step asks it once.
    ///   - protect: Gives the new file the store's protection class, once the first step has written it.
    ///   - synchronize: Flushes the file open on a descriptor, as `synchronize(_:)` does; the last step calls it.
    /// - Throws: What creating the directory threw, `POSIXError(.ENOSPC)` if the volume reports less room than `data`
    ///   needs, the `POSIXError` of a write that failed, such as `ENOSPC` for a device with no storage left, or what
    ///   the last step's flush threw.
    func stageData(
        _ data: Data,
        for transfer: TransferID,
        from start: Int,
        stepSize: Int = Int(UploadSource.copyStepSize),
        availableCapacity: (Int64, URL) -> Int64? = StagingDirectory.availableCapacity(for:in:),
        protect: (URL) -> Void = { TransferStoreFiles.protect($0, excludingFromBackup: false) },
        synchronize: (Int32) -> Int32 = StagingDirectory.synchronize(_:)
    ) throws -> Int {
        let file = dataFile(for: transfer)
        do {
            if start == 0 {
                try create()
                // A best-effort check, so the write doesn't fill the volume first; a write's ENOSPC stays the backstop.
                let needed = Int64(data.count)
                if needed > 0, let available = availableCapacity(needed, url), available < needed {
                    throw POSIXError(.ENOSPC)
                }
            }
            let end = start + min(stepSize, data.count - start)
            try Self.write(data, from: start, to: end, into: file)
            if start == 0 {
                // As a staged download: the directory's exclusion covers it. It takes the store's protection class
                // before its next steps, which may run while the device is locked.
                protect(file)
            }
            if end == data.count {
                try Self.flush(file, with: synchronize)
            }
            return end
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// The room the volume holding `directory` reports for `count` bytes, or `nil` if it reports none: its free bytes,
    /// or, where those are fewer, the larger of them and the room it would make for an important use by purging, which
    /// tvOS and watchOS don't report. Each call reads from a new URL, since a URL keeps the resource values it read.
    static func availableCapacity(for count: Int64, in directory: URL) -> Int64? {
        let volume = URL(fileURLWithPath: directory.path, isDirectory: true)
        let free = (try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #if os(tvOS) || os(watchOS)
        return free
        #else
        if let free, free >= count {
            return free
        }
        // Only when the device is nearly full: this figure can take longer to compute.
        let important = (try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        return [free, important].compactMap { $0 }.max()
        #endif
    }

    /// Moves a finished download's file in, replacing any earlier file of the attempt.
    ///
    /// - Returns: The staged file.
    func stageDownload(from location: URL, for tag: TaskTag) throws -> URL {
        let file = downloadFile(for: tag)
        try create()
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        try FileManager.default.moveItem(at: location, to: file)
        // The directory's exclusion covers it: a flag of its own, which macOS sets asynchronously, could land on the app's
        // file after the move.
        TransferStoreFiles.protect(file, excludingFromBackup: false)
        return file
    }

    /// Appends `data` to the response body of `tag`'s upload, keeping at most `S3ErrorBody.maximumSize` bytes: S3's
    /// error bodies are smaller, and a larger body is not one.
    func appendResponseBody(_ data: Data, for tag: TaskTag) throws {
        let file = responseFile(for: tag)
        try create()
        if !FileManager.default.fileExists(atPath: file.path) {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let room = S3ErrorBody.maximumSize - Int(clamping: size)
        if room > 0 {
            try handle.write(contentsOf: data.prefix(room))
        }
    }

    /// The response body collected for `tag`'s upload, which this deletes; `nil` if there is none.
    func takeResponseBody(for tag: TaskTag) -> Data? {
        let file = responseFile(for: tag)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: file) }
        return Self.start(of: file)
    }

    /// A hard link to `file`, or to the file a symbolic link there names, as URLSession would read it, for `tag`'s
    /// upload task to send from, in place of any earlier link of the attempt. Only the client deletes it, so the file
    /// can't go missing under the task.
    ///
    /// - Returns: The link, or `nil` if none can be made, as for a file that is gone or on another volume.
    func makeUploadLink(to file: URL, for tag: TaskTag) -> URL? {
        let link = uploadLink(for: tag)
        do {
            try create()
        } catch {
            let error = error as NSError
            log("could not create the directory for an upload's link: \(error.domain) \(error.code)")
            return nil
        }
        removeUploadLink(for: tag)
        let code = file.withUnsafeFileSystemRepresentation { source in
            link.withUnsafeFileSystemRepresentation { target -> Int32 in
                guard let source, let target else {
                    return EINVAL
                }
                return linkat(AT_FDCWD, source, AT_FDCWD, target, AT_SYMLINK_FOLLOW) == 0 ? 0 : errno
            }
        }
        guard code == 0 else {
            log("could not link an upload's file: errno \(code)")
            return nil
        }
        return link
    }

    /// Deletes `tag`'s upload link, if there is one.
    func removeUploadLink(for tag: TaskTag) {
        _ = uploadLink(for: tag).withUnsafeFileSystemRepresentation { path in
            path.map { unlink($0) }
        }
    }

    /// At most `S3ErrorBody.maximumSize` bytes from the start of `file`; `nil` if it is empty or can't be read.
    static func start(of file: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: S3ErrorBody.maximumSize), !data.isEmpty else {
            return nil
        }
        return data
    }

    /// Takes the directory's lock, if it has one, then creates the directory, and its base if needed, unless it exists;
    /// a new one is protected as the store is.
    ///
    /// - Throws: What the lock threw, before it creates anything, or what creating the directory threw.
    func create() throws {
        try lock?.hold()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        TransferStoreFiles.protect(url)
    }

    /// `<transferID>.<part>.<attempt>.<kind>`.
    private func file(for tag: TaskTag, kind: String) -> URL {
        url.appendingPathComponent("\(Self.fileName(of: tag.transfer)).\(tag.part).\(tag.attempt).\(kind)", isDirectory: false)
    }

    /// The transfer's ID, with every character but ASCII letters, digits and `-` percent-encoded, so that no ID can name
    /// a file outside the directory. A download's copy across volumes is named with it too.
    static func fileName(of transfer: TransferID) -> String {
        transfer.stringValue.addingPercentEncoding(withAllowedCharacters: fileNameCharacters) ?? transfer.stringValue
    }

    private static let fileNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"
    )

    /// Logs at debug, after "Transfer staging <hash16>"; `message` names no path.
    private func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug("Transfer staging \(url.lastPathComponent) \(message).")
    }

    /// Writes `data`'s bytes from `start` to `end` to the same place in `file`, however many calls that takes. From 0 it
    /// creates `file`, or empties one there, with mode `0600`; after that the file must be there.
    ///
    /// - Throws: The `POSIXError` a call failed with.
    private static func write(_ data: Data, from start: Int, to end: Int, into file: URL) throws {
        let flags = start == 0 ? O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC : O_WRONLY | O_CLOEXEC
        var code: Int32 = 0
        let descriptor = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                code = EINVAL
                return -1
            }
            let descriptor = open(path, flags, 0o600)
            if descriptor < 0 {
                code = errno
            }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw posixError(code)
        }
        do {
            try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let base = bytes.baseAddress else {
                    return
                }
                var offset = start
                while offset < end {
                    let result = pwrite(descriptor, base + offset, end - offset, off_t(offset))
                    guard result >= 0 else {
                        let code = errno
                        if code == EINTR {
                            continue
                        }
                        throw posixError(code)
                    }
                    offset += result
                }
            }
        } catch {
            close(descriptor)
            throw error
        }
        guard close(descriptor) == 0 else {
            throw posixError(errno)
        }
    }

    /// Flushes `file` with `synchronize`, on a descriptor of its own: a flush covers the file's bytes, whichever
    /// descriptor wrote them.
    ///
    /// - Throws: What opening the file threw, or the `POSIXError` of a flush that failed.
    private static func flush(_ file: URL, with synchronize: (Int32) -> Int32) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let code = synchronize(handle.fileDescriptor)
        guard code == 0 else {
            throw posixError(code)
        }
    }

    /// Flushes the file open on `descriptor`, so that its bytes reach the device's storage before anything written
    /// after them, such as the store's record that names the file: with a barrier where the file system and the storage
    /// have one, as APFS on Apple's storage does, which is cheaper than draining the device's queue; else with a full
    /// flush; else with `fsync`. Returns 0, or the `errno` of the last call, which failed.
    static func synchronize(_ descriptor: Int32) -> Int32 {
        if fcntl(descriptor, F_BARRIERFSYNC) == 0 || fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 {
            return 0
        }
        return errno
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// A finished download's file could not be moved in. Freeing storage is suggested only if `error` found none left.
    static func stagingFailure(_ error: Error) -> S3Error {
        .localFile(
            "The downloaded file could not be moved into the transfer's staging directory.",
            S3ErrorMapper.isOutOfStorage(error as NSError)
                ? "Check that the device has free storage, then start the download again."
                : "Start the download again.",
            error
        )
    }

    /// A finished download's file is not where it was staged.
    static let missingDownload = S3Error.localFile(
        "The downloaded file is missing from the transfer's staging directory.",
        "Start the download again."
    )
}

// MARK: - After a relaunch

extension StagingDirectory {
    /// The names of the part copies staged now; none if the directory doesn't exist or can't be read. Run it on the
    /// blocking-I/O queue.
    func partCopies() -> Set<String> {
        Set(entries().filter { $0.hasSuffix(".part") })
    }

    /// Of `copies`, part copies' names, the copy `tag`'s task sends: its part's newest, for its attempt or an earlier
    /// one, since an attempt that presigns its URL again sends the copy it was given; `nil` if there is none.
    func partFile(sentBy tag: TaskTag, among copies: Set<String>) -> URL? {
        let prefix = "\(Self.fileName(of: tag.transfer)).\(tag.part)."
        let attempts = copies.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(".part") else {
                return nil
            }
            return Int(name.dropFirst(prefix.count).dropLast(".part".count))
        }
        guard let attempt = attempts.filter({ $0 <= tag.attempt }).max() else {
            return nil
        }
        return partFile(for: TaskTag(transfer: tag.transfer, part: tag.part, attempt: attempt))
    }
}
