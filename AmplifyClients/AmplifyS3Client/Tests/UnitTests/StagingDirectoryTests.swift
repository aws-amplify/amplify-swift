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
            let files = [
                staging.downloadFile(for: tag),
                staging.responseFile(for: tag),
                staging.partFile(for: tag),
                staging.dataFile(for: tag.transfer)
            ]
            for file in files {
                XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, staging.url.standardizedFileURL, id)
                XCTAssertFalse(file.lastPathComponent.contains("/"), id)
                XCTAssertFalse(file.lastPathComponent.hasPrefix("."), id)
            }
        }
        XCTAssertEqual(staging.downloadFile(for: tag).lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.download")
        XCTAssertEqual(staging.responseFile(for: tag).lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.0.1.response")
        XCTAssertEqual(staging.dataFile(for: tag.transfer).lastPathComponent, "6F9619FF-8B86-D011-B42D-00C04FC964FF.data")
    }

    /// A staged file's name gives back its transfer, as the directory spells it, and a name of any other form gives
    /// none, which startup cleanup's sweep deletes.
    ///
    /// - Given: the names of each kind of staged file, an upload's link included, of a UUID and of IDs the directory
    ///   percent-encodes, and other names: a hidden file's, a text file's, one without an attempt, one with a leading 0
    ///   or a sign in its numbers, one of another kind, one with a suffix, one whose ID isn't spelled as the directory
    ///   spells it, and one with no ID
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - each staged file's name gives its transfer, and every other name gives `nil`
    ///
    func testAStagedFilesNameGivesItsTransfer() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        for id in ["6F9619FF-8B86-D011-B42D-00C04FC964FF", "../../escape", "a.b", "caf\u{E9}"] {
            let tag = TaskTag(transfer: TransferID(id), part: 12, attempt: 3)
            let files = [
                staging.downloadFile(for: tag),
                staging.responseFile(for: tag),
                staging.uploadLink(for: tag),
                staging.partFile(for: tag),
                staging.dataFile(for: tag.transfer)
            ]
            for file in files {
                XCTAssertEqual(StagingDirectory.transfer(ofFileNamed: file.lastPathComponent), TransferID(id), file.lastPathComponent)
            }
        }
        let others = [
            ".DS_Store", "notes.txt", "upload-1.1.part", "upload-1.01.1.part", "upload-1.1.+1.part", "upload-1.-1.1.part",
            "upload-1.1.1.copy", "upload-1.1.1.part.tmp", "upload-1.data.tmp", "%75pload-1.data", ".data", "upload-1"
        ]
        for name in others {
            XCTAssertNil(StagingDirectory.transfer(ofFileNamed: name), name)
        }
    }

    // MARK: - uploadData's bytes

    /// An `uploadData` transfer's bytes are staged in a file of its own, named for its ID, which only its owner can read
    /// and write, and which another write for the transfer replaces; the directory is created for it.
    ///
    /// - Given: a staging directory whose base directory doesn't exist
    /// - When:
    ///    - 100 bytes are staged for a transfer, then 10 others for the same transfer
    /// - Then:
    ///    - each takes one step, which returns its count; the directory now exists, is excluded from backup and holds
    ///      only `<transferID>.data`, which holds the 10 bytes, with mode `0600`
    ///
    func testATransfersBytesAreStagedInAFileOfItsOwn() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let staging = StagingDirectory(scope: .photos, baseDirectory: base)

        let first = try staging.stageData(objectBytes(100), for: tag.transfer, from: 0)
        let second = try staging.stageData(Data(repeating: 7, count: 10), for: tag.transfer, from: 0)

        XCTAssertEqual(first, 100)
        XCTAssertEqual(second, 10)
        let file = staging.dataFile(for: tag.transfer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.url.path), ["6F9619FF-8B86-D011-B42D-00C04FC964FF.data"])
        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try Data(contentsOf: file), Data(repeating: 7, count: 10))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    /// Bytes are staged a step at a time, each step's at their place in the file, so no write is larger than a step:
    /// Darwin refuses one of more than `Int32.max` bytes with `EINVAL`, and writes nothing.
    ///
    /// - Given: 10 bytes, and 8 MiB and 1 byte in a pattern whose period divides no mebibyte
    /// - When:
    ///    - the first are staged in steps of 3 bytes, and the second in steps of the default size
    /// - Then:
    ///    - the first take 4 steps, which return 3, 6, 9 and 10; the second 2, of 8 MiB and 1 byte; each file holds its
    ///      bytes, in order; the default step is the parts' copies' 8 MiB, under `Int32.max`
    ///
    func testBytesAreStagedAStepAtATime() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let small = objectBytes(10)
        let large = offsetPattern(8 * 1_024 * 1_024 + 1)
        let largeTransfer = TransferID("large")

        var counts: [Int] = []
        var written = 0
        repeat {
            written = try staging.stageData(small, for: tag.transfer, from: written, stepSize: 3)
            counts.append(written)
        } while written < small.count
        let steps = try stageInSteps(large, for: largeTransfer, in: staging)

        XCTAssertEqual(counts, [3, 6, 9, 10])
        XCTAssertEqual(steps, 2)
        XCTAssertEqual(try Data(contentsOf: staging.dataFile(for: tag.transfer)), small)
        XCTAssertEqual(try Data(contentsOf: staging.dataFile(for: largeTransfer)), large)
        XCTAssertEqual(UploadSource.copyStepSize, 8 * 1_024 * 1_024)
        XCTAssertLessThan(UploadSource.copyStepSize, Int64(Int32.max))
    }

    /// A step that fails once the file exists deletes it, and throws the file system's error.
    ///
    /// - Given: 10 bytes whose first step of 4 is staged
    /// - When:
    ///    - the staged file is made read-only, and the next step is staged
    /// - Then:
    ///    - the step throws POSIX's `EACCES`, and the staging directory is then empty
    ///
    func testAStepThatFailsDeletesTheFileItWasWriting() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let bytes = objectBytes(10)
        XCTAssertEqual(try staging.stageData(bytes, for: tag.transfer, from: 0, stepSize: 4), 4)
        let file = staging.dataFile(for: tag.transfer)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)

        XCTAssertThrowsError(try staging.stageData(bytes, for: tag.transfer, from: 4, stepSize: 4)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.url.path), [])
    }

    /// Staged bytes have no backup flag of their own, as a staged download has none: the staging directory's exclusion
    /// covers them. They are protected as the store is, by themselves.
    ///
    /// - Given: a staging directory that already exists, so staging doesn't protect it
    /// - When:
    ///    - a transfer's bytes are staged, and so are no bytes for another
    /// - Then:
    ///    - neither the directory nor either file is flagged; the second file is empty; where the platform reports file
    ///      protection, each file's is the store's, `completeUntilFirstUserAuthentication`
    ///
    func testStagedBytesAreProtectedByThemselves() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)

        let transfers = [tag.transfer, TransferID("empty")]
        XCTAssertEqual(try stageInSteps(objectBytes(100), for: transfers[0], in: staging), 1)
        XCTAssertEqual(try stageInSteps(Data(), for: transfers[1], in: staging), 1)
        let files = transfers.map { staging.dataFile(for: $0) }

        XCTAssertEqual(try staging.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        XCTAssertEqual(try Data(contentsOf: files[1]), Data())
        for file in files {
            XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
            #if !os(macOS)
            if let protection = try file.resourceValues(forKeys: [.fileProtectionKey]).fileProtection {
                XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
            }
            #endif
        }
    }

    /// On every platform, the first step gives the staged bytes' file the store's protection class, once it has written
    /// it, so the next steps and the upload can open the file while the device is locked; the next steps don't.
    ///
    /// - Given: a staging directory, and a protection that records each file it is given, with its size then
    /// - When:
    ///    - 10 bytes are staged in steps of 4, then no bytes for another transfer
    /// - Then:
    ///    - the first transfer's file was given the protection once, holding the first step's 4 bytes, and the empty
    ///      file once, once it was there
    ///
    func testTheFirstStepGivesTheStagedBytesTheStoresProtection() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        var protected: [(file: URL, size: Int?)] = []
        let protect: (URL) -> Void = { file in
            protected.append((file, (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int))
        }
        let bytes = objectBytes(10)
        let empty = TransferID("empty")

        var written = 0
        repeat {
            written = try staging.stageData(bytes, for: tag.transfer, from: written, stepSize: 4, protect: protect)
        } while written < bytes.count
        XCTAssertEqual(try staging.stageData(Data(), for: empty, from: 0, protect: protect), 0)

        XCTAssertEqual(protected.map(\.file), [staging.dataFile(for: tag.transfer), staging.dataFile(for: empty)])
        XCTAssertEqual(protected.map(\.size), [4, 0])
    }

    /// The last step flushes the staged bytes to the device's storage before it closes their file, so the store's
    /// record that names the file can't reach the storage first; earlier steps don't, and a flush that fails fails the
    /// step, which deletes the file. The client's flush works on a real file.
    ///
    /// - Given: a staging directory, and a flush that records each call, with the size of the file it was given
    /// - When:
    ///    - 10 bytes are staged in steps of 4; then 10 bytes for another transfer, with a flush that fails with `EIO`;
    ///      then the client's own flush is called on the first file
    /// - Then:
    ///    - the first file was flushed once, by the last step, holding all 10 bytes, which it then holds; the second
    ///      staging throws POSIX's `EIO`, and its file is gone; the client's flush succeeds
    ///
    func testTheLastStepFlushesTheStagedBytesToStorage() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let bytes = objectBytes(10)
        var flushed: [Int64?] = []

        var written = 0
        repeat {
            written = try staging.stageData(bytes, for: tag.transfer, from: written, stepSize: 4, synchronize: { descriptor in
                var info = stat()
                flushed.append(fstat(descriptor, &info) == 0 ? Int64(info.st_size) : nil)
                return 0
            })
        } while written < bytes.count
        let failing = TransferID("failing")
        XCTAssertThrowsError(try staging.stageData(bytes, for: failing, from: 0, synchronize: { _ in EIO })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO, "\(error)")
        }

        XCTAssertEqual(flushed, [10])
        let file = staging.dataFile(for: tag.transfer)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.dataFile(for: failing).path))
        let descriptor = open(file.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(StagingDirectory.synchronize(descriptor), 0)
        close(descriptor)
    }

    /// Bytes that can't be staged leave no file, and the write throws the file system's error.
    ///
    /// - Given: a staging directory with mode `0500`, which the app can't write in, and one whose path is a file's
    /// - When:
    ///    - a transfer's bytes are staged in each
    /// - Then:
    ///    - the first throws POSIX's `EACCES`, and the second a Cocoa error from creating the directory; neither leaves
    ///      a data file, and the file in the second's place is as it was
    ///
    func testBytesThatCantBeStagedLeaveNoFile() throws {
        let locked = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try FileManager.default.createDirectory(at: locked.url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.url.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.url.path)
        }
        let blocked = StagingDirectory(scope: .videos, baseDirectory: try makeTemporaryDirectory(for: self))
        try Data("not a directory".utf8).write(to: blocked.url)

        XCTAssertThrowsError(try locked.stageData(objectBytes(100), for: tag.transfer, from: 0)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }
        XCTAssertThrowsError(try blocked.stageData(objectBytes(100), for: tag.transfer, from: 0)) { error in
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain, "\(error)")
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: locked.url.path), [])
        XCTAssertEqual(try Data(contentsOf: blocked.url), Data("not a directory".utf8))
    }

    /// The first step refuses bytes the volume reports no room for before it writes any, so they never fill the device
    /// that the store and the app write to too. It asks the volume once per staging, and a figure it doesn't report
    /// stages as before.
    ///
    /// - Given: a staging directory, and answers for the volume's room that record each ask
    /// - When:
    ///    - 100 bytes are staged with an answer of 99 bytes, then of 100, then of none; then 10 bytes in steps of 4,
    ///      with an answer of none on the first ask and of 0 bytes after
    /// - Then:
    ///    - 99 throws POSIX's `ENOSPC`, and the directory, which the step created, holds nothing; 100 and none each
    ///      stage the 100 bytes in one step; each of those first steps asks once, for 100 bytes in the staging
    ///      directory; the 10 bytes take 3 steps, which ask once in all, and their file holds them
    ///
    func testTheFirstStepRefusesBytesTheVolumeReportsNoRoomFor() throws {
        let staging = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        let bytes = objectBytes(100)
        var asks: [(count: Int64, directory: URL)] = []

        XCTAssertThrowsError(try staging.stageData(bytes, for: tag.transfer, from: 0) { count, directory in
            asks.append((count, directory))
            return 99
        }) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC, "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.url.path), [])
        for answer: Int64? in [100, nil] {
            let written = try staging.stageData(bytes, for: tag.transfer, from: 0) { count, directory in
                asks.append((count, directory))
                return answer
            }
            XCTAssertEqual(written, 100, "\(String(describing: answer))")
            XCTAssertEqual(try Data(contentsOf: staging.dataFile(for: tag.transfer)), bytes)
        }
        XCTAssertEqual(asks.map(\.count), [100, 100, 100])
        XCTAssertEqual(asks.map(\.directory), [staging.url, staging.url, staging.url])

        let small = objectBytes(10)
        let smallTransfer = TransferID("small")
        var smallAsks = 0
        var written = 0
        var steps = 0
        repeat {
            written = try staging.stageData(small, for: smallTransfer, from: written, stepSize: 4) { _, _ in
                smallAsks += 1
                return smallAsks == 1 ? nil : 0
            }
            steps += 1
        } while written < small.count
        XCTAssertEqual(steps, 3)
        XCTAssertEqual(smallAsks, 1)
        XCTAssertEqual(try Data(contentsOf: staging.dataFile(for: smallTransfer)), small)
    }

    /// The volume's room is known on every platform: its free bytes for a count it has room for, and for a count no
    /// volume has, the larger of those and the room it would make by purging, which tvOS and watchOS don't report.
    ///
    /// - Given: a directory that exists
    /// - When:
    ///    - the volume's room is read for 1 byte, then for `Int64.max` bytes
    /// - Then:
    ///    - both figures are known and more than 0, and the second is less than `Int64.max`
    ///
    func testTheVolumesAvailableCapacityIsKnown() throws {
        let directory = try makeTemporaryDirectory(for: self)

        let room = StagingDirectory.availableCapacity(for: 1, in: directory)
        let roomForAll = StagingDirectory.availableCapacity(for: .max, in: directory)

        XCTAssertGreaterThan(try XCTUnwrap(room), 0)
        XCTAssertGreaterThan(try XCTUnwrap(roomForAll), 0)
        XCTAssertLessThan(try XCTUnwrap(roomForAll), .max)
    }

    /// A staging directory's lock has one sole holder at most, which startup cleanup's sweep needs: a directory held by
    /// a lock takes it as it is created, neither of two holders is the sole one, and the other is once one lets go,
    /// for good.
    ///
    /// - Given: two locks of one staging directory, in a base directory that doesn't exist yet
    /// - When:
    ///    - the directory, held by the first, is created; each is asked whether it is the sole holder; the first lets go,
    ///      and the second is asked; then the first is told to take it again, and both are asked
    /// - Then:
    ///    - the lock file is `<hash16>.lock` beside the directory, and a held directory is the same directory; neither
    ///      is the sole holder while both hold it; once the first lets go, the second is, and still is after the first
    ///      is told to take it again, which throws
    ///
    func testAStagingLockHasOneSoleHolderAtMost() throws {
        let base = try makeTemporaryDirectory(for: self).appendingPathComponent("amplify-s3", isDirectory: true)
        let staging = StagingDirectory(scope: .photos, baseDirectory: base)
        let first = StagingLock(file: staging.lockFile)
        let second = StagingLock(file: staging.lockFile)

        try staging.held(by: first).create()

        XCTAssertEqual(staging.lockFile, base.appendingPathComponent("7854079d79d63ca3.lock", isDirectory: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.lockFile.path))
        XCTAssertEqual(staging.held(by: first), staging)
        XCTAssertFalse(second.isSoleHolder())
        XCTAssertFalse(first.isSoleHolder())
        first.release()
        XCTAssertTrue(second.isSoleHolder())
        XCTAssertThrowsError(try first.hold())
        XCTAssertTrue(second.isSoleHolder())
        XCTAssertFalse(first.isSoleHolder())
    }

    /// A directory held by a lock it can't take stages nothing, so no file is left unlocked for another process's
    /// sweep to delete: each staging throws the lock's error before it creates anything.
    ///
    /// - Given: a staging directory held by a lock whose lock file's path is a directory's, so its `open` fails
    /// - When:
    ///    - the directory is created, a transfer's bytes are staged, a finished download's file is moved in, and an
    ///      upload's response body is appended
    /// - Then:
    ///    - each throws POSIX's `EISDIR`; the staging directory doesn't exist, and the download's file is where it was
    ///
    func testAHeldDirectoryStagesNothingWithoutItsLock() throws {
        let unheld = StagingDirectory(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: self))
        try FileManager.default.createDirectory(at: unheld.lockFile, withIntermediateDirectories: true)
        let staging = unheld.held(by: StagingLock(file: unheld.lockFile))
        let downloaded = try makeFile(Data("bytes".utf8))
        let tag = tag

        let attempts: [(name: String, stage: () throws -> Void)] = [
            ("create", { try staging.create() }),
            ("stageData", { _ = try staging.stageData(objectBytes(100), for: tag.transfer, from: 0) }),
            ("stageDownload", { _ = try staging.stageDownload(from: downloaded, for: tag) }),
            ("appendResponseBody", { try staging.appendResponseBody(Data("body".utf8), for: tag) })
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt.stage(), attempt.name) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .EISDIR, "\(attempt.name): \(error)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.url.path))
        XCTAssertEqual(try Data(contentsOf: downloaded), Data("bytes".utf8))
    }

    /// Stages all of `data` for `transfer` a step at a time, as the coordinator's staging does, and returns how many
    /// steps it took.
    private func stageInSteps(_ data: Data, for transfer: TransferID, in staging: StagingDirectory) throws -> Int {
        var written = 0
        var steps = 0
        repeat {
            written = try staging.stageData(data, for: transfer, from: written)
            steps += 1
        } while written < data.count
        return steps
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
