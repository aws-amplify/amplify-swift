//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The coordinator's blocking-I/O queue: work runs there, off the caller's thread, and reads delete what they read.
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
}
