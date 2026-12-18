//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferCoordinatorWakeTests: XCTestCase {

    /// A backoff earlier than the armed stall deadline arms the wake again for it, and the replaced wake yields no tick.
    ///
    /// - Given: an upload with a 60 s stall timeout and another without one, both running at 0 s, so the wake task sleeps
    ///   until the first's stall deadline at 50 s
    /// - When:
    ///    - the second upload's task times out, so it backs off for 0.25 s, with a jitter of one half
    ///    - the clock reaches 0.25 s
    /// - Then:
    ///    - the wake is armed for 0.25 s, and the one for 50 s is cancelled and removed from the clock
    ///    - it fires at the backoff, the second upload retries, and the wake is armed for 50 s again; there was one tick,
    ///      and none was stale
    ///
    func testABackoffEarlierThanTheStallDeadlineFiresAtTheBackoff() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let stalling = client.submit(harness.machine(stallTimeout: 60))
        let failing = client.submit(harness.machine())
        let coordinator = stalling.coordinator
        await coordinator.quiesce()
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))
        let armed = await waitUntil { harness.clock.deadlines == [seconds(50)] }
        XCTAssertTrue(armed)

        harness.transport.emit(.completed(failing.tag(), .failure(URLError(.timedOut))))
        await coordinator.barrier()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(0.25))
        let rearmed = await waitUntil { harness.clock.deadlines == [seconds(0.25)] }
        XCTAssertTrue(rearmed, "The wake armed for the stall deadline should be cancelled and its sleep removed")

        harness.clock.advance(to: seconds(0.25))
        let retried = await waitUntil { harness.log.lines(for: failing.id).last == "created 2" }
        XCTAssertTrue(retried)
        await coordinator.quiesce()
        XCTAssertEqual(harness.log.lines(for: failing.id), ["start", "created 1", "completed 1 error -1001", "due", "created 2"])
        XCTAssertEqual(harness.log.lines(for: stalling.id), ["start", "created 1"])
        let ticks = await coordinator.tickCount
        let staleTicks = await coordinator.staleTickCount
        XCTAssertEqual(ticks, 1)
        XCTAssertEqual(staleTicks, 0)
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))
        let asleepForTheStall = await waitUntil { harness.clock.deadlines == [seconds(50)] }
        XCTAssertTrue(asleepForTheStall, "The wake armed after the tick should sleep until the stall deadline")
    }

    /// A pause and a resume while the stall watchdog's window is open wait a full interval before a stall.
    ///
    /// - Given: an upload with a 60 s stall timeout, running from 0 s, whose watchdog opened its 10 s window at 50 s
    /// - When:
    ///    - it is paused and resumed at 55 s, and then makes no progress
    /// - Then:
    ///    - at 60 s the wake armed for the old window's end fires on time and finds nothing due, so it arms itself for
    ///      105 s, and sleeps until then; at 105 s a new window opens, and at 115 s, a full 60 s after the resume, the
    ///      upload fails with `.transfer`, reason `.stall` and a failed final snapshot
    ///
    func testAPauseAndResumeWhileAWindowIsOpenWaitAFullInterval() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(stallTimeout: 60))
        let coordinator = transfer.coordinator
        await coordinator.quiesce()
        harness.clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)

        harness.clock.advance(to: seconds(55))
        transfer.handle.send(.pause)
        transfer.handle.send(.resume)
        await coordinator.quiesce()
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "due", "pause", "resume", "created 2"])

        harness.clock.advance(to: seconds(60))
        let foundNothingDue = await waitFor { await coordinator.wakeDeadline == seconds(105) }
        XCTAssertTrue(foundNothingDue, "The wake armed for the old window's end should find nothing due")
        XCTAssertEqual(transfer.handle.snapshot.state, .inProgress)
        let asleep = await waitUntil { harness.clock.deadlines == [seconds(105)] }
        XCTAssertTrue(asleep, "The wake should sleep until 105 s")
        harness.clock.advance(to: seconds(105))
        let nextWindow = await waitFor { await coordinator.wakeDeadline == seconds(115) }
        XCTAssertTrue(nextWindow)
        XCTAssertEqual(transfer.handle.snapshot.state, .inProgress)

        harness.clock.advance(to: seconds(115))
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected a stall")
        } catch {
            assertS3Error(error, ExpectedS3Error(
                caseName: "transfer",
                description: "The upload made no progress for 60 seconds, so it was stopped.",
                suggestion: "Check the network connection, then upload again. progressStallTimeout sets how long an upload "
                    + "may go without progress while it is sending."
            ))
            XCTAssertEqual(((error as? S3Error)?.underlyingError as? TransferFailure)?.reason, .stall)
        }
        XCTAssertEqual(transfer.handle.snapshot.state, .failed)
        XCTAssertEqual(
            harness.log.lines(for: transfer.id),
            ["start", "created 1", "due", "pause", "resume", "created 2", "due", "due"]
        )
    }

    /// A tick that comes more than a second after the window's end, as after a suspension, opens another window.
    ///
    /// - Given: an upload with a 60 s stall timeout whose watchdog opened its window at 50 s
    /// - When:
    ///    - the clock jumps to 75 s, as if the app had been suspended, and later reaches 85 s
    /// - Then:
    ///    - the late tick opens a window until 85 s instead of failing the upload, and the on-time tick at 85 s fails it
    ///
    func testALateWindowTickOpensAnotherWindow() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(stallTimeout: 60))
        let coordinator = transfer.coordinator
        await coordinator.quiesce()
        harness.clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)

        harness.clock.advance(to: seconds(75))
        let reopened = await waitFor { await coordinator.wakeDeadline == seconds(85) }
        XCTAssertTrue(reopened)
        XCTAssertEqual(transfer.handle.snapshot.state, .inProgress)

        harness.clock.advance(to: seconds(85))
        do {
            _ = try await transfer.handle.value
            XCTFail("Expected a stall")
        } catch {
            XCTAssertEqual(((error as? S3Error)?.underlyingError as? TransferFailure)?.reason, .stall)
        }
    }

    /// Progress moves the stall deadline later without arming the wake again; the early wake then arms it.
    ///
    /// - Given: an upload with a 60 s stall timeout, running from 0 s, so the wake sleeps until 50 s
    /// - When:
    ///    - the task reports progress at 10 s, and the clock reaches 50 s
    /// - Then:
    ///    - the progress left the wake as it was; at 50 s it found nothing due and armed itself for 60 s
    ///
    func testProgressMovesTheDeadlineWithoutArmingTheWakeAgain() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(stallTimeout: 60))
        let coordinator = transfer.coordinator
        await coordinator.quiesce()
        let generation = await coordinator.lastWakeGeneration

        harness.clock.advance(to: seconds(10))
        harness.transport.emit(.progress(transfer.tag(), bytes: 10, total: 100))
        await coordinator.barrier()
        let unchanged = await coordinator.lastWakeGeneration
        XCTAssertEqual(unchanged, generation)
        let wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))

        harness.clock.advance(to: seconds(50))
        let rearmed = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(rearmed)
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1", "progress 1 10"])
        XCTAssertEqual(transfer.handle.snapshot, .inProgress(10))
    }

    /// Progress events scan no deadline, however many transfers there are; the tick scans once for the next deadline.
    ///
    /// - Given: 50 uploads with a 60 s stall timeout, running from 0 s, so the wake sleeps until their stall deadlines
    ///   at 50 s
    /// - When:
    ///    - each upload reports progress 20 times, the last at 20 s, and then the clock reaches 50 s
    /// - Then:
    ///    - the 1,000 progress events scanned no deadline and left the wake armed for 50 s
    ///    - at 50 s one tick found nothing due, scanned once, and armed the wake for the new deadlines at 70 s
    ///
    func testProgressScansNoDeadlines() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfers = (0 ..< 50).map { _ in client.submit(harness.machine(stallTimeout: 60)) }
        let coordinator = try XCTUnwrap(transfers.first).coordinator
        await coordinator.quiesce()
        let scans = await coordinator.wakeScanCount
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))

        for round in 1 ... 20 {
            harness.clock.advance(to: seconds(TimeInterval(round)))
            for transfer in transfers {
                harness.transport.emit(.progress(transfer.tag(), bytes: Int64(round), total: 100))
            }
        }
        await coordinator.barrier()
        var scansAfter = await coordinator.wakeScanCount
        XCTAssertEqual(scansAfter, scans)
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(50))
        XCTAssertEqual(transfers.map(\.handle.snapshot), Array(repeating: .inProgress(20), count: 50))

        harness.clock.advance(to: seconds(50))
        let rearmed = await waitFor { await coordinator.wakeDeadline == seconds(70) }
        XCTAssertTrue(rearmed)
        scansAfter = await coordinator.wakeScanCount
        XCTAssertEqual(scansAfter, scans + 1)
        let ticks = await coordinator.tickCount
        XCTAssertEqual(ticks, 1)
    }

    /// A machine that leaves its deadline at or before the `.due` it was given doesn't make the wake fire again and
    /// again; its next event lets the wake fire for that deadline once more.
    ///
    /// - Given: an upload backing off until 0.25 s whose machine ignores `.due`
    /// - When:
    ///    - the clock reaches 0.25 s, and later the upload gets another event, a resume while not paused
    /// - Then:
    ///    - the wake ticked once and was not armed again; after the event it ticked once more, and again was not armed
    ///
    func testADeadlineAMachineKeptPastItsDueDoesNotRearmTheWake() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(ignoresDue: true))
        let coordinator = transfer.coordinator
        await coordinator.quiesce()
        harness.transport.emit(.completed(transfer.tag(), .failure(URLError(.timedOut))))
        await coordinator.barrier()
        var wakeDeadline = await coordinator.wakeDeadline
        XCTAssertEqual(wakeDeadline, seconds(0.25))

        harness.clock.advance(to: seconds(0.25))
        let ticked = await waitFor { await coordinator.tickCount == 1 }
        XCTAssertTrue(ticked)
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)

        transfer.handle.send(.resume)
        let tickedAgain = await waitFor { await coordinator.tickCount == 2 }
        XCTAssertTrue(tickedAgain)
        await coordinator.barrier()
        wakeDeadline = await coordinator.wakeDeadline
        XCTAssertNil(wakeDeadline)
        let ticks = await coordinator.tickCount
        XCTAssertEqual(ticks, 2)
        XCTAssertEqual(
            harness.log.lines(for: transfer.id),
            ["start", "created 1", "completed 1 error -1001", "due", "resume", "due"]
        )
    }

    /// A tick of a wake that was replaced is ignored, and so is one of a generation never armed.
    ///
    /// - Given: a running upload with a stall timeout, and another upload whose backoff replaced the wake armed for the
    ///   first one's stall deadline
    /// - When:
    ///    - the replaced wake's tick, and a tick of the next generation, arrive long after every deadline
    /// - Then:
    ///    - both count as stale, and no transfer hears of them
    ///
    func testAStaleTickIsIgnored() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(stallTimeout: 60))
        let failing = client.submit(harness.machine())
        await transfer.coordinator.quiesce()
        let replaced = await transfer.coordinator.lastWakeGeneration
        harness.transport.emit(.completed(failing.tag(), .failure(URLError(.timedOut))))
        await transfer.coordinator.barrier()
        let generation = await transfer.coordinator.lastWakeGeneration
        XCTAssertEqual(generation, replaced + 1)

        for stale in [replaced, generation + 1] {
            transfer.coordinator.inbox.yield(.tick(generation: stale, now: seconds(1_000)))
        }
        await transfer.coordinator.barrier()
        let staleTicks = await transfer.coordinator.staleTickCount
        XCTAssertEqual(staleTicks, 2)
        XCTAssertEqual(harness.log.lines(for: transfer.id), ["start", "created 1"])
        XCTAssertEqual(harness.log.lines(for: failing.id), ["start", "created 1", "completed 1 error -1001"])
        XCTAssertEqual(transfer.handle.snapshot.state, .inProgress)
    }
}
