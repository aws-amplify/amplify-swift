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
            XCTAssertEqual(harness.transport.madeTags.last, next, "after part \(part) of \(operation.transferId)")
            let running = await harness.coordinator.partSlotsHeld
            XCTAssertEqual(running, 4, "after part \(part) of \(operation.transferId)")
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
}
