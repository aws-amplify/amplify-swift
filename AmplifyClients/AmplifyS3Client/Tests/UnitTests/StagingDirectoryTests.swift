//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class StagingDirectoryTests: XCTestCase {

    private let tag = TaskTag(transfer: TransferID("6F9619FF-8B86-D011-B42D-00C04FC964FF"), part: 0, attempt: 1)

    /// Each scope stages in a directory of its own, named for its hash, beside the stores.
    ///
    /// - Given: two scopes of one base directory: `my-photos` in `us-east-1`, whose hash is the golden one of
    ///   `TransferScopeNamesTests`, and another bucket in that region
    /// - When:
    ///    - each stages a download of the same attempt
    /// - Then:
    ///    - their directories are `<base>/7854079d79d63ca3/` and `<base>/<its hash>/`, beside the stores' files, and
    ///      neither is inside the other; each holds only its own file
    ///
    func testTwoScopesGetDisjointStagingDirectories() throws {
        let base = try makeTemporaryDirectory(for: self)
        let photos = StagingDirectory(scope: .photos, baseDirectory: base)
        let videos = StagingDirectory(scope: .videos, baseDirectory: base)

        XCTAssertEqual(photos.url, base.appendingPathComponent("7854079d79d63ca3", isDirectory: true))
        XCTAssertEqual(videos.url, base.appendingPathComponent(TransferScope.videos.hash16, isDirectory: true))
        XCTAssertNotEqual(photos.url, videos.url)
        XCTAssertFalse(photos.url.path.hasPrefix(videos.url.path))
        XCTAssertFalse(videos.url.path.hasPrefix(photos.url.path))
        XCTAssertEqual(TransferStoreLocation(scope: .photos, baseDirectory: base).directory, base)

        _ = try photos.stageDownload(from: try makeFile(Data("photo".utf8)), for: tag)
        _ = try videos.stageDownload(from: try makeFile(Data("video".utf8)), for: tag)

        let name = "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.download"
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.url.path), [name])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: videos.url.path), [name])
        XCTAssertEqual(try Data(contentsOf: photos.downloadFile(for: tag)), Data("photo".utf8))
        XCTAssertEqual(try Data(contentsOf: videos.downloadFile(for: tag)), Data("video".utf8))
    }

    /// Nothing is created until a file is staged; the directory is then excluded from backup, which covers the file.
    ///
    /// - Given: a staging directory whose base directory doesn't exist
    /// - When:
    ///    - its file names are read and an absent response body is taken, and then a download is staged
    /// - Then:
    ///    - nothing exists before the download; after it, the directory and the staged file exist, the directory is
    ///      excluded from backup, and the staged file is the one named for the tag
    ///
    func testNothingIsCreatedUntilAFileIsStaged() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let staging = StagingDirectory(scope: .photos, baseDirectory: base)
        _ = staging.downloadFile(for: tag)
        _ = staging.responseFile(for: tag)
        XCTAssertNil(staging.takeResponseBody(for: tag))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))

        let staged = try staging.stageDownload(from: try makeFile(Data("bytes".utf8)), for: tag)

        XCTAssertEqual(staged, staging.downloadFile(for: tag))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// A staged download replaces an earlier file of its attempt.
    ///
    /// - Given: a staging directory that holds a file for an attempt
    /// - When:
    ///    - a download of that attempt is staged
    /// - Then:
    ///    - the file has the new download's bytes
    ///
    func testAStagedDownloadReplacesAnEarlierFileOfItsAttempt() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        _ = try staging.stageDownload(from: try makeFile(Data("earlier".utf8)), for: tag)

        let staged = try staging.stageDownload(from: try makeFile(Data("later".utf8)), for: tag)

        XCTAssertEqual(try Data(contentsOf: staged), Data("later".utf8))
    }

    /// An upload's response body is kept up to the size of the largest error body, and taken once.
    ///
    /// - Given: a staging directory
    /// - When:
    ///    - two pieces of 40,000 bytes of an upload's response body are appended, then one more once the file is full,
    ///      and the body is taken twice
    /// - Then:
    ///    - the file on disk holds 65,536 bytes; the first take has them, in order, and deletes the file; the second
    ///      has none
    ///
    func testAnUploadsResponseBodyIsCappedAndTakenOnce() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try staging.appendResponseBody(Data(repeating: 1, count: 40_000), for: tag)
        try staging.appendResponseBody(Data(repeating: 2, count: 40_000), for: tag)
        try staging.appendResponseBody(Data(repeating: 3, count: 10), for: tag)

        let size = try FileManager.default.attributesOfItem(atPath: staging.responseFile(for: tag).path)[.size] as? Int
        XCTAssertEqual(size, S3ErrorBody.maximumSize)
        let body = try XCTUnwrap(staging.takeResponseBody(for: tag))

        XCTAssertEqual(body.count, S3ErrorBody.maximumSize)
        XCTAssertEqual(body, Data(repeating: 1, count: 40_000) + Data(repeating: 2, count: S3ErrorBody.maximumSize - 40_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.responseFile(for: tag).path))
        XCTAssertNil(staging.takeResponseBody(for: tag))
    }

    /// The start of a staged file, which carries an error status's body, is at most the size of the largest error body.
    ///
    /// - Given: a file of 100,000 bytes, an empty one, and a path with no file
    /// - When:
    ///    - the start of each is read
    /// - Then:
    ///    - the first gives its first 65,536 bytes; the others give none
    ///
    func testTheStartOfAFileIsAtMostTheLargestErrorBody() throws {
        let large = Data((0 ..< 100_000).map { UInt8(truncatingIfNeeded: $0) })
        let directory = try makeTemporaryDirectory(for: self)
        let file = directory.appendingPathComponent("large.download", isDirectory: false)
        let empty = directory.appendingPathComponent("empty.download", isDirectory: false)
        try large.write(to: file)
        try Data().write(to: empty)

        XCTAssertEqual(StagingDirectory.start(of: file), large.prefix(S3ErrorBody.maximumSize))
        XCTAssertNil(StagingDirectory.start(of: empty))
        XCTAssertNil(StagingDirectory.start(of: directory.appendingPathComponent("missing.download", isDirectory: false)))
    }

    /// A staged download has no backup flag of its own, which macOS sets asynchronously and so could land on the app's
    /// file after the move; the staging directory's exclusion covers it.
    ///
    /// - Given: a staging directory that already exists, so staging doesn't protect it
    /// - When:
    ///    - a download is staged
    /// - Then:
    ///    - neither the directory nor the staged file is flagged
    ///
    func testAStagedDownloadHasNoBackupFlagOfItsOwn() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)

        let staged = try staging.stageDownload(from: try makeFile(Data("bytes".utf8)), for: tag)

        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        XCTAssertEqual(try staged.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
    }

    #if !os(macOS)
    /// A staged download, and its directory, can be read from the device's first unlock on, as the store can, whatever
    /// the classes of the base directory and of URLSession's file.
    ///
    /// - Given: a base directory and a downloaded file whose protection class is `complete`, as an app's default can
    ///   be, where the file system keeps classes
    /// - When:
    ///    - the download is staged
    /// - Then:
    ///    - the staging directory and the staged file are `completeUntilFirstUserAuthentication`
    ///
    func testAStagedDownloadIsReadableFromTheFirstUnlockOn() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let location = try makeFile(Data("bytes".utf8))
        for url in [base, location] {
            try? (url as NSURL).setResourceValue(URLFileProtection.complete, forKey: .fileProtectionKey)
            guard try fileProtection(of: url) == .complete else {
                throw XCTSkip("The file system doesn't keep protection classes.")
            }
        }
        let staging = StagingDirectory(scope: .photos, baseDirectory: base)

        let staged = try staging.stageDownload(from: location, for: tag)

        for url in [staging.url, staged] {
            XCTAssertEqual(try fileProtection(of: url), .completeUntilFirstUserAuthentication, url.lastPathComponent)
        }
    }

    private func fileProtection(of url: URL) throws -> URLFileProtection? {
        try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
    }
    #endif

    /// An upload's link is its file: a hard link in the staging directory, to the file a symbolic link names, which
    /// replaces an earlier link of its attempt and leaves the file as it was.
    ///
    /// - Given: two files, a symbolic link to the second, and a path with no file
    /// - When:
    ///    - an attempt's link is made to the first file, then again to the symbolic link; another attempt's link is
    ///      made to the missing path; and the first attempt's link is removed
    /// - Then:
    ///    - the first link is `<transferID>.0.1.upload`, the first file's inode; the second replaces it with the second
    ///      file's, not the symbolic link's; the missing path gives no link; the directory never holds more than the
    ///      one link; the files are left, not excluded from backup as the directory is, and the removal leaves the
    ///      directory empty
    ///
    func testAnUploadsLinkIsItsFile() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let first = try makeFile(Data("first".utf8))
        let second = first.deletingLastPathComponent().appendingPathComponent("second.jpg", isDirectory: false)
        try Data("second".utf8).write(to: second)
        let alias = first.deletingLastPathComponent().appendingPathComponent("alias.jpg", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        let missing = first.deletingLastPathComponent().appendingPathComponent("missing.jpg", isDirectory: false)
        let other = TaskTag(transfer: tag.transfer, part: 0, attempt: 2)

        let link = try XCTUnwrap(staging.makeUploadLink(to: first, for: tag))
        XCTAssertEqual(link, staging.uploadLink(for: tag))
        XCTAssertEqual(link.lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.upload")
        XCTAssertEqual(try systemFileNumber(of: link), try systemFileNumber(of: first))

        let relinked = try XCTUnwrap(staging.makeUploadLink(to: alias, for: tag))
        XCTAssertEqual(try systemFileNumber(of: relinked), try systemFileNumber(of: second))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: relinked.path)[.type] as? FileAttributeType, .typeRegular)
        XCTAssertNil(staging.makeUploadLink(to: missing, for: other))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.url.path), [link.lastPathComponent])
        for file in [first, second] {
            XCTAssertNotEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, file.path)
        }
        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        staging.removeUploadLink(for: tag)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.url.path), [])
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))
    }

    /// A download that can't be staged suggests freeing storage only when the device has none left.
    ///
    /// - Given: errors of a full device, in the Cocoa and POSIX domains, and of other causes
    /// - When:
    ///    - each is made the staging failure
    /// - Then:
    ///    - each is `.localFile`, saying the file could not be moved in, with the error underneath; only those of a
    ///      full device suggest freeing storage, and the others suggest starting the download again
    ///
    func testAStagingFailureSuggestsFreeingStorageOnlyWhenNoneIsLeft() {
        let cases: [(error: Error, isOutOfStorage: Bool)] = [
            (CocoaError(.fileWriteOutOfSpace), true),
            (POSIXError(.ENOSPC), true),
            (POSIXError(.EDQUOT), true),
            (CocoaError(.fileWriteNoPermission), false),
            (CocoaError(.fileWriteFileExists), false),
            (POSIXError(.ENOTDIR), false)
        ]
        for (error, isOutOfStorage) in cases {
            let failure = StagingDirectory.stagingFailure(error)
            assertS3Error(failure, ExpectedS3Error(
                caseName: "localFile",
                description: "The downloaded file could not be moved into the transfer's staging directory.",
                suggestion: isOutOfStorage
                    ? "Check that the device has free storage, then start the download again."
                    : "Start the download again."
            ))
            XCTAssertEqual(failure.underlyingError as NSError?, error as NSError, "\(error)")
        }
    }

    /// A transfer ID can't name a file outside the directory.
    ///
    /// - Given: tags whose transfer IDs hold `/` and `..`
    /// - When:
    ///    - their file names are made
    /// - Then:
    ///    - every file is directly in the staging directory, with the ID percent-encoded; a UUID is kept as it is
    ///
    func testFileNamesStayInsideTheDirectory() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        for id in ["../../escape", "a/b", "..", "."] {
            let tag = TaskTag(transfer: TransferID(id), part: 1, attempt: 1)
            for file in [staging.downloadFile(for: tag), staging.responseFile(for: tag)] {
                XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, staging.url.standardizedFileURL, id)
                XCTAssertFalse(file.lastPathComponent.contains("/"), id)
                XCTAssertFalse(file.lastPathComponent.hasPrefix("."), id)
            }
        }
        XCTAssertEqual(staging.downloadFile(for: tag).lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.download")
        XCTAssertEqual(staging.responseFile(for: tag).lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.response")
    }

    /// A file with `data`, outside any staging directory.
    private func makeFile(_ data: Data) throws -> URL {
        let file = try makeTemporaryDirectory(for: self).appendingPathComponent("download.tmp", isDirectory: false)
        try data.write(to: file)
        return file
    }

    /// The inode of `file`, which every hard link to it shares.
    private func systemFileNumber(of file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
    }
}
