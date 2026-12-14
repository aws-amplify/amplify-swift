//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A scope's staging directory, `<base>/<hash16>/`, beside its store. Its coordinator owns it, so two scopes never
/// share one. The scope's session keeps each download's file there until the transfer takes it, and each upload's
/// response body until the upload's completion is reported; a multipart upload keeps each part's copy there until S3
/// has the part or the attempt ends; and an `uploadData` transfer keeps its bytes there until its result is delivered.
///
/// Nothing creates it until a file is first staged. It is then excluded from backup and protected as the store is.
/// Its file names come from task tags, so each attempt has its own, but for an `uploadData` transfer's bytes, which
/// are one file for the whole transfer. Every coordinator of the scope, of any process, stages there, holding the
/// directory's lock (`StagingLock`); startup cleanup deletes the files no transfer needs, and any other entry, while no
/// other coordinator holds it.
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

    /// Where a download task's file is staged: `<transferId>.<part>.<attempt>.download`.
    func downloadFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "download")
    }

    /// Where an upload task's response body is collected: `<transferId>.<part>.<attempt>.response`.
    func responseFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "response")
    }

    /// Where a multipart upload's attempt copies its part: `<transferId>.<part>.<attempt>.part`.
    func partFile(for tag: TaskTag) -> URL {
        file(for: tag, kind: "part")
    }

    /// The names of the part copies staged now; none if the directory doesn't exist or can't be read. Run it on the
    /// blocking-I/O queue.
    func partCopies() -> Set<String> {
        Set(entries().filter { $0.hasSuffix(".part") })
    }

    /// The names of everything in the directory, hidden ones included; none if it doesn't exist or can't be read. Run it
    /// on the blocking-I/O queue.
    func entries() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    /// The name of `file` if it is in this directory; `nil` for a file elsewhere, or none.
    func name(ofStagedFile file: URL?) -> String? {
        guard let file, file.deletingLastPathComponent().standardizedFileURL.path == url.standardizedFileURL.path else {
            return nil
        }
        return file.lastPathComponent
    }

    /// The transfer whose staged file `name` is: `<transferId>.<part>.<attempt>.<kind>` or `<transferId>.data`, with
    /// the ID spelled as this directory spells it; `nil` for any other name.
    static func transfer(ofFileNamed name: String) -> TransferID? {
        let fields = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let isTaskFile = fields.count == 4 && fields[1 ... 2].allSatisfy(isNumber) && ["download", "response", "part"].contains(fields[3])
        guard isTaskFile || (fields.count == 2 && fields[1] == "data"),
              let decoded = fields[0].removingPercentEncoding, !decoded.isEmpty,
              fileName(of: TransferID(decoded)) == fields[0] else {
            return nil
        }
        return TransferID(decoded)
    }

    /// Whether `field` is a part or an attempt number, as a tag's file name spells one: decimal digits, with no leading 0
    /// but for 0 itself.
    private static func isNumber(_ field: String) -> Bool {
        guard let number = Int(field), number >= 0 else {
            return false
        }
        return String(number) == field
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

    /// Where an `uploadData` transfer's bytes are staged, for the whole transfer: `<transferId>.data`.
    func dataFile(for transfer: TransferID) -> URL {
        url.appendingPathComponent("\(Self.fileName(of: transfer)).data", isDirectory: false)
    }

    /// Writes the next step of `data`, from `start` bytes into it, to the same place in `transfer`'s data file, and
    /// returns how many of its bytes the file then holds. The first step, from 0, creates the directory if needed, and
    /// the file, or empties one there, readable and writable by its owner only. Run it on the blocking-I/O queue. A file
    /// it can't finish is deleted.
    ///
    /// - Parameter stepSize: The most bytes it writes; more than 0, and at most `Int32.max`, the most Darwin writes in
    ///   one call.
    /// - Throws: What creating the directory threw, or the `POSIXError` of a write that failed, such as `ENOSPC` for
    ///   a device with no storage left.
    func stageData(_ data: Data, for transfer: TransferID, from start: Int, stepSize: Int = Int(UploadSource.copyStepSize)) throws -> Int {
        let file = dataFile(for: transfer)
        do {
            if start == 0 {
                try create()
            }
            let end = start + min(stepSize, data.count - start)
            try Self.write(data, from: start, to: end, into: file)
            if start == 0 {
                // As a staged download: the directory's exclusion covers it. It takes the store's protection class
                // before its next steps, which may run while the device is locked.
                TransferStoreFiles.protect(file, excludingFromBackup: false)
            }
            return end
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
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
    func create() throws {
        lock?.hold()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        TransferStoreFiles.protect(url)
    }

    /// `<transferId>.<part>.<attempt>.<kind>`.
    private func file(for tag: TaskTag, kind: String) -> URL {
        url.appendingPathComponent("\(Self.fileName(of: tag.transfer)).\(tag.part).\(tag.attempt).\(kind)", isDirectory: false)
    }

    /// The transfer's ID, with every character but ASCII letters, digits and `-` percent-encoded, so that no ID can name
    /// a file outside the directory.
    private static func fileName(of transfer: TransferID) -> String {
        transfer.stringValue.addingPercentEncoding(withAllowedCharacters: fileNameCharacters) ?? transfer.stringValue
    }

    private static let fileNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"
    )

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

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// A finished download's file could not be moved in.
    static func stagingFailure(_ error: Error) -> S3Error {
        .localFile(
            "The downloaded file could not be moved into the transfer's staging directory.",
            "Check that the device has free storage, then start the download again.",
            error
        )
    }

    /// A finished download's file is not where it was staged.
    static let missingDownload = S3Error.localFile(
        "The downloaded file is missing from the transfer's staging directory.",
        "Start the download again."
    )
}
