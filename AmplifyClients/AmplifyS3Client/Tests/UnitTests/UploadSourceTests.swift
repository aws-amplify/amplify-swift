//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The local file `uploadFile` reads, on the file system: the checks on its URL and on the file, the attributes read
/// from it, and the errors a check fails with.
final class UploadSourceTests: XCTestCase {

    // MARK: - The file

    /// A regular file's size, modification date and inode number are read.
    ///
    /// - Given: a file of 300 bytes whose modification date is set to a known time, with a fraction of a second
    /// - When:
    ///    - it is inspected
    /// - Then:
    ///    - its attributes have the size, 300, the modification date, to the millisecond, and the inode number
    ///      `FileManager` gives as its system file number
    ///
    func testInspectReadsTheSizeAndModificationDate() throws {
        let file = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(300))
        let modified = Date(timeIntervalSince1970: 1_800_000_000.25)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)

        let attributes = try UploadSource.inspect(file)

        XCTAssertEqual(attributes.size, 300)
        XCTAssertEqual(attributes.modificationDate.timeIntervalSince1970, modified.timeIntervalSince1970, accuracy: 0.001)
        let number = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(attributes.inode, try XCTUnwrap(number).uint64Value)
    }

    /// Another file moved into a file's place is another file, though it has the same size and modification date: only
    /// the inode number tells them apart.
    ///
    /// - Given: a file of 300 bytes modified at a known time, inspected; another file of 300 bytes beside it, given the
    ///   same modification date
    /// - When:
    ///    - the second is moved over the first, and the first's URL is inspected again
    /// - Then:
    ///    - the attributes have the same size and modification date, another inode number, and so aren't equal
    ///
    func testAReplacedFileOfTheSameSizeAndDateIsAnotherFile() throws {
        let locals = try LocalFiles(for: self)
        let file = try locals.file("photo.jpg", holding: objectBytes(300))
        let replacement = try locals.file("photo.jpg.new", holding: objectBytes(300))
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        for url in [file, replacement] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let inspected = try UploadSource.inspect(file)

        XCTAssertEqual(rename(replacement.path, file.path), 0, "\(errno)")
        let found = try UploadSource.inspect(file)

        XCTAssertEqual(found.size, inspected.size)
        XCTAssertEqual(found.modificationDate, inspected.modificationDate)
        XCTAssertNotEqual(found.inode, inspected.inode)
        XCTAssertNotEqual(found, inspected)
    }

    /// An empty file is a file to upload, and so is a symbolic link to a file, which is read through.
    ///
    /// - Given: an empty file, and a symbolic link to a file of 64 bytes
    /// - When:
    ///    - each is inspected
    /// - Then:
    ///    - the empty file's size is 0, and the link's attributes are its file's
    ///
    func testAnEmptyFileAndALinkToAFileAreFiles() throws {
        let locals = try LocalFiles(for: self)
        let empty = try locals.file("empty.txt", holding: Data())
        let target = try locals.file("photo.jpg", holding: objectBytes(64))
        let link = locals.url("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(try UploadSource.inspect(empty).size, 0)
        XCTAssertEqual(try UploadSource.inspect(link), try UploadSource.inspect(target))
    }

    /// Nothing at the URL, or a path that goes through a file, is a missing file.
    ///
    /// - Given: a URL with nothing there, and a URL under a file, as if the file were a directory
    /// - When:
    ///    - each is inspected
    /// - Then:
    ///    - each throws `.missing`
    ///
    func testAMissingFileFailsAsMissing() throws {
        let locals = try LocalFiles(for: self)
        let file = try locals.file("photo.jpg", holding: objectBytes(8))

        for url in [locals.url("missing.jpg"), file.appendingPathComponent("inner.jpg", isDirectory: false)] {
            XCTAssertThrowsError(try UploadSource.inspect(url), url.lastPathComponent) { error in
                XCTAssertEqual(error as? UploadSource.Failure, .missing)
            }
        }
    }

    /// A directory, and something else that is not a regular file, such as a named pipe or a socket, are not files to
    /// upload.
    ///
    /// - Given: a directory, named by a file URL with a trailing slash and by one without, a named pipe, and a
    ///   Unix-domain socket, where its path fits in a socket address, as the macOS temporary directory's does
    /// - When:
    ///    - each is inspected
    /// - Then:
    ///    - the directory throws `.directory` for both URLs, and the pipe and the socket `.notAFile`, from their
    ///      `stat`: an open of the socket, which `open(2)` refuses, would make it a file the app can't read
    ///
    func testADirectoryOrANamedPipeIsNotAFile() throws {
        let locals = try LocalFiles(for: self)
        let path = locals.url("photos").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        let pipe = locals.url("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let socket = locals.url("socket")
        let hasSocket = try bindSocket(at: socket)

        for directory in [URL(fileURLWithPath: path, isDirectory: true), URL(fileURLWithPath: path, isDirectory: false)] {
            XCTAssertThrowsError(try UploadSource.inspect(directory), directory.absoluteString) { error in
                XCTAssertEqual(error as? UploadSource.Failure, .directory)
            }
        }
        XCTAssertThrowsError(try UploadSource.inspect(pipe)) { error in
            XCTAssertEqual(error as? UploadSource.Failure, .notAFile)
        }
        if hasSocket {
            XCTAssertThrowsError(try UploadSource.inspect(socket)) { error in
                XCTAssertEqual(error as? UploadSource.Failure, .notAFile, "\(error)")
            }
        }
    }

    /// Opening a file for reading doesn't wait for a writer, so a named pipe that takes a file's place between its
    /// `stat` and its open can't hold the blocking-I/O queue.
    ///
    /// - Given: a named pipe with no writer
    /// - When:
    ///    - it is opened for reading, on another thread
    /// - Then:
    ///    - the open returns at once, without an error
    ///
    func testOpeningANamedPipeDoesNotWaitForAWriter() throws {
        let pipe = try LocalFiles(for: self).url("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let opened = expectation(description: "The pipe was opened")

        DispatchQueue.global().async {
            do {
                try UploadSource.openForReading(pipe)
            } catch {
                XCTFail("The open failed: \(error)")
            }
            opened.fulfill()
        }

        wait(for: [opened], timeout: 2)
        // On a regression the open still waits: a writer lets it go. Without a waiting reader this fails, harmlessly.
        close(open(pipe.path, O_WRONLY | O_NONBLOCK))
    }

    /// A file that is gone by the time it is opened is missing, as one gone at its `stat` is, not a file the app can't
    /// read.
    ///
    /// - Given: a URL with nothing there, and a URL under a file, as if the file were a directory
    /// - When:
    ///    - each is opened for reading, as the inspection does after its `stat`
    /// - Then:
    ///    - each throws `.missing`, which maps to "The file to upload is missing."
    ///
    func testAFileGoneBeforeItsOpenIsMissing() throws {
        let locals = try LocalFiles(for: self)
        let file = try locals.file("photo.jpg", holding: objectBytes(8))

        for url in [locals.url("missing.jpg"), file.appendingPathComponent("inner.jpg", isDirectory: false)] {
            XCTAssertThrowsError(try UploadSource.openForReading(url), url.lastPathComponent) { error in
                XCTAssertEqual(error as? UploadSource.Failure, .missing, "\(error)")
                XCTAssertEqual(UploadSource.failure(error).errorDescription, "The file to upload is missing.")
            }
        }
    }

    /// A file the app can't open for reading fails with the file system's error.
    ///
    /// - Given: a file whose permissions were then made 000
    /// - When:
    ///    - it is inspected
    /// - Then:
    ///    - it throws POSIX's `EACCES`
    ///
    func testAFileTheAppCantReadFailsWithTheFileSystemsError() throws {
        let file = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(8))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }

        XCTAssertThrowsError(try UploadSource.inspect(file)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }
    }

    /// A file under a directory the app can't search fails with the file system's error, not as missing.
    ///
    /// - Given: a file in a directory whose permissions were then made 000
    /// - When:
    ///    - it is inspected
    /// - Then:
    ///    - it throws POSIX's `EACCES`, not `.missing`
    ///
    func testAFileInADirectoryTheAppCantSearchIsNotReportedMissing() throws {
        let locked = try LocalFiles(for: self).url("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let file = locked.appendingPathComponent("photo.jpg", isDirectory: false)
        try objectBytes(8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }

        XCTAssertThrowsError(try UploadSource.inspect(file)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
        }
    }

    /// The attributes are read as the inspection reads them, without opening the file, so a file the app can't open now
    /// still has them; a missing file or a directory fails as the inspection does.
    ///
    /// - Given: a file of 8 bytes whose permissions were then made 000, a URL with nothing there, and a directory
    /// - When:
    ///    - the attributes of each are read
    /// - Then:
    ///    - the file's are its size and modification date, though inspecting it throws; the others throw `.missing` and
    ///      `.directory`
    ///
    func testTheAttributesAreReadWithoutOpeningTheFile() throws {
        let locals = try LocalFiles(for: self)
        let file = try locals.file("photo.jpg", holding: objectBytes(8))
        let readable = try UploadSource.inspect(file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }

        XCTAssertEqual(try UploadSource.attributes(of: file), readable)
        XCTAssertThrowsError(try UploadSource.inspect(file))
        XCTAssertThrowsError(try UploadSource.attributes(of: locals.url("missing.jpg"))) { error in
            XCTAssertEqual(error as? UploadSource.Failure, .missing)
        }
        XCTAssertThrowsError(try UploadSource.attributes(of: locals.directory)) { error in
            XCTAssertEqual(error as? UploadSource.Failure, .directory)
        }
    }

    /// The blocking-I/O queue inspects a file as `UploadSource` does.
    ///
    /// - Given: a file of 10 bytes, and a URL with nothing there
    /// - When:
    ///    - the coordinator's queue inspects each
    /// - Then:
    ///    - the first gives its size, and the second throws `.missing`
    ///
    func testTheBlockingIOQueueInspectsAFile() async throws {
        let blockingIO = BlockingIO(label: "com.amazonaws.amplify.storage.test.io")
        let locals = try LocalFiles(for: self)
        let file = try locals.file("photo.jpg", holding: objectBytes(10))

        let attributes = try await blockingIO.inspect(file)
        do {
            _ = try await blockingIO.inspect(locals.url("missing.jpg"))
            XCTFail("Expected the file to be missing")
        } catch {
            XCTAssertEqual(error as? UploadSource.Failure, .missing)
        }

        XCTAssertEqual(attributes.size, 10)
    }

    // MARK: - A part's copy

    /// A part's copy holds exactly its slice of the file, copied a step at a time, each step at its place, and replaces
    /// a longer file already at its URL; an empty slice is an empty file.
    ///
    /// - Given: a file of 2.5 MiB and 7 bytes in a pattern whose period divides no mebibyte, a file of 2 MiB already
    ///   where the first copy goes, and the file's attributes
    /// - When:
    ///    - its slices from 0 of 1 MiB and 3 bytes, from there of 1.5 MiB and 4 bytes, and from its end of no bytes are
    ///      copied in steps of 1 MiB, and the second slice again in one step of the default size
    /// - Then:
    ///    - each copy holds just its slice's bytes, the first two together the whole file, and the third is empty; they
    ///      took 2, 2 and 1 steps of 1 MiB, and 1 step of the default size
    ///
    func testACopyHoldsItsSliceOfTheFile() throws {
        let locals = try LocalFiles(for: self)
        let mebibyte = 1_024 * 1_024
        let bytes = offsetPattern(5 * mebibyte / 2 + 7)
        let file = try locals.file("video.mov", holding: bytes)
        let attributes = try UploadSource.inspect(file)
        let first = try locals.file("part-1", holding: Data(repeating: 0xff, count: 2 * mebibyte))
        let slices: [(Int, Int, URL, Int64, Int)] = [
            (0, mebibyte + 3, first, Int64(mebibyte), 2),
            (mebibyte + 3, 3 * mebibyte / 2 + 4, locals.url("part-2"), Int64(mebibyte), 2),
            (bytes.count, 0, locals.url("part-3"), Int64(mebibyte), 1),
            (mebibyte + 3, 3 * mebibyte / 2 + 4, locals.url("part-2-default"), UploadSource.copyStepSize, 1)
        ]

        for (offset, length, copy, stepSize, expectedSteps) in slices {
            let slice = MultipartUploadMachine.PartSlice(source: file, offset: Int64(offset), length: Int64(length), attributes: attributes)
            let steps = try copyInSteps(slice, to: copy, stepSize: stepSize)

            XCTAssertEqual(try Data(contentsOf: copy), bytes.subdata(in: offset ..< offset + length), "from \(offset)")
            XCTAssertEqual(steps, expectedSteps, "from \(offset), in steps of \(stepSize)")
        }
    }

    /// Each step of a copy adds its bytes after the last step's, and only the last checks the file's attributes: a file
    /// that changes between steps fails the last, and a copy whose staged file went between steps fails as the staging
    /// directory's, and neither leaves a file.
    ///
    /// - Given: a file of 3 MiB in a pattern whose period divides no mebibyte, and its attributes
    /// - When:
    ///    - its copy runs one step of 1 MiB, and then a second; then a new copy runs one step, the file's date changes,
    ///      and it runs on; then a third copy runs one step, its staged file is deleted, and it runs on
    /// - Then:
    ///    - the first copy holds 1 MiB, then 2 MiB, of the file's first bytes; the second throws `.changed` at its last
    ///      step, and the third a `StagingFailure` of `ENOENT` at its second; neither left a file
    ///
    func testACopysStepsGoOnFromTheLastAndOnlyTheLastChecksTheFile() throws {
        let locals = try LocalFiles(for: self)
        let mebibyte: Int64 = 1_024 * 1_024
        let bytes = offsetPattern(Int(3 * mebibyte))
        let file = try locals.file("video.mov", holding: bytes)
        let attributes = try UploadSource.inspect(file)
        let slice = MultipartUploadMachine.PartSlice(source: file, offset: 0, length: 3 * mebibyte, attributes: attributes)

        let copy = locals.url("part-1")
        XCTAssertEqual(try UploadSource.copyStep(of: slice, from: 0, to: copy, stepSize: mebibyte), mebibyte)
        XCTAssertEqual(try Data(contentsOf: copy), bytes.prefix(Int(mebibyte)))
        XCTAssertEqual(try UploadSource.copyStep(of: slice, from: mebibyte, to: copy, stepSize: mebibyte), 2 * mebibyte)
        XCTAssertEqual(try Data(contentsOf: copy), bytes.prefix(Int(2 * mebibyte)))

        let changed = locals.url("part-2")
        _ = try UploadSource.copyStep(of: slice, from: 0, to: changed, stepSize: mebibyte)
        try FileManager.default.setAttributes(
            [.modificationDate: attributes.modificationDate.addingTimeInterval(60)],
            ofItemAtPath: file.path
        )
        XCTAssertEqual(try UploadSource.copyStep(of: slice, from: mebibyte, to: changed, stepSize: mebibyte), 2 * mebibyte)
        XCTAssertThrowsError(try UploadSource.copyStep(of: slice, from: 2 * mebibyte, to: changed, stepSize: mebibyte)) { error in
            XCTAssertEqual(error as? UploadSource.Failure, .changed, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: changed.path))

        let gone = locals.url("part-3")
        _ = try UploadSource.copyStep(of: slice, from: 0, to: gone, stepSize: mebibyte)
        try FileManager.default.removeItem(at: gone)
        XCTAssertThrowsError(try UploadSource.copyStep(of: slice, from: mebibyte, to: gone, stepSize: mebibyte)) { error in
            let underlying = (error as? UploadSource.StagingFailure)?.underlying as? POSIXError
            XCTAssertEqual(underlying?.code, .ENOENT, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
    }

    /// A copy of a file that changed since the upload started fails with `.changed`, and leaves no file: one with
    /// another modification date, one that ends before the slice does, and another file of the same size and
    /// modification date moved into its place, which would mix two files in one object. A missing file fails as
    /// missing, and a directory as one.
    ///
    /// - Given: a file of 100 bytes and its attributes; the same file with a later modification date; a file truncated
    ///   to 50 bytes since; a file over which another of 100 bytes, given the same modification date, was moved; and
    ///   URLs with nothing, and a directory, there
    /// - When:
    ///    - each is copied, the first three as their whole 100 bytes
    /// - Then:
    ///    - the changed, the truncated and the replaced files throw `.changed`, the missing one `.missing` and the
    ///      directory `.directory`; no copy is left
    ///
    func testACopyOfAFileThatChangedFailsAndLeavesNoFile() throws {
        let locals = try LocalFiles(for: self)
        let touched = try locals.file("touched.mov", holding: objectBytes(100))
        let original = try UploadSource.inspect(touched)
        try FileManager.default.setAttributes(
            [.modificationDate: original.modificationDate.addingTimeInterval(60)],
            ofItemAtPath: touched.path
        )
        let truncated = try locals.file("truncated.mov", holding: objectBytes(100))
        let full = try UploadSource.inspect(truncated)
        try FileHandle(forWritingTo: truncated).truncate(atOffset: 50)
        let replaced = try locals.file("replaced.mov", holding: objectBytes(100))
        let replacement = try locals.file("replaced.mov.new", holding: objectBytes(100))
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        for url in [replaced, replacement] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        let first = try UploadSource.inspect(replaced)
        XCTAssertEqual(rename(replacement.path, replaced.path), 0, "\(errno)")
        let directory = locals.url("photos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let cases: [(URL, UploadSource.Attributes, UploadSource.Failure)] = [
            (touched, original, .changed),
            (truncated, full, .changed),
            (replaced, first, .changed),
            (locals.url("missing.mov"), original, .missing),
            (directory, original, .directory)
        ]

        for (source, attributes, failure) in cases {
            let copy = locals.url("\(source.lastPathComponent).part")
            let slice = MultipartUploadMachine.PartSlice(source: source, offset: 0, length: 100, attributes: attributes)
            XCTAssertThrowsError(try copyInSteps(slice, to: copy), source.lastPathComponent) { error in
                XCTAssertEqual(error as? UploadSource.Failure, failure, "\(error)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), source.lastPathComponent)
        }
    }

    // MARK: - The URL

    /// A local URL that can't name a file to read is `.validation`, before the file is looked at; a file URL with an
    /// absolute path passes, a directory's too, since the file system tells a directory.
    ///
    /// - Given: an `https` URL, a `file:` URL with a relative path, a file's URL, and a directory's file URL
    /// - When:
    ///    - each is checked
    /// - Then:
    ///    - the first two are `.validation` with their own texts, and the last two pass, though nothing is there
    ///
    func testTheURLChecks() throws {
        let cases: [(URL, String, String)] = [
            (
                try XCTUnwrap(URL(string: "https://example.com/photo.jpg")),
                "The local URL is not a file URL.",
                "Pass the file URL of the file to upload, such as "
                    + "FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
            ),
            (
                try XCTUnwrap(URL(string: "file:photo.jpg")),
                "The local URL's path is not absolute.",
                "Pass a file URL with an absolute path, such as "
                    + "FileManager.default.temporaryDirectory.appendingPathComponent(\"photo.jpg\")."
            )
        ]

        for (url, description, suggestion) in cases {
            guard let error = UploadSource.validate(url) else {
                XCTFail("Expected \(description)")
                continue
            }
            assertValidation(error, description, suggestion: suggestion)
        }
        let missing = "/tmp/missing-\(UUID().uuidString)"
        XCTAssertNil(UploadSource.validate(URL(fileURLWithPath: missing + ".jpg", isDirectory: false)))
        XCTAssertNil(UploadSource.validate(URL(fileURLWithPath: missing, isDirectory: true)))
    }

    // MARK: - The errors

    /// Each failure is `.localFile` with its own texts, which name no path; the file system's error stays underneath,
    /// and an `S3Error` passes through.
    ///
    /// - Given: the four failures, POSIX's `EACCES`, and an `S3Error`
    /// - When:
    ///    - each is mapped
    /// - Then:
    ///    - a missing file has the texts of one the session refuses; a directory, a file that isn't a regular file, a
    ///      file that changed and the `EACCES`, which is underneath, have theirs; the `S3Error` is unchanged
    ///
    func testEachFailuresTexts() {
        let cases: [(Error, ExpectedS3Error)] = [
            (UploadSource.Failure.missing, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload is missing.",
                suggestion: "Check that the file exists, then start the upload again."
            )),
            (UploadSource.Failure.directory, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL is a directory, which can't be uploaded.",
                suggestion: "Pass the URL of a file, then start the upload again."
            )),
            (UploadSource.Failure.notAFile, ExpectedS3Error(
                caseName: "localFile",
                description: "The local URL is not a regular file.",
                suggestion: "Pass the URL of a regular file, such as one the app wrote, then start the upload again."
            )),
            (UploadSource.Failure.changed, ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload changed after the upload started.",
                suggestion: "Start the upload again once nothing is writing to the file."
            )),
            (POSIXError(.EACCES), ExpectedS3Error(
                caseName: "localFile",
                description: "The file to upload could not be read.",
                suggestion: "Check that the app can read the file, and that its protection lets it be read when the upload "
                    + "runs, then start the upload again."
            ))
        ]

        for (error, expected) in cases {
            assertS3Error(UploadSource.failure(error), expected)
        }
        XCTAssertEqual((UploadSource.failure(POSIXError(.EACCES)).underlyingError as? POSIXError)?.code, .EACCES)
        let passed = UploadSource.failure(TransferCoordinator.stoppedTransfers)
        XCTAssertEqual(passed.errorDescription, TransferCoordinator.stoppedTransfers.errorDescription)
    }

    /// A part's copy that fails has the texts of the file's failures, but the staged copy's failures have texts of
    /// their own, with the error underneath: about free storage when the device had none, and otherwise to start the
    /// upload again.
    ///
    /// - Given: POSIX's `ENOSPC` and `EDQUOT` and Cocoa's out-of-space error, each bare and as a `StagingFailure`;
    ///   POSIX's `EACCES`, `EROFS` and `EIO` and Cocoa's no-permission error as `StagingFailure`s; and the four failures,
    ///   POSIX's `EACCES` and an `S3Error`, bare
    /// - When:
    ///    - each is mapped as a copy's failure
    /// - Then:
    ///    - the out-of-storage errors are `.localFile` about the staging directory and free storage, the other staging
    ///      failures `.localFile` about the staging directory and starting again, each with its error underneath; the
    ///      rest are as `failure(_:)` maps them
    ///
    func testAFailedCopyHasTheFilesTextsOrTheStagingDirectorys() throws {
        let description = "A part of the file to upload could not be copied into the transfer's staging directory."
        let storage = ExpectedS3Error(
            caseName: "localFile",
            description: description,
            suggestion: "Check that the device has free storage, then start the upload again."
        )
        let staging = ExpectedS3Error(caseName: "localFile", description: description, suggestion: "Start the upload again.")
        let outOfStorage: [Error] = [POSIXError(.ENOSPC), POSIXError(.EDQUOT), CocoaError(.fileWriteOutOfSpace)]
        let otherStaging: [Error] = [POSIXError(.EACCES), POSIXError(.EROFS), POSIXError(.EIO), CocoaError(.fileWriteNoPermission)]
        let cases: [(Error, Error, ExpectedS3Error)] = outOfStorage.map { ($0, $0, storage) }
            + outOfStorage.map { (UploadSource.StagingFailure(underlying: $0), $0, storage) }
            + otherStaging.map { (UploadSource.StagingFailure(underlying: $0), $0, staging) }
        for (error, cause, expected) in cases {
            let mapped = UploadSource.copyFailure(error)
            assertS3Error(mapped, expected)
            let underlying = try XCTUnwrap(mapped.underlyingError) as NSError
            XCTAssertEqual(underlying.domain, (cause as NSError).domain, "\(error)")
            XCTAssertEqual(underlying.code, (cause as NSError).code, "\(error)")
        }
        let others: [Error] = [
            UploadSource.Failure.missing, UploadSource.Failure.directory, UploadSource.Failure.notAFile,
            UploadSource.Failure.changed, POSIXError(.EACCES), TransferCoordinator.stoppedTransfers
        ]
        for error in others {
            let expected = UploadSource.failure(error)
            assertS3Error(UploadSource.copyFailure(error), ExpectedS3Error(
                caseName: expected.caseName,
                description: expected.errorDescription,
                suggestion: expected.recoverySuggestion
            ))
        }
    }

    /// URLSession's errors for a file it couldn't send have the texts the inspection gives the same problem, with the
    /// URL error underneath; its other errors aren't the file's.
    ///
    /// - Given: URLSession's errors for a missing file, a directory and a file it can't read; a network failure; and
    ///   POSIX's `EACCES`
    /// - When:
    ///    - each is mapped as a send failure
    /// - Then:
    ///    - the first three are `.localFile` with the texts of `.missing`, `.directory` and `EACCES`, each with its URL
    ///      error underneath; the network failure and the POSIX error are not mapped
    ///
    func testURLSessionsFileErrorsHaveTheInspectionsTexts() {
        let cases: [(URLError.Code, Error)] = [
            (.fileDoesNotExist, UploadSource.Failure.missing),
            (.fileIsDirectory, UploadSource.Failure.directory),
            (.noPermissionsToReadFile, POSIXError(.EACCES))
        ]

        for (code, inspected) in cases {
            guard let mapped = UploadSource.sendFailure(URLError(code)) else {
                XCTFail("Expected \(code.rawValue) to be the file's")
                continue
            }
            let expected = UploadSource.failure(inspected)
            assertS3Error(mapped, ExpectedS3Error(
                caseName: "localFile",
                description: expected.errorDescription,
                suggestion: expected.recoverySuggestion
            ))
            XCTAssertEqual((mapped.underlyingError as? URLError)?.code, code)
        }
        XCTAssertNil(UploadSource.sendFailure(URLError(.notConnectedToInternet)))
        XCTAssertNil(UploadSource.sendFailure(POSIXError(.EACCES)))
    }

    /// `uploadData`'s file, and a part's copy of it, are the client's copies of the data, which the app never had, so
    /// their failures have texts of their own, which name that copy and suggest only starting again. The error stays
    /// underneath, but a check's; an `S3Error` passes through, but for the session's refusal of a missing file.
    ///
    /// - Given: the four failures and POSIX's `EACCES`, as an inspection or a part's copy throws them; URLSession's three
    ///   errors for a file it can't send, the session's refusal of a missing file, a network failure and POSIX's
    ///   `EACCES`, as a send throws them; a part's copy that found no storage; and an `S3Error`
    /// - When:
    ///    - each is mapped for `uploadData`
    /// - Then:
    ///    - a missing file, a directory, something that isn't a regular file, URLSession's missing file and directory,
    ///      and the refusal are "The client's copy of the data to upload is missing."; a changed file changed after the
    ///      upload started; `EACCES` and URLSession's unreadable file could not be read; each with "Start the upload
    ///      again."; the network failure and the send's `EACCES` aren't the file's; the copy that found no storage has
    ///      the data's copy text and the free-storage suggestion; the `S3Error` is unchanged
    ///
    func testUploadDatasFailuresHaveTheTextsOfTheClientsCopy() {
        let missing = "The client's copy of the data to upload is missing."
        let unreadable = "The client's copy of the data to upload could not be read."
        let checked: [(Error, String, Int?)] = [
            (UploadSource.Failure.missing, missing, nil),
            (UploadSource.Failure.directory, missing, nil),
            (UploadSource.Failure.notAFile, missing, nil),
            (UploadSource.Failure.changed, "The client's copy of the data to upload changed after the upload started.", nil),
            (POSIXError(.EACCES), unreadable, Int(EACCES))
        ]
        let sent: [(Error, String, Int?)] = [
            (URLError(.fileDoesNotExist), missing, NSURLErrorFileDoesNotExist),
            (URLError(.fileIsDirectory), missing, NSURLErrorFileIsDirectory),
            (URLError(.noPermissionsToReadFile), unreadable, NSURLErrorNoPermissionsToReadFile),
            (LiveSession.missingUploadFile, missing, nil)
        ]
        var mapped: [(S3Error, String, Int?)] = []
        for (error, description, code) in checked {
            mapped.append((UploadSource.failure(error, of: .uploadData), description, code))
            mapped.append((UploadSource.copyFailure(error, of: .uploadData), description, code))
        }
        for (error, description, code) in sent {
            if let failure = UploadSource.sendFailure(error, of: .uploadData) {
                mapped.append((failure, description, code))
            }
        }

        XCTAssertEqual(mapped.count, 2 * checked.count + sent.count)
        for (error, description, code) in mapped {
            assertS3Error(error, ExpectedS3Error(caseName: "localFile", description: description, suggestion: "Start the upload again."))
            XCTAssertEqual((error.underlyingError as NSError?)?.code, code, description)
        }
        XCTAssertNil(UploadSource.sendFailure(URLError(.notConnectedToInternet), of: .uploadData))
        XCTAssertNil(UploadSource.sendFailure(POSIXError(.EACCES), of: .uploadData))
        assertS3Error(UploadSource.copyFailure(POSIXError(.ENOSPC), of: .uploadData), ExpectedS3Error(
            caseName: "localFile",
            description: "A part of the data to upload could not be copied into the transfer's staging directory.",
            suggestion: "Check that the device has free storage, then start the upload again."
        ))
        let passed = UploadSource.failure(TransferCoordinator.stoppedTransfers, of: .uploadData)
        XCTAssertEqual(passed.errorDescription, TransferCoordinator.stoppedTransfers.errorDescription)
    }

    // MARK: - Helpers

    /// Copies all of `slice` to `file` a step at a time, as the coordinator's copy does, and returns how many steps it
    /// took.
    private func copyInSteps(
        _ slice: MultipartUploadMachine.PartSlice,
        to file: URL,
        stepSize: Int64 = UploadSource.copyStepSize
    ) throws -> Int {
        var copied: Int64 = 0
        var steps = 0
        repeat {
            copied = try UploadSource.copyStep(of: slice, from: copied, to: file, stepSize: stepSize)
            steps += 1
        } while copied < slice.length
        return steps
    }

    /// Binds a Unix-domain socket at `url`, closed when the test ends; `false`, binding nothing, if the path doesn't
    /// fit in a socket address, as a simulator's temporary directory's doesn't.
    private func bindSocket(at url: URL) throws -> Bool {
        var address = sockaddr_un()
        let path = Array(url.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return false
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        addTeardownBlock { close(descriptor) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }
}
