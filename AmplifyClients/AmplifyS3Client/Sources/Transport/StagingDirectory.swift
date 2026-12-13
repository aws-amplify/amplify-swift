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
/// has the part or the attempt ends.
///
/// Nothing creates it until a file is first staged. It is then excluded from backup and protected as the store is.
/// Its file names come from task tags, so each attempt has its own.
struct StagingDirectory: Sendable, Equatable {
    let url: URL

    init(scope: TransferScope, baseDirectory: URL) {
        self.url = baseDirectory.appendingPathComponent(scope.hash16, isDirectory: true)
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

    /// Creates the directory, and its base if needed, unless it exists; a new one is protected as the store is.
    func create() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        TransferStoreFiles.protect(url)
    }

    /// `<transferId>.<part>.<attempt>.<kind>`, with every character of the ID but ASCII letters, digits and `-`
    /// percent-encoded, so that no ID can name a file outside the directory.
    private func file(for tag: TaskTag, kind: String) -> URL {
        let id = tag.transfer.stringValue.addingPercentEncoding(withAllowedCharacters: Self.fileNameCharacters)
            ?? tag.transfer.stringValue
        return url.appendingPathComponent("\(id).\(tag.part).\(tag.attempt).\(kind)", isDirectory: false)
    }

    private static let fileNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"
    )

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
