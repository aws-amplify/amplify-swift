//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The local file `downloadFile` writes, on the file system: the checks on its URL, the move of a staged download
/// there, on one volume and across volumes, and the errors a move fails with.
final class DownloadDestinationTests: XCTestCase {
    /// The transfer the moves and copies are for, whose ID names a copy across volumes.
    private let download = TransferID("download-1")

    // MARK: - The move

    /// A move puts the staged file at the local URL and gives its size.
    ///
    /// - Given: a staged file of 300 bytes, and a local URL in an existing directory with no file there
    /// - When:
    ///    - it is moved there
    /// - Then:
    ///    - the move returns 300, the local file has the bytes, and the staged file is gone
    ///
    func testAMovePutsTheFileThereAndGivesItsSize() throws {
        let staged = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let file = try staged.stage(objectBytes(300))

        let size = try DownloadDestination.move(file, to: local, for: download)

        XCTAssertEqual(size, 300)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(300))
        XCTAssertEqual(staged.remaining, [])
    }

    /// A file at the local URL is replaced.
    ///
    /// - Given: a local file holding other bytes, and a staged file
    /// - When:
    ///    - the staged file is moved there
    /// - Then:
    ///    - the local file has the staged bytes, and its directory holds nothing else
    ///
    func testAFileThereIsReplaced() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)

        _ = try DownloadDestination.move(staged.stage(objectBytes(64)), to: local, for: download)

        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A directory at the local URL is never replaced, and what it holds is left alone.
    ///
    /// - Given: a directory with a file in it where the local file would go, reached through a URL that doesn't say it
    ///   is a directory's
    /// - When:
    ///    - a staged file is moved there
    /// - Then:
    ///    - the move throws `.directory`, the directory and its file are as they were, and the staged file is still
    ///      there, for the blocking-I/O queue to delete
    ///
    func testADirectoryThereIsNeverReplaced() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let directory = locals.url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: directory.appendingPathComponent("kept.jpg"))
        let file = try staged.stage(objectBytes(64))

        XCTAssertThrowsError(try DownloadDestination.move(file, to: URL(fileURLWithPath: directory.path, isDirectory: false), for: download)) { error in
            XCTAssertEqual(error as? DownloadDestination.Failure, .directory)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["kept.jpg"])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("kept.jpg")), Data("kept".utf8))
        XCTAssertEqual(staged.remaining.count, 1)
    }

    /// A symbolic link at the local URL is replaced, as `rename` replaces it, even one to a directory, which is left
    /// alone, with what it holds; across volumes too.
    ///
    /// - Given: a directory with a file in it, and two symbolic links to it where local files would go
    /// - When:
    ///    - a staged file is moved to the first, and another to the second with a rename that fails with `EXDEV`, as
    ///      one to another volume does
    /// - Then:
    ///    - each link is now a regular file with its staged bytes; the directory and its file are as they were, and no
    ///      staged file is left
    ///
    func testASymbolicLinkToADirectoryIsReplaced() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let directory = locals.url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: directory.appendingPathComponent("kept.jpg"))
        let links = [locals.url("latest"), locals.url("previous")]
        for link in links {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        }

        _ = try DownloadDestination.move(staged.stage(objectBytes(64)), to: links[0], for: download)
        _ = try DownloadDestination.move(staged.stage(objectBytes(32)), to: links[1], for: download, rename: { _, _ in
            throw POSIXError(.EXDEV)
        })

        for (link, size) in zip(links, [64, 32]) {
            let type = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
            XCTAssertEqual(type, .typeRegular, link.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: link), objectBytes(size), link.lastPathComponent)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["kept.jpg"])
        XCTAssertEqual(locals.remaining, ["latest", "photos", "previous"])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A local URL whose directory doesn't exist can't be written.
    ///
    /// - Given: a local URL in a directory that doesn't exist, and one in a directory inside it
    /// - When:
    ///    - a staged file is moved to each
    /// - Then:
    ///    - each move throws `.missingDirectory`, and creates nothing
    ///
    func testAMissingDirectoryFailsTheMove() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let destinations = [
            locals.directory.appendingPathComponent("missing/photo.jpg", isDirectory: false),
            locals.directory.appendingPathComponent("missing/inner/photo.jpg", isDirectory: false)
        ]

        for destination in destinations {
            XCTAssertThrowsError(try DownloadDestination.move(staged.stage(objectBytes(8)), to: destination, for: download)) { error in
                XCTAssertEqual(error as? DownloadDestination.Failure, .missingDirectory, "\(destination.path)")
            }
        }

        XCTAssertEqual(locals.remaining, [])
    }

    /// A local URL whose directory is a file, or is in one, can't be written, and the move says so rather than calling
    /// the directory missing.
    ///
    /// - Given: a file, and local URLs "in" it and in a directory "in" it
    /// - When:
    ///    - a staged file is moved to each
    /// - Then:
    ///    - each move throws `.notADirectory`, and the file is as it was
    ///
    func testAFileWhereTheDirectoryShouldBeFailsTheMove() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let file = locals.url("notes.txt")
        try Data("notes".utf8).write(to: file)
        let destinations = [
            file.appendingPathComponent("photo.jpg", isDirectory: false),
            file.appendingPathComponent("inner/photo.jpg", isDirectory: false)
        ]

        for destination in destinations {
            XCTAssertThrowsError(try DownloadDestination.move(staged.stage(objectBytes(8)), to: destination, for: download)) { error in
                XCTAssertEqual(error as? DownloadDestination.Failure, .notADirectory, "\(destination.path)")
            }
        }

        XCTAssertEqual(locals.remaining, ["notes.txt"])
        XCTAssertEqual(try Data(contentsOf: file), Data("notes".utf8))
    }

    /// A directory that exists but that the app can't search is not reported as missing: the move fails with the file
    /// system's error, which the download's error carries.
    ///
    /// - Given: a local URL in a directory that exists, inside one whose permissions were then made 000
    /// - When:
    ///    - a staged file is moved there
    /// - Then:
    ///    - the move throws POSIX's `EACCES`, not `.missingDirectory`, and it maps to the general `.localFile`, with the
    ///      `EACCES` underneath
    ///
    func testADirectoryTheAppCantSearchIsNotReportedMissing() throws {
        let staged = try StagedFiles(for: self)
        let locked = try LocalFiles(for: self).url("locked")
        let inner = locked.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        let local = inner.appendingPathComponent("photo.jpg", isDirectory: false)

        XCTAssertThrowsError(try DownloadDestination.move(staged.stage(objectBytes(8)), to: local, for: download)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
            let mapped = DownloadDestination.failure(error)
            XCTAssertEqual(mapped.caseName, "localFile")
            XCTAssertEqual(mapped.errorDescription, "The downloaded file could not be moved to the local URL.")
            XCTAssertEqual((mapped.underlyingError as? POSIXError)?.code, .EACCES)
        }
    }

    /// A directory the app can't write in fails the move with the file system's error, and a file there stays as it
    /// was.
    ///
    /// - Given: a local file in a directory whose permissions were then made read-only
    /// - When:
    ///    - a staged file is moved there
    /// - Then:
    ///    - the move throws POSIX's `EACCES`, and the local file still has its bytes
    ///
    func testAnUnwritableDirectoryFailsTheMoveAndKeepsTheFileThere() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locals.directory.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locals.directory.path)
        }

        XCTAssertThrowsError(try DownloadDestination.move(staged.stage(objectBytes(8)), to: local, for: download)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: local), Data("old photo".utf8))
    }

    /// The moved file is backed up, as a file the app writes is, though it was excluded from backup where it was staged:
    /// the move clears its flag.
    ///
    /// - Given: a staged file excluded from backup, the test's own flag, in a directory excluded from backup, as the
    ///   staging directory is; both flags have settled, since macOS may set them asynchronously
    /// - When:
    ///    - it is moved to a local URL
    /// - Then:
    ///    - the local file reads as backed up, within 10 seconds
    ///
    func testTheMovedFileIsBackedUp() async throws {
        let staged = try StagedFiles(for: self)
        try excludeFromBackup(staged.directory)
        let file = try staged.stage(objectBytes(8))
        try excludeFromBackup(file)
        let settled = await waitUntil {
            ((try? isExcludedFromBackup(staged.directory)) ?? false) && ((try? isExcludedFromBackup(file)) ?? false)
        }
        XCTAssertTrue(settled, "The flags didn't settle")
        let local = try LocalFiles(for: self).url("photo.jpg")

        _ = try DownloadDestination.move(file, to: local, for: download)

        let backedUp = await waitUntil { (try? isExcludedFromBackup(local)) == false }
        XCTAssertTrue(backedUp, "The moved file is still excluded from backup")
    }

    #if !os(macOS)
    /// The moved file has its new directory's protection class, not the staged file's.
    ///
    /// - Given: a local directory and a staged file given different protection classes
    /// - When:
    ///    - the staged file is moved there
    /// - Then:
    ///    - the local file has the directory's protection class; where the file system doesn't keep the two classes
    ///      apart, as a simulator may not, the test is skipped
    ///
    func testTheMovedFileHasItsDirectorysProtectionClass() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let file = try staged.stage(objectBytes(8))
        try? (locals.directory as NSURL).setResourceValue(URLFileProtection.complete, forKey: .fileProtectionKey)
        try? (file as NSURL).setResourceValue(URLFileProtection.completeUntilFirstUserAuthentication, forKey: .fileProtectionKey)
        guard let expected = try protectionClass(of: locals.directory), try protectionClass(of: file) != expected else {
            throw XCTSkip("The file system doesn't keep the directory's and the staged file's protection classes apart.")
        }
        let local = locals.url("photo.jpg")

        _ = try DownloadDestination.move(file, to: local, for: download)

        XCTAssertEqual(try protectionClass(of: local), expected)
    }
    #endif

    /// On every platform, the move gives the staged file its new directory's class before it is moved: it asks the
    /// directory, not the file or the local URL, and sets the class once, on the staged file, while nothing is at the
    /// local URL yet.
    ///
    /// - Given: classes that report `complete` for the local file's directory and
    ///   `completeUntilFirstUserAuthentication` for any other URL, and record each set
    /// - When:
    ///    - a staged file is moved to a local URL with no file there
    /// - Then:
    ///    - exactly one class was set: `complete`, on the staged file, while nothing was at the local URL; the move
    ///      returns the size, and the local file has the bytes
    ///
    func testTheStagedFileTakesItsDirectorysClassBeforeItIsMoved() throws {
        let staged = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let file = try staged.stage(objectBytes(8))
        let sets = Locked<[ProtectionSet]>([])
        let recording = DownloadDestination.ProtectionClasses.recording(
            sets,
            local: local,
            directoryClass: .complete,
            otherClass: .completeUntilFirstUserAuthentication
        )

        let size = try DownloadDestination.move(file, to: local, for: download, protection: recording)

        XCTAssertEqual(sets.value, [ProtectionSet(protection: .complete, path: file.path, localExisted: false)])
        XCTAssertEqual(size, 8)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(8))
    }

    // MARK: - A class the file can't take yet

    /// A move that can't give the staged file its directory's stricter class changes nothing: the staged file stays
    /// for the next try, and a file at the local URL keeps its bytes. A file whose class can't be read waits too.
    ///
    /// - Given: a local file holding other bytes, in a directory reported as `complete`; every class set refused, as
    ///   while the device is locked; and two staged files, one reported as `completeUntilFirstUserAuthentication` and
    ///   one whose class can't be read
    /// - When:
    ///    - each staged file is moved there
    /// - Then:
    ///    - each move throws `.protectionUnavailable`; the local file still has its bytes and nothing is beside it, and
    ///      both staged files are still there
    ///
    func testAFileThatCantTakeItsDirectorysStricterClassIsNotMoved() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)

        for fileClass in [URLFileProtection.completeUntilFirstUserAuthentication, nil] {
            let locked = DownloadDestination.ProtectionClasses.refusing(directoryClass: .complete, fileClass: fileClass)
            XCTAssertThrowsError(try DownloadDestination.move(staged.stage(objectBytes(8)), to: local, for: download, protection: locked)) { error in
                XCTAssertEqual(error as? DownloadDestination.Failure, .protectionUnavailable, "\(String(describing: fileClass))")
            }
        }

        XCTAssertEqual(try Data(contentsOf: local), Data("old photo".utf8))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining.count, 2)
    }

    /// A class that can't be set doesn't stop the move when the file's own class is at least as strong as its
    /// directory's.
    ///
    /// - Given: a local directory reported as having no protection, a staged file reported as
    ///   `completeUntilFirstUserAuthentication`, and every class set refused
    /// - When:
    ///    - the staged file is moved to a local URL there
    /// - Then:
    ///    - the move returns the file's size, the local file has the bytes, and the staged file is gone
    ///
    func testAClassThatCantBeSetButWouldntWeakenTheFileDoesntStopTheMove() throws {
        let staged = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let refusing = DownloadDestination.ProtectionClasses.refusing(
            directoryClass: URLFileProtection.none,
            fileClass: .completeUntilFirstUserAuthentication
        )

        let size = try DownloadDestination.move(staged.stage(objectBytes(8)), to: local, for: download, protection: refusing)

        XCTAssertEqual(size, 8)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(8))
        XCTAssertEqual(staged.remaining, [])
    }

    /// A directory whose protection class can't be read leaves the file with its own class, and says so in a warning
    /// that names no path; the move goes on.
    ///
    /// - Given: classes whose read of the local file's directory throws, and that count their sets
    /// - When:
    ///    - a staged file is moved to a local URL there
    /// - Then:
    ///    - the move returns the size and the local file has the bytes; no class was set, and the warning was logged
    ///      once
    ///
    func testADirectoryClassThatCantBeReadIsSkippedWithAWarning() throws {
        let sink = RecordingLogSink.shared
        let warning = "warn AmplifyS3Client: Could not read the protection class of a downloaded file's directory."
        let warnings = sink.recorded.count(where: { $0 == warning })
        let staged = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        let sets = Locked(0)
        let unreadable = DownloadDestination.ProtectionClasses(
            classOf: { url in
                guard !url.hasDirectoryPath else {
                    throw CocoaError(.fileReadUnknown)
                }
                return .completeUntilFirstUserAuthentication
            },
            set: { _, _ in sets.update { $0 += 1 } }
        )

        let size = try DownloadDestination.move(staged.stage(objectBytes(8)), to: local, for: download, protection: unreadable)

        XCTAssertEqual(size, 8)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(8))
        XCTAssertEqual(sets.value, 0)
        XCTAssertEqual(sink.recorded.count(where: { $0 == warning }), warnings + 1)
    }

    /// A file the download replaces keeps its stronger protection class: the new file takes the stronger of its
    /// directory's class and the replaced file's, so a download never leaves the app's file less protected than it was.
    ///
    /// - Given: a local file reported as `complete` in a directory reported as `completeUntilFirstUserAuthentication`,
    ///   another reported as having no protection in a directory reported as `complete`, and classes that record each
    ///   set
    /// - When:
    ///    - a staged file is moved over each
    /// - Then:
    ///    - each staged file had one class set, `complete`, before it was moved, and each local file has its bytes
    ///
    func testAReplacedFilesStrongerClassIsKept() throws {
        let staged = try StagedFiles(for: self)
        let strong = try LocalFiles(for: self).url("strong.jpg")
        let weak = try LocalFiles(for: self).url("weak.jpg")
        try Data("old".utf8).write(to: strong)
        try Data("old".utf8).write(to: weak)
        let reported: [String: URLFileProtection] = [
            strong.deletingLastPathComponent().path: .completeUntilFirstUserAuthentication,
            strong.path: .complete,
            weak.deletingLastPathComponent().path: .complete,
            weak.path: URLFileProtection.none
        ]
        let sets = Locked<[ProtectionSet]>([])
        let recording = DownloadDestination.ProtectionClasses(
            classOf: { reported[$0.path] ?? .completeUntilFirstUserAuthentication },
            set: { protection, url in
                sets.update { $0.append(ProtectionSet(protection: protection, path: url.path, localExisted: true)) }
            }
        )
        let files = try [staged.stage(objectBytes(8)), staged.stage(objectBytes(16))]

        for (file, local) in zip(files, [strong, weak]) {
            _ = try DownloadDestination.move(file, to: local, for: download, protection: recording)
        }

        XCTAssertEqual(sets.value, files.map { ProtectionSet(protection: .complete, path: $0.path, localExisted: true) })
        XCTAssertEqual(try Data(contentsOf: strong), objectBytes(8))
        XCTAssertEqual(try Data(contentsOf: weak), objectBytes(16))
    }

    /// The classes rank from none to `complete`, and a class the client doesn't know ranks above them all, so a move
    /// never treats one it can't compare as weaker than its file's.
    ///
    /// - Given: the four classes, from weakest to strongest, and one with an unknown name
    /// - When:
    ///    - each is ranked
    /// - Then:
    ///    - the ranks rise in that order
    ///
    func testProtectionClassesRankFromNoneToComplete() {
        let classes: [URLFileProtection] = [
            .none, .completeUntilFirstUserAuthentication, .completeUnlessOpen, .complete,
            URLFileProtection(rawValue: "NSFileProtectionFromTheFuture")
        ]

        let ranks = classes.map(DownloadDestination.strength(of:))

        XCTAssertEqual(ranks, ranks.sorted())
        XCTAssertEqual(Set(ranks).count, classes.count)
    }

    // MARK: - Across volumes

    /// A move that `rename` can't make, because the local file is on another volume, copies the file there instead.
    ///
    /// - Given: a local file holding other bytes, and a rename that fails with POSIX's `EXDEV`, as one to another volume
    ///   does
    /// - When:
    ///    - a staged file is moved there
    /// - Then:
    ///    - the rename was tried once, and the move returns the size; the local file has the staged bytes and nothing
    ///      else is beside it, and the staged file is gone
    ///
    func testAMoveToAnotherVolumeCopiesTheFile() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        var renames = 0

        let size = try DownloadDestination.move(staged.stage(objectBytes(64)), to: local, for: download, rename: { _, _ in
            renames += 1
            throw POSIXError(.EXDEV)
        })

        XCTAssertEqual(renames, 1)
        XCTAssertEqual(size, 64)
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A copy across volumes replaces a leftover copy of its transfer, as a killed copy leaves, at the same name.
    ///
    /// - Given: a local file holding other bytes and, beside it, the transfer's copy name holding 5 stale bytes
    /// - When:
    ///    - a staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - the local file has the staged bytes, its directory holds only the local file, and the staged file is gone
    ///
    func testACopyAcrossVolumesReplacesALeftoverCopyOfItsTransfer() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        try Data("stale".utf8).write(to: DownloadDestination.crossVolumeCopy(of: download, beside: local))

        try DownloadDestination.copy(staged.stage(objectBytes(64)), to: local, for: download)

        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A copy across volumes is named after its transfer, hidden, in the local file's directory, whatever the transfer's
    /// ID holds.
    ///
    /// - Given: the transfer IDs "download-1", "a/../b" and "../../etc"
    /// - When:
    ///    - each one's copy beside a local file is named
    /// - Then:
    ///    - each is in the local file's directory, starts with "." and ends with ".download"; "download-1"'s is
    ///      `.download-1.download`
    ///
    func testACrossVolumeCopysNameStaysInTheLocalFilesDirectory() throws {
        let local = try LocalFiles(for: self).url("photo.jpg")
        let directory = local.deletingLastPathComponent().standardizedFileURL.path

        for id in ["download-1", "a/../b", "../../etc"] {
            let copy = DownloadDestination.crossVolumeCopy(of: TransferID(id), beside: local)

            XCTAssertEqual(copy.deletingLastPathComponent().standardizedFileURL.path, directory, id)
            XCTAssertTrue(copy.lastPathComponent.hasPrefix("."), "\(id): \(copy.lastPathComponent)")
            XCTAssertTrue(copy.lastPathComponent.hasSuffix(".download"), "\(id): \(copy.lastPathComponent)")
        }
        XCTAssertEqual(DownloadDestination.crossVolumeCopy(of: download, beside: local).lastPathComponent, ".download-1.download")
    }

    /// A copy across volumes never deletes a directory at its name, or what it holds: the copy fails, and both stay.
    ///
    /// - Given: a local file holding other bytes and, at the transfer's copy name beside it, a directory with a file in it
    /// - When:
    ///    - a staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - the copy throws; the directory and its file are as they were, the local file has its bytes, and the staged
    ///      file is still there, for the blocking-I/O queue to delete
    ///
    func testACopyLeavesADirectoryAtItsNameAlone() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        let leftover = DownloadDestination.crossVolumeCopy(of: download, beside: local)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: leftover.appendingPathComponent("kept.jpg"))
        let file = try staged.stage(objectBytes(8))

        XCTAssertThrowsError(try DownloadDestination.copy(file, to: local, for: download))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: leftover.path), ["kept.jpg"])
        XCTAssertEqual(try Data(contentsOf: local), Data("old photo".utf8))
        XCTAssertEqual(staged.remaining.count, 1)
    }

    /// Across volumes, where `rename` can't move the file, a copy beside the local file replaces a file there, and the
    /// staged file is deleted.
    ///
    /// - Given: a local file holding other bytes, and a staged file
    /// - When:
    ///    - the staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - the local file has the staged bytes, its directory holds nothing else, and the staged file is gone
    ///
    func testACopyAcrossVolumesReplacesAFileThere() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)

        try DownloadDestination.copy(staged.stage(objectBytes(64)), to: local, for: download)

        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A copy across volumes never replaces a directory, and deletes its copy: the rename over the local file refuses a
    /// directory there, even one that appears while it copies.
    ///
    /// - Given: a directory with a file in it where the local file would go, reached through a URL that doesn't say it
    ///   is a directory's
    /// - When:
    ///    - a staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - the copy throws `.directory`; the directory and its file are as they were, nothing is beside them, and the
    ///      staged file is still there, for the blocking-I/O queue to delete
    ///
    func testACopyAcrossVolumesNeverReplacesADirectory() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let directory = locals.url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: directory.appendingPathComponent("kept.jpg"))
        let file = try staged.stage(objectBytes(64))

        XCTAssertThrowsError(try DownloadDestination.copy(file, to: URL(fileURLWithPath: directory.path, isDirectory: false), for: download)) { error in
            XCTAssertEqual(error as? DownloadDestination.Failure, .directory)
        }

        XCTAssertEqual(locals.remaining, ["photos"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["kept.jpg"])
        XCTAssertEqual(staged.remaining.count, 1)
    }

    /// A copy across volumes that fails leaves the file at the local URL as it was, and no copy beside it: the part it
    /// copied is deleted, and the staged file stays, for the blocking-I/O queue to delete.
    ///
    /// - Given: a local file holding other bytes, and copies that write part of the file beside it and then fail with
    ///   POSIX's `ENOSPC`, as on a full volume
    /// - When:
    ///    - a staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - the copy throws `ENOSPC`, and nothing was tried in a scratch directory; the part was copied to the
    ///      transfer's copy name, and is gone: the local file still has its bytes and nothing is beside it; the staged
    ///      file is still there
    ///
    func testAFailedCopyAcrossVolumesLeavesTheFileThereAsItWas() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        let file = try staged.stage(objectBytes(64))
        var partial: URL?
        var scratchAsked = false

        XCTAssertThrowsError(try DownloadDestination.copy(
            file,
            to: local,
            for: download,
            copyItem: { source, target in
                try Data(contentsOf: source).prefix(10).write(to: target)
                partial = target
                throw POSIXError(.ENOSPC)
            },
            scratchDirectory: { _ in
                scratchAsked = true
                return nil
            }
        )) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC, "\(error)")
        }

        XCTAssertFalse(scratchAsked)
        XCTAssertEqual(partial, DownloadDestination.crossVolumeCopy(of: download, beside: local))
        XCTAssertEqual(try Data(contentsOf: local), Data("old photo".utf8))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [file.lastPathComponent])
    }

    // MARK: - A copy refused beside the local file

    /// A copy across volumes that the app may not make beside the local file, as the App Sandbox refuses one beside a
    /// file the user picked, is made in a scratch directory on that volume, renamed over the local file from there, and
    /// the scratch directory is deleted.
    ///
    /// - Given: a local file holding other bytes; copies refused for permission into its directory, and made anywhere
    ///   else; and scratch directories made under the test's own directory
    /// - When:
    ///    - a staged file is copied there, as a move to another volume does
    /// - Then:
    ///    - one scratch directory was asked for, for the local file; the local file has the staged bytes and nothing is
    ///      beside it; the scratch directory and the staged file are gone
    ///
    func testACopyRefusedBesideTheLocalFileIsMadeInTheScratchDirectory() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        let scratches = try makeTemporaryDirectory(for: self)
        var asked: [URL] = []
        var made: [URL] = []

        try DownloadDestination.copy(
            staged.stage(objectBytes(64)),
            to: local,
            for: download,
            copyItem: refusingBeside(local),
            scratchDirectory: { destination in
                asked.append(destination)
                let scratch = scratches.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                made.append(scratch)
                return scratch
            }
        )

        XCTAssertEqual(asked, [local])
        XCTAssertEqual(try Data(contentsOf: local), objectBytes(64))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratches.path), [])
        XCTAssertEqual(staged.remaining, [])
    }

    /// A copy refused beside the local file, with no scratch directory to make it in, fails with the refusal and
    /// changes nothing.
    ///
    /// - Given: a local file holding other bytes, copies refused for permission into its directory, and no scratch
    ///   directory
    /// - When:
    ///    - a staged file is copied there
    /// - Then:
    ///    - the copy throws the refusal; the local file has its bytes and nothing is beside it, and the staged file is
    ///      still there, for the blocking-I/O queue to delete
    ///
    func testACopyRefusedBesideTheLocalFileWithNoScratchDirectoryFails() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let local = locals.url("photo.jpg")
        try Data("old photo".utf8).write(to: local)
        let file = try staged.stage(objectBytes(8))

        XCTAssertThrowsError(try DownloadDestination.copy(
            file,
            to: local,
            for: download,
            copyItem: refusingBeside(local),
            scratchDirectory: { _ in nil }
        )) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: local), Data("old photo".utf8))
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
        XCTAssertEqual(staged.remaining, [file.lastPathComponent])
    }

    /// A copy beside the local file that fails for another reason than a refusal, such as a full volume, isn't tried
    /// anywhere else.
    ///
    /// - Given: copies that fail with POSIX's `ENOSPC`, and a scratch directory provider that counts its calls
    /// - When:
    ///    - a staged file is copied beside a local file
    /// - Then:
    ///    - the copy throws `ENOSPC`, and no scratch directory was asked for
    ///
    func testACopyThatFailsForAnotherReasonIsNotTriedElsewhere() throws {
        let staged = try StagedFiles(for: self)
        let local = try LocalFiles(for: self).url("photo.jpg")
        var asked = 0

        XCTAssertThrowsError(try DownloadDestination.copy(
            staged.stage(objectBytes(8)),
            to: local,
            for: download,
            copyItem: { _, _ in throw POSIXError(.ENOSPC) },
            scratchDirectory: { _ in
                asked += 1
                return nil
            }
        )) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC, "\(error)")
        }

        XCTAssertEqual(asked, 0)
    }

    /// A copy in the scratch directory that fails deletes the scratch directory, and leaves the local URL as it was.
    ///
    /// - Given: a directory, with a file in it, where the local file would go; copies refused for permission into its
    ///   directory; and a scratch directory under the test's own directory
    /// - When:
    ///    - a staged file is copied there
    /// - Then:
    ///    - the copy throws `.directory`, as the rename over a directory does; the scratch directory is gone, and the
    ///      directory at the local URL holds its file
    ///
    func testAFailedCopyInTheScratchDirectoryDeletesIt() throws {
        let staged = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let directory = locals.url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: directory.appendingPathComponent("kept.jpg"))
        let local = URL(fileURLWithPath: directory.path, isDirectory: false)
        let scratch = try makeTemporaryDirectory(for: self).appendingPathComponent("scratch", isDirectory: true)

        XCTAssertThrowsError(try DownloadDestination.copy(
            staged.stage(objectBytes(8)),
            to: local,
            for: download,
            copyItem: refusingBeside(local),
            scratchDirectory: { _ in
                try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                return scratch
            }
        )) { error in
            XCTAssertEqual(error as? DownloadDestination.Failure, .directory, "\(error)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["kept.jpg"])
        XCTAssertEqual(locals.remaining, ["photos"])
    }

    /// The scratch directory the client makes for a refused copy is a new directory on the local file's volume, beside
    /// none of its files.
    ///
    /// - Given: a local URL in a directory
    /// - When:
    ///    - the client makes a scratch directory for it
    /// - Then:
    ///    - it exists, is a directory other than the local file's, and is on the same volume
    ///
    func testTheReplacementDirectoryIsOnTheLocalFilesVolume() throws {
        let local = try LocalFiles(for: self).url("photo.jpg")
        let directory = local.deletingLastPathComponent()

        let scratch = try XCTUnwrap(DownloadDestination.replacementDirectory(for: local))
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertNotEqual(scratch.standardizedFileURL.path, directory.standardizedFileURL.path)
        let volumes = try [scratch, directory].map { try XCTUnwrap($0.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) }
        XCTAssertTrue(volumes[0].isEqual(volumes[1]))
    }

    /// Copies the App Sandbox would refuse into `local`'s directory, as beside a file the user picked, with Cocoa's
    /// no-permission error over `EPERM`; copies anywhere else are made.
    private func refusingBeside(_ local: URL) -> (URL, URL) throws -> Void {
        let directory = local.deletingLastPathComponent().standardizedFileURL.path
        return { source, target in
            guard target.deletingLastPathComponent().standardizedFileURL.path != directory else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSUnderlyingErrorKey: POSIXError(.EPERM)])
            }
            try FileManager.default.copyItem(at: source, to: target)
        }
    }

    // MARK: - The URL and the errors

    /// Only a file URL with an absolute path that isn't a directory's can be a download's local file.
    ///
    /// - Given: an `https` URL, two file URLs with relative paths, a directory's file URL, and a file's
    /// - When:
    ///    - each is checked
    /// - Then:
    ///    - all but the last are `.validation`, with texts that name no URL, and the file's passes
    ///
    func testTheLocalURLMustBeAFilesURL() throws {
        let directory = URL(fileURLWithPath: try LocalFiles(for: self).directory.path, isDirectory: true)

        let notFile = try XCTUnwrap(DownloadDestination.validate(XCTUnwrap(URL(string: "https://example.com/photo.jpg"))))
        let relative = try ["file:photo.jpg", "file:photos/photo.jpg"].map { text in
            try XCTUnwrap(DownloadDestination.validate(XCTUnwrap(URL(string: text))), text)
        }
        let ofDirectory = try XCTUnwrap(DownloadDestination.validate(directory))

        assertValidation(
            notFile,
            "The local URL is not a file URL.",
            suggestion: "Pass a file URL, such as FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
        )
        for error in relative {
            assertValidation(
                error,
                "The local URL's path is not absolute.",
                suggestion: "Pass a file URL with an absolute path, such as "
                    + "FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
            )
        }
        assertValidation(
            ofDirectory,
            "The local URL names a directory.",
            suggestion: "Pass the URL of the file to write, such as directory.appendingPathComponent(\"photo.jpg\")."
        )
        for error in [notFile, ofDirectory] + relative {
            XCTAssertFalse(error.errorDescription.contains("example.com"))
            XCTAssertFalse(error.errorDescription.contains("photo"))
            XCTAssertFalse(error.errorDescription.contains(directory.lastPathComponent))
        }
        XCTAssertNil(DownloadDestination.validate(directory.appendingPathComponent("photo.jpg", isDirectory: false)))
    }

    /// A failed move is `.localFile`, with texts that name no path; the file system's own error stays underneath, and
    /// an `S3Error` passes through.
    ///
    /// - Given: the failures the move names, a POSIX error, and an `S3Error`
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - the missing directory, the file where the directory should be, the directory and the protection class the
    ///      file can't take yet have their own texts, the POSIX error the general one with it underneath, and the
    ///      `S3Error` is unchanged
    ///
    func testFailuresAreLocalFileErrors() {
        assertS3Error(DownloadDestination.failure(DownloadDestination.Failure.missingDirectory), ExpectedS3Error(
            caseName: "localFile",
            description: "The local URL's directory does not exist.",
            suggestion: "Create the directory, or pass a local URL in one that exists, then start the download again."
        ))
        assertS3Error(DownloadDestination.failure(DownloadDestination.Failure.notADirectory), ExpectedS3Error(
            caseName: "localFile",
            description: "The local URL's directory is not a directory.",
            suggestion: "Pass a local URL in a directory that exists, then start the download again."
        ))
        assertS3Error(DownloadDestination.failure(DownloadDestination.Failure.directory), ExpectedS3Error(
            caseName: "localFile",
            description: "The local URL is a directory, which a download doesn't replace.",
            suggestion: "Pass the URL of a file to write, then start the download again."
        ))
        assertS3Error(DownloadDestination.failure(DownloadDestination.Failure.protectionUnavailable), ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded file could not be given its directory's protection class.",
            suggestion: "Unlock the device, then start the download again."
        ))
        let denied = DownloadDestination.failure(POSIXError(.EACCES))
        assertS3Error(denied, ExpectedS3Error(
            caseName: "localFile",
            description: "The downloaded file could not be moved to the local URL.",
            suggestion: "Check that the app can write there, and that the device has free storage, then start the download "
                + "again."
        ))
        XCTAssertEqual((denied.underlyingError as? POSIXError)?.code, .EACCES)
        let stopped = DownloadDestination.failure(TransferCoordinator.stoppedTransfers)
        XCTAssertEqual(stopped.errorDescription, TransferCoordinator.stoppedTransfers.errorDescription)
        XCTAssertEqual(stopped.caseName, "unknown")
    }
}
