//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The coordinator's blocking-I/O queue: work runs there, off the caller's thread, reads delete what they read, and
/// moves delete what they can't move.
final class BlockingIOTests: XCTestCase {

    /// Work runs on the queue, not on the thread of the task that awaits it.
    ///
    /// - Given: a blocking-I/O queue marked with a queue-specific value
    /// - When:
    ///    - a task runs work on it
    /// - Then:
    ///    - the work saw the queue's value, and the awaiting task doesn't
    ///
    func testWorkRunsOnTheQueue() async throws {
        let io = BlockingIO(label: "com.amazonaws.amplify.storage.test.io")
        let key = DispatchSpecificKey<String>()
        io.queue.setSpecific(key: key, value: "blocking-io")

        let seen = try await io.run { DispatchQueue.getSpecific(key: key) }

        XCTAssertEqual(seen, "blocking-io")
        XCTAssertNil(DispatchQueue.getSpecific(key: key))
    }

    /// A read deletes its file, whether or not it could read it.
    ///
    /// - Given: a file of 100 bytes, and a directory where a file would be, which can't be read as one
    /// - When:
    ///    - each is read and removed
    /// - Then:
    ///    - the first gives its bytes and is gone; the second throws, and is gone too
    ///
    func testReadAndRemoveDeletesTheFileEitherWay() async throws {
        let io = BlockingIO(label: "com.amazonaws.amplify.storage.test.io")
        let files = try StagedFiles(for: self)
        let file = try files.stage(objectBytes(100))
        let unreadable = try files.stageUnreadable()

        let data = try await io.readAndRemove(file)
        do {
            _ = try await io.readAndRemove(unreadable)
            XCTFail("Expected the directory not to be read")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }

        XCTAssertEqual(data, objectBytes(100))
        XCTAssertEqual(files.remaining, [])
    }

    /// A read maps the file rather than copying it, so a large download's bytes stay file-backed, and the mapping keeps
    /// them once the file is deleted.
    ///
    /// - Given: a staged file of 8 MiB
    /// - When:
    ///    - it is read and removed
    /// - Then:
    ///    - the file is gone and the bytes are intact, and the memory region that holds them is backed by a file
    ///
    func testAReadMapsTheFileRatherThanCopyingIt() async throws {
        let io = BlockingIO(label: "com.amazonaws.amplify.storage.test.io")
        let files = try StagedFiles(for: self)
        let bytes = objectBytes(8 * 1_024 * 1_024)
        let file = try files.stage(bytes)

        let data = try await io.readAndRemove(file)

        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(data, bytes)
        let fileBacked = data.withUnsafeBytes { buffer in buffer.baseAddress.flatMap(Self.isFileBacked) }
        XCTAssertEqual(fileBacked, true)
    }

    /// A move puts its file at the destination on the queue, and a file it can't move is deleted.
    ///
    /// - Given: two staged files, a destination in an existing directory and one in a directory that doesn't exist
    /// - When:
    ///    - the first is moved to the first destination, and the second to the second
    /// - Then:
    ///    - the first move gives the file's size and the destination has its bytes; the second throws
    ///      `.missingDirectory`, and both staged files are gone
    ///
    func testMoveOrRemoveDeletesAFileItCantMove() async throws {
        let io = BlockingIO(label: "com.amazonaws.amplify.storage.test.io")
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let moved = try files.stage(objectBytes(100))
        let unmovable = try files.stage(objectBytes(10))

        let size = try await io.moveOrRemove(moved, to: locals.url("photo.jpg"), for: TransferID("download-1"))
        do {
            _ = try await io.moveOrRemove(unmovable, to: locals.directory.appendingPathComponent("missing/photo.jpg"), for: TransferID("download-2"))
            XCTFail("Expected the move to fail")
        } catch {
            XCTAssertEqual(error as? DownloadDestination.Failure, .missingDirectory)
        }

        XCTAssertEqual(size, 100)
        XCTAssertEqual(try Data(contentsOf: locals.url("photo.jpg")), objectBytes(100))
        XCTAssertEqual(files.remaining, [])
        XCTAssertEqual(locals.remaining, ["photo.jpg"])
    }

    /// A move that must wait for its protection class keeps the staged file, which it didn't change, for the next try.
    ///
    /// - Given: a blocking-I/O queue whose moves can't set a class, a local directory reported as `complete`, and a
    ///   staged file reported as `completeUntilFirstUserAuthentication`
    /// - When:
    ///    - the staged file is moved, or removed
    /// - Then:
    ///    - it throws `.protectionUnavailable`, the staged file is still there, and nothing is at the local URL
    ///
    func testAMoveThatMustWaitForProtectionKeepsTheStagedFile() async throws {
        let io = BlockingIO(
            label: "com.amazonaws.amplify.storage.test.io",
            protection: .refusing(directoryClass: .complete, fileClass: .completeUntilFirstUserAuthentication)
        )
        let files = try StagedFiles(for: self)
        let locals = try LocalFiles(for: self)
        let staged = try files.stage(objectBytes(10))

        do {
            _ = try await io.moveOrRemove(staged, to: locals.url("photo.jpg"), for: TransferID("download-1"))
            XCTFail("Expected the move to wait")
        } catch {
            XCTAssertEqual(error as? DownloadDestination.Failure, .protectionUnavailable)
        }

        XCTAssertEqual(files.remaining, [staged.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: staged), objectBytes(10))
        XCTAssertEqual(locals.remaining, [])
    }

    // MARK: - Helpers

    /// Whether the memory region at `address` is backed by a file, as `vm_region_64` reports it; `nil` if it can't
    /// tell.
    private static func isFileBacked(_ address: UnsafeRawPointer) -> Bool? {
        let start = vm_address_t(UInt(bitPattern: address))
        var region = start
        var size: vm_size_t = 0
        var info = vm_region_extended_info_data_t()
        // VM_REGION_EXTENDED_INFO_COUNT, which doesn't import: the info's size in natural_t words.
        var count = mach_msg_type_number_t(MemoryLayout<vm_region_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
        var objectName = mach_port_t()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: Int32.self, capacity: Int(count)) { words in
                vm_region_64(mach_task_self_, &region, &size, VM_REGION_EXTENDED_INFO, words, &count, &objectName)
            }
        }
        guard result == KERN_SUCCESS, region <= start else {
            return nil
        }
        return info.external_pager == 1
    }
}
