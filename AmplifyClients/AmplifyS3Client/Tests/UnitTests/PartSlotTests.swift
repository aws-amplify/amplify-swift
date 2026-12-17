//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// The coordinator's cap on the parts its multipart uploads run at once, from a part's copy until its task ends, and
/// how it shares the slots between uploads.
final class PartSlotTests: XCTestCase {

    private let mebibyte: Int64 = 1_024 * 1_024

    /// One cap of four parts holds across a coordinator's uploads. A lone upload takes all four slots; once another
    /// wants slots too, each freed slot goes to the upload holding fewest, so they even out.
    ///
    /// - Given: an upload A of six parts, whose parts 1 to 4 run, then an upload B of three parts to the same bucket
    /// - When:
    ///    - A's parts 1, 2, 3 and 4 complete in turn, then B's part 1, then every part left
    /// - Then:
    ///    - B started no part while A held four slots; then the freed slots went to B's part 1 and part 2, while B held
    ///      fewer, to A's parts 5 and 6, once A held fewer, and to B's part 3, the only part left to start; four parts
    ///      ran after each, and both uploads complete
    ///
    func testOneCapHoldsAcrossTwoUploadsAndTheSlotsEvenOut() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreatePerKey()
        harness.scriptComplete()
        let first = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 25 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let second = harness.client.uploadFile(path: .fromString("public/b.mov"), local: try harness.locals.file("b.mov", size: 10 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 4).map { first.partTag($0) }))
        let held = await harness.coordinator.partSlotsHeld
        XCTAssertEqual(held, 4)

        let steps: [(S3Operation<S3UploadResult>, Int, TaskTag)] = [
            (first, 1, second.partTag(1)),
            (first, 2, second.partTag(2)),
            (first, 3, first.partTag(5)),
            (first, 4, first.partTag(6)),
            (second, 1, second.partTag(3))
        ]
        for (operation, part, next) in steps {
            harness.upload(part, of: operation)
            await harness.coordinator.quiesce()
            XCTAssertEqual(harness.transport.madeTags.last, next, "after part \(part) of \(operation.transferID)")
            let running = await harness.coordinator.partSlotsHeld
            XCTAssertEqual(running, 4, "after part \(part) of \(operation.transferID)")
        }
        for part in [5, 6] {
            harness.upload(part, of: first)
        }
        for part in [2, 3] {
            harness.upload(part, of: second)
        }
        _ = try await boundedValue(of: first)
        _ = try await boundedValue(of: second)

        XCTAssertEqual(harness.transport.madeTags.count, 9)
        harness.s3.assertConsumed()
    }

    /// Between uploads that hold equally few slots, a freed slot goes to the one submitted first.
    ///
    /// - Given: an upload A of six parts, whose parts 1 to 4 run, then uploads B and C of three parts each, submitted
    ///   in that order, which hold no slot
    /// - When:
    ///    - A's parts 1, 2 and 3 complete in turn
    /// - Then:
    ///    - the first freed slot goes to B's part 1, since B and C hold none and B came first; the second to C's part 1,
    ///      which holds fewest; the third to A's part 5, since A, B and C hold one each and A came first
    ///
    func testBetweenUploadsHoldingAsFewSlotsTheEarliestSubmittedGetsTheSlot() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreatePerKey()
        harness.scriptAbort()
        let first = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 25 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let second = harness.client.uploadFile(path: .fromString("public/b.mov"), local: try harness.locals.file("b.mov", size: 10 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let third = harness.client.uploadFile(path: .fromString("public/c.mov"), local: try harness.locals.file("c.mov", size: 10 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 4).map { first.partTag($0) }))

        for (part, next) in [(1, second.partTag(1)), (2, third.partTag(1)), (3, first.partTag(5))] {
            harness.upload(part, of: first)
            await harness.coordinator.quiesce()
            XCTAssertEqual(harness.transport.madeTags.last, next, "after A's part \(part)")
        }

        for operation in [first, second, third] {
            operation.cancel()
            _ = try await uploadFailure(of: operation)
        }
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.abortedUploads), ["mpu-a.mov", "mpu-b.mov", "mpu-c.mov"])
        harness.s3.assertConsumed()
    }

    /// A paused upload frees its slots once its stopped tasks end, and another upload takes them; its resume takes the
    /// slots left.
    ///
    /// - Given: an upload A of four parts, whose four tasks run, and an upload B of two parts waiting for a slot
    /// - When:
    ///    - A is paused, then resumed
    /// - Then:
    ///    - once A's stopped tasks end, B's two parts run and A holds no slot; the resume starts A's parts 1 and 2 as
    ///      their second attempts, in the two slots left
    ///
    func testAPausedUploadsSlotsGoToAnotherUpload() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreatePerKey()
        harness.scriptAbort()
        let first = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 15 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let second = harness.client.uploadFile(path: .fromString("public/b.mov"), local: try harness.locals.file("b.mov", size: 5 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 4).map { first.partTag($0) }))

        first.pause()
        await harness.quiesce()
        XCTAssertEqual(first.state, .paused)
        XCTAssertEqual(harness.madeTags(of: second).sorted { $0.part < $1.part }, [second.partTag(1), second.partTag(2)])
        let afterPause = await harness.coordinator.partSlotsHeld
        XCTAssertEqual(afterPause, 2)
        first.resume()
        await harness.quiesce()

        XCTAssertEqual(Set(harness.transport.madeTags.suffix(2)), [first.partTag(1, 2), first.partTag(2, 2)])
        let afterResume = await harness.coordinator.partSlotsHeld
        XCTAssertEqual(afterResume, 4)
        first.cancel()
        second.cancel()
        _ = try await uploadFailure(of: first)
        _ = try await uploadFailure(of: second)
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.abortedUploads), ["mpu-a.mov", "mpu-b.mov"])
        harness.s3.assertConsumed()
    }

    /// A paused upload's stopped tasks that never report their ends free their slots once their 30 s run out (T6), so
    /// another upload's parts don't wait for as long as the pause lasts.
    ///
    /// - Given: an upload A of four parts, whose four tasks run and have finished without reporting it, and an upload
    ///   B of two parts waiting for a slot
    /// - When:
    ///    - A is paused, so its stopped tasks report nothing; then the clock reaches 30 s
    /// - Then:
    ///    - after the pause, B started no part and the wake waits for 30 s; then A holds no slot and stays paused, the
    ///      coordinator keeps none of its stopped tasks, and B's two parts run; both uploads are aborted once cancelled
    ///
    func testAPausedUploadsStopsThatNeverEndFreeTheirSlotsAt30Seconds() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreatePerKey()
        harness.scriptAbort()
        let first = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 15 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let second = harness.client.uploadFile(path: .fromString("public/b.mov"), local: try harness.locals.file("b.mov", size: 5 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 4).map { first.partTag($0) }))
        for part in 1 ... 4 {
            harness.transport.finishWithoutReporting(first.partTag(part))
        }

        first.pause()
        await harness.quiesce()
        XCTAssertEqual(first.state, .paused)
        XCTAssertEqual(harness.madeTags(of: second), [])
        let armed = await waitUntil { harness.clock.deadlines == [seconds(30)] }
        XCTAssertTrue(armed, "\(harness.clock.deadlines)")
        harness.clock.advance(to: seconds(30))
        let started = await waitUntil { harness.madeTags(of: second).count == 2 }
        XCTAssertTrue(started)
        await harness.quiesce()

        XCTAssertEqual(Set(harness.madeTags(of: second)), [second.partTag(1), second.partTag(2)])
        let slots = await harness.coordinator.partSlots(of: first)
        XCTAssertEqual(slots, 0)
        let stopping = await harness.coordinator.stoppingTasks(of: first)
        XCTAssertEqual(stopping, [])
        XCTAssertEqual(first.state, .paused)
        first.cancel()
        second.cancel()
        _ = try await uploadFailure(of: first)
        _ = try await uploadFailure(of: second)
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.abortedUploads), ["mpu-a.mov", "mpu-b.mov"])
        harness.s3.assertConsumed()
    }

    /// After every input the coordinator grants its free part slots, and that pass visits only the uploads that may
    /// want or hold a slot, not every transfer: a one-PUT upload never joins it.
    ///
    /// - Given: an upload A of two parts, whose two tasks run, and 100 uploads of 10 bytes, each one PUT, whose tasks
    ///   run
    /// - When:
    ///    - each PUT's task reports progress, 100 inputs
    /// - Then:
    ///    - the slot pass visited one transfer for each input, A, which still holds two slots and wants none
    ///
    func testTheSlotPassVisitsOnlyTheUploadsThatUseSlots() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreate()
        harness.scriptAbort()
        let multipart = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 5 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), [multipart.partTag(1), multipart.partTag(2)])
        let small = try harness.locals.file("small.txt", holding: objectBytes(10))
        let puts = (0 ..< 100).map { index in
            harness.client.uploadFile(path: .fromString("public/small-\(index).txt"), local: small)
        }
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.transport.madeTags.count, 102)
        let before = await harness.coordinator.partSlotVisits

        for operation in puts {
            let tag = TaskTag(transfer: TransferID(operation.transferID), part: 0, attempt: 1)
            harness.transport.emit(.progress(tag, bytes: 5, total: 10))
        }
        await harness.coordinator.quiesce()

        // A once for each input: the 100 reports, and the barriers `quiesce()` yields. Every transfer would be 10,100.
        let visited = await harness.coordinator.partSlotVisits - before
        XCTAssertGreaterThanOrEqual(visited, 100)
        XCTAssertLessThanOrEqual(visited, 105)
        let held = await harness.coordinator.partSlotsHeld
        XCTAssertEqual(held, 2)
        multipart.cancel()
        puts.forEach { $0.cancel() }
        _ = try await uploadFailure(of: multipart)
        for operation in puts {
            _ = try await uploadFailure(of: operation)
        }
        await harness.coordinator.quiesce()
        XCTAssertEqual(harness.abortedUploads, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A pause drops a part's copy in flight, so its slot goes to another upload at once, before the copy comes back;
    /// the copy is deleted when it does, and the resume copies the part again.
    ///
    /// - Given: an upload A of five parts, whose parts 1 to 4 run, and an upload B of two parts waiting for a slot; the
    ///   coordinator's blocking-I/O queue held, and A's part 1 completed, so its slot went to B's part 1, whose copy
    ///   waits for the queue
    /// - When:
    ///    - B is paused; then the queue is let go; then B is resumed, and A's part 2 completes
    /// - Then:
    ///    - right after the pause, B holds no slot and A holds four, its part 5 being copied; once the queue runs, A's
    ///      part 5's task is made, B made none, and B's copy is gone; after the resume and A's part 2, B's only task is
    ///      its part 1's second attempt; both uploads are aborted once cancelled
    ///
    func testAPauseFreesACopyingPartsSlotForAnotherUpload() async throws {
        let harness = try MultipartUploadHarness(for: self)
        harness.scriptCreatePerKey()
        harness.scriptAbort()
        let first = harness.client.uploadFile(path: .fromString("public/a.mov"), local: try harness.locals.file("a.mov", size: 20 * mebibyte + 1))
        await harness.coordinator.quiesce()
        let second = harness.client.uploadFile(path: .fromString("public/b.mov"), local: try harness.locals.file("b.mov", size: 5 * mebibyte + 1))
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.madeTags), Set((1 ... 4).map { first.partTag($0) }))
        let hold = DispatchSemaphore(value: 0)
        harness.coordinator.blockingIO.queue.async {
            _ = hold.wait(timeout: .now() + 10)
        }
        let steps = await harness.coordinator.wantedCopySteps
        harness.upload(1, of: first)
        // B's copy was told it is wanted, so its step waits for the queue and comes back after the pause.
        let copying = await waitFor { await harness.coordinator.wantedCopySteps == steps + 1 }
        XCTAssertTrue(copying)
        let held = await harness.coordinator.partSlots(of: second)
        XCTAssertEqual(held, 1)

        second.pause()
        // Not `quiesce()`: the copy in flight waits for the held queue.
        await harness.coordinator.barrier()
        let pausedSlots = await harness.coordinator.partSlots(of: second)
        let otherSlots = await harness.coordinator.partSlots(of: first)
        XCTAssertEqual(pausedSlots, 0)
        XCTAssertEqual(otherSlots, 4)
        hold.signal()
        await harness.quiesce()
        await harness.coordinator.blockingIO.flush()

        XCTAssertEqual(harness.transport.madeTags.last, first.partTag(5))
        XCTAssertEqual(harness.madeTags(of: second), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.staging.partFile(for: second.partTag(1)).path))
        second.resume()
        await harness.quiesce()
        harness.upload(2, of: first)
        await harness.quiesce()
        XCTAssertEqual(harness.madeTags(of: second), [second.partTag(1, 2)])

        first.cancel()
        second.cancel()
        _ = try await uploadFailure(of: first)
        _ = try await uploadFailure(of: second)
        await harness.coordinator.quiesce()
        XCTAssertEqual(Set(harness.abortedUploads), ["mpu-a.mov", "mpu-b.mov"])
        harness.s3.assertConsumed()
    }
}

private extension TransferCoordinator {
    /// The part slots `operation`'s upload holds.
    func partSlots(of operation: S3Operation<S3UploadResult>) -> Int {
        transfers[TransferID(operation.transferID)]?.machine.partSlots ?? 0
    }

    /// The stopped tasks of `operation`'s upload whose ends the coordinator still waits for.
    func stoppingTasks(of operation: S3Operation<S3UploadResult>) -> Set<TaskTag> {
        transfers[TransferID(operation.transferID)].map { Set($0.stoppingTasks.keys) } ?? []
    }
}
