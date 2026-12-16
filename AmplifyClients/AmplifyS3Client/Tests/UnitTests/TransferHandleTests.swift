//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferHandleTests: XCTestCase {

    /// Of many `finish` calls exactly one wins, and every waiter and stream sees its result.
    ///
    /// - Given: a handle with 8 tasks awaiting `value` and 2 progress streams, each consumed by its own task
    /// - When:
    ///    - 64 tasks call `finish`, each with its own value and final snapshot; they race only on a multi-threaded
    ///      pool, and under the strict pool they run one at a time
    /// - Then:
    ///    - exactly one call returns `true` and no waiter is kept; every waiter, a later waiter and the latest snapshot
    ///      have the winner's result, and each stream ends with the winner's final snapshot
    ///
    func testExactlyOneOfManyRacingFinishesWins() async throws {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        let waiters = (0 ..< 8).map { _ in Task { try await handle.value } }
        let streams = (0 ..< 2).map { _ in startRecording(handle.progress()) }
        let ready = await waitUntil {
            handle.waiterCount == 8 && streams.allSatisfy { recorder, _ in recorder.snapshots == [.waiting] }
        }
        XCTAssertTrue(ready)

        let winners = await withTaskGroup(of: Int?.self) { group in
            for index in 0 ..< 64 {
                group.addTask {
                    let final = S3TransferProgress(transferredBytes: Int64(index), totalBytes: 64, state: .completed)
                    return handle.finish(.success(index), final: final) ? index : nil
                }
            }
            var winners: [Int] = []
            for await winner in group {
                if let winner {
                    winners.append(winner)
                }
            }
            return winners
        }

        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(handle.waiterCount, 0)
        let winner = try XCTUnwrap(winners.first)
        let final = S3TransferProgress(transferredBytes: Int64(winner), totalBytes: 64, state: .completed)
        for waiter in waiters {
            let value = try await bounded { try await waiter.value }
            XCTAssertEqual(value, winner)
        }
        let late = try await bounded { try await handle.value }
        XCTAssertEqual(late, winner)
        XCTAssertEqual(handle.snapshot, final)
        let ended = await waitForAllToEnd(streams)
        XCTAssertTrue(ended)
        for (recorder, _) in streams {
            XCTAssertEqual(recorder.snapshots, [.waiting, final])
        }
    }

    /// Of 64 `finish` calls racing on threads, exactly one wins, round after round.
    ///
    /// - Given: 100 rounds, each with a new handle
    /// - When:
    ///    - `DispatchQueue.concurrentPerform` makes 64 `finish` calls, on threads the strict pool doesn't limit, each
    ///      no sooner than a start time the round shares, so the threads' first calls overlap
    /// - Then:
    ///    - exactly one call returns `true` in every round
    ///
    func testExactlyOneOfManyFinishesOnThreadsWins() {
        for _ in 0 ..< 100 {
            let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
            let winners = Counter()
            let start = DispatchTime.now().uptimeNanoseconds + 200_000
            // Threads, not tasks: under the test plan's strict pool, tasks would run one after another.
            DispatchQueue.concurrentPerform(iterations: 64) { index in
                while DispatchTime.now().uptimeNanoseconds < start {}
                if handle.finish(.success(index), final: .completed) {
                    winners.increment()
                }
            }
            guard winners.value == 1 else {
                return XCTFail("\(winners.value) calls won")
            }
        }
    }

    /// A cancelled waiter stops waiting, and the transfer and the other waiters carry on.
    ///
    /// - Given: two tasks awaiting a handle's `value`
    /// - When:
    ///    - one of them is cancelled, and later the handle finishes
    /// - Then:
    ///    - the cancelled one throws `CancellationError`, no command is sent and the handle is not finished; the other
    ///      gets the result when it arrives, and no waiter is kept
    ///
    func testACancelledWaiterThrowsWhileTheTransferContinues() async throws {
        let control = RecordingTransferControl()
        let handle = TransferHandle<Int>(id: .new(), initial: .inProgress(40), control: control)
        let cancelled = Task { try await handle.value }
        let other = Task { try await handle.value }
        let waiting = await waitUntil { handle.waiterCount == 2 }
        XCTAssertTrue(waiting)

        cancelled.cancel()
        do {
            _ = try await bounded { try await cancelled.value }
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(handle.waiterCount, 1)
        XCTAssertEqual(handle.snapshot, .inProgress(40))
        XCTAssertTrue(control.commands.isEmpty)

        XCTAssertTrue(handle.finish(.success(7), final: .completed))
        XCTAssertEqual(handle.waiterCount, 0)
        let value = try await bounded { try await other.value }
        XCTAssertEqual(value, 7)
    }

    /// A waiter whose task is cancelled just after the result arrives still gets it: `finish` has already resumed it.
    ///
    /// - Given: a task awaiting a handle's `value`
    /// - When:
    ///    - the handle finishes, and the task is cancelled right after
    /// - Then:
    ///    - no waiter is kept, and the task gets the value
    ///
    func testAWaiterCancelledAfterTheFinishStillGetsTheResult() async throws {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        let waiter = Task { try await handle.value }
        let waiting = await waitUntil { handle.waiterCount == 1 }
        XCTAssertTrue(waiting)

        XCTAssertTrue(handle.finish(.success(9), final: .completed))
        XCTAssertEqual(handle.waiterCount, 0)
        waiter.cancel()
        let value = try await bounded { try await waiter.value }
        XCTAssertEqual(value, 9)
    }

    /// A task that is cancelled before it awaits `value` throws at once.
    ///
    /// - Given: a handle with no result, and a task that cancels itself before it reads `value`
    /// - When:
    ///    - it awaits `value`
    /// - Then:
    ///    - it throws `CancellationError`, no waiter is kept, and no command is sent
    ///
    func testATaskCancelledBeforeItAwaitsThrowsAtOnce() async {
        let control = RecordingTransferControl()
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: control)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await handle.value
        }
        do {
            _ = try await bounded { try await task.value }
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(handle.waiterCount, 0)
        XCTAssertTrue(control.commands.isEmpty)
    }

    /// A waiter that arrives after the result gets it at once, every time.
    ///
    /// - Given: one handle finished with a value and one finished with an error
    /// - When:
    ///    - `value` is read twice on each
    /// - Then:
    ///    - the first returns its value both times and the second throws its error both times, with no waiter kept
    ///
    func testALateWaiterGetsTheStoredResult() async throws {
        let succeeded = TransferHandle<Int>(id: .new(), initial: .inProgress(90), control: RecordingTransferControl())
        succeeded.finish(.success(5), final: .completed)
        let failed = TransferHandle<Int>(id: .new(), initial: .inProgress(90), control: RecordingTransferControl())
        let stalled = S3TransferProgress(transferredBytes: 90, totalBytes: 100, state: .failed)
        failed.finish(.failure(.transfer("The upload stalled.", "Check the connection.")), final: stalled)

        for _ in 0 ..< 2 {
            let value = try await bounded { try await succeeded.value }
            XCTAssertEqual(value, 5)
            do {
                _ = try await bounded { try await failed.value }
                XCTFail("Expected an error")
            } catch {
                guard case .transfer(let description, _, _) = error as? S3Error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(description, "The upload stalled.")
            }
        }
        XCTAssertEqual(succeeded.waiterCount, 0)
        XCTAssertEqual(failed.waiterCount, 0)
    }

    /// A cancelled task still gets a result that is already stored: there is nothing left to wait for.
    ///
    /// - Given: a finished handle, and a task that cancels itself before it reads `value`
    /// - When:
    ///    - it awaits `value`
    /// - Then:
    ///    - it gets the stored value
    ///
    func testACancelledTaskStillGetsAStoredResult() async throws {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        handle.finish(.success(3), final: .completed)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await handle.value
        }
        let value = try await bounded { try await task.value }
        XCTAssertEqual(value, 3)
    }

    /// Two consumers each see every update, then the final snapshot, and their streams end.
    ///
    /// - Given: two progress streams on a waiting handle, each consumed by its own task
    /// - When:
    ///    - four updates are stored, each once both consumers have seen the one before, and then the handle finishes
    /// - Then:
    ///    - each consumer saw the waiting snapshot, the four updates and the final snapshot, in order, and its stream
    ///      ended; once the test lets go of the handle, it is gone, so no stream kept it, and its control heard of its
    ///      release once
    ///
    func testTwoConsumersSeeEveryUpdate() async {
        let control = RecordingTransferControl()
        let id = TransferID.new()
        weak var weakHandle: TransferHandle<Int>?
        do {
            let handle = TransferHandle<Int>(id: id, initial: .waiting, control: control)
            weakHandle = handle
            let streams = [startRecording(handle.progress()), startRecording(handle.progress())]
            var expected: [S3TransferProgress] = [.waiting]
            for update in [S3TransferProgress.inProgress(10), .inProgress(40), .paused(40), .inProgress(70)] {
                let seen = await waitUntil { streams.allSatisfy { recorder, _ in recorder.snapshots == expected } }
                XCTAssertTrue(seen)
                handle.update(update)
                expected.append(update)
            }
            let seenLast = await waitUntil { streams.allSatisfy { recorder, _ in recorder.snapshots == expected } }
            XCTAssertTrue(seenLast)
            handle.finish(.success(1), final: .completed)

            let ended = await waitForAllToEnd(streams)
            XCTAssertTrue(ended)
            for (recorder, _) in streams {
                XCTAssertEqual(recorder.snapshots, expected + [.completed])
            }
        }
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(id)])
    }

    /// A stream that starts after some updates begins at the latest one.
    ///
    /// - Given: a handle that stored two updates before any stream started
    /// - When:
    ///    - a stream starts, then one more update is stored and the handle finishes
    /// - Then:
    ///    - the stream yields the second update first, then the new one and the final snapshot, and ends
    ///
    func testALateSubscriberStartsAtTheLatestSnapshot() async {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        handle.update(.inProgress(10))
        handle.update(.inProgress(40))

        let (recorder, consumer) = startRecording(handle.progress())
        let started = await waitUntil { recorder.snapshots == [.inProgress(40)] }
        XCTAssertTrue(started)
        handle.update(.inProgress(70))
        let updated = await waitUntil { recorder.snapshots.count == 2 }
        XCTAssertTrue(updated)
        handle.finish(.success(1), final: .completed)

        let ended = await recorder.waitForEnd(of: consumer)
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.snapshots, [.inProgress(40), .inProgress(70), .completed])
    }

    /// After the terminal state, updates are ignored, and a new stream holds just the final snapshot and has ended.
    ///
    /// - Given: a handle that stored an update and was then cancelled
    /// - When:
    ///    - another update is stored, and two new streams are read to their end
    /// - Then:
    ///    - each stream yields only the final snapshot, and the latest snapshot is still the final one; once the test
    ///      lets go of the handle, it is gone, so no stream kept it, and its control heard of its release once
    ///
    func testAStreamAfterTheTerminalStateHoldsOnlyTheFinalSnapshot() async throws {
        let control = RecordingTransferControl()
        let id = TransferID.new()
        weak var weakHandle: TransferHandle<Int>?
        do {
            let handle = TransferHandle<Int>(id: id, initial: .waiting, control: control)
            weakHandle = handle
            handle.update(.inProgress(40))
            handle.finish(.failure(.cancelled("The transfer was cancelled.", "Start it again.")), final: .cancelled(40))
            handle.update(.inProgress(90))

            for _ in 0 ..< 2 {
                let snapshots = try await bounded {
                    var snapshots: [S3TransferProgress] = []
                    for await snapshot in handle.progress() {
                        snapshots.append(snapshot)
                    }
                    return snapshots
                }
                XCTAssertEqual(snapshots, [.cancelled(40)])
            }
            XCTAssertEqual(handle.snapshot, .cancelled(40))
        }
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(id)])
    }

    /// A stream whose consumer goes away leaves the handle, whether its task is cancelled or it is never iterated.
    ///
    /// - Given: a handle with one stream, consumed by a task
    /// - When:
    ///    - the task is cancelled, then, from iOS 15.4, macOS 12.3 and tvOS 15.4, another stream is made and dropped
    ///      at once
    /// - Then:
    ///    - the handle keeps no stream after each
    ///
    func testAStreamWhoseConsumerGoesAwayIsRemoved() async {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        let (recorder, consumer) = startRecording(handle.progress())
        let started = await waitUntil { recorder.snapshots == [.waiting] }
        XCTAssertTrue(started)
        XCTAssertEqual(handle.subscriberCount, 1)

        consumer.cancel()
        await consumer.value
        XCTAssertEqual(handle.subscriberCount, 0)

        // Releasing an unread stream terminates it only from iOS 15.4, macOS 12.3 and tvOS 15.4.
        if #available(iOS 15.4, macOS 12.3, tvOS 15.4, *) {
            _ = handle.progress()
            XCTAssertEqual(handle.subscriberCount, 0)
        }
    }

    /// Releasing a handle tells its control once, whatever state the handle is in.
    ///
    /// - Given: a waiting handle; a finished handle; and a handle whose stream's consumer was cancelled and whose other
    ///   stream was dropped, from iOS 15.4, macOS 12.3 and tvOS 15.4
    /// - When:
    ///    - each is released
    /// - Then:
    ///    - the control gets `handleReleased` once for each, in the order they were released, and no command
    ///
    func testDeinitSendsHandleReleasedOnce() async {
        let control = RecordingTransferControl()
        let waiting = TransferID("waiting")
        let finished = TransferID("finished")
        let abandoned = TransferID("abandoned")

        do {
            _ = TransferHandle<Int>(id: waiting, initial: .waiting, control: control)
        }
        XCTAssertEqual(control.events, [.released(waiting)])

        do {
            let handle = TransferHandle<Int>(id: finished, initial: .waiting, control: control)
            handle.finish(.success(1), final: .completed)
        }
        XCTAssertEqual(control.events, [.released(waiting), .released(finished)])

        weak var weakHandle: TransferHandle<Int>?
        do {
            let handle = TransferHandle<Int>(id: abandoned, initial: .waiting, control: control)
            weakHandle = handle
            let (recorder, consumer) = startRecording(handle.progress())
            let started = await waitUntil { recorder.snapshots == [.waiting] }
            XCTAssertTrue(started)
            consumer.cancel()
            await consumer.value
            // Releasing an unread stream terminates it only from iOS 15.4, macOS 12.3 and tvOS 15.4.
            if #available(iOS 15.4, macOS 12.3, tvOS 15.4, *) {
                _ = handle.progress()
            }
        }
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(waiting), .released(finished), .released(abandoned)])
    }

    /// Commands reach the control in the order they were sent, and stop at the terminal state.
    ///
    /// - Given: a handle in progress
    /// - When:
    ///    - it sends pause, pause, resume, cancel and resume, then finishes, then sends pause, resume and cancel
    /// - Then:
    ///    - the control got the first five, in order and with the handle's ID, and nothing after the finish
    ///
    func testCommandsArriveInCallOrderUntilTheTerminalState() {
        let control = RecordingTransferControl()
        let id = TransferID("commands")
        let handle = TransferHandle<Int>(id: id, initial: .inProgress(10), control: control)
        let commands: [TransferCommand] = [.pause, .pause, .resume, .cancel, .resume]
        for command in commands {
            handle.send(command)
        }
        handle.finish(.failure(.cancelled("The transfer was cancelled.", "Start it again.")), final: .cancelled(10))
        for command in [TransferCommand.pause, .resume, .cancel] {
            handle.send(command)
        }

        withExtendedLifetime(handle) {
            XCTAssertEqual(control.events, commands.map { RecordingTransferControl.Event.command($0, id) })
        }
    }

    /// No command reaches the control after `finish` returns, while tasks send commands around it.
    ///
    /// - Given: a handle in progress
    /// - When:
    ///    - 64 tasks each send pause, resume and cancel, yielding between them, while another task finishes the handle;
    ///      they interleave only on a multi-threaded pool, and under the strict pool they run one at a time
    /// - Then:
    ///    - the number of commands the control got when `finish` returned is the final number
    ///
    func testNoCommandFollowsARacingFinish() async {
        let control = RecordingTransferControl()
        let handle = TransferHandle<Int>(id: .new(), initial: .inProgress(10), control: control)
        let countAtFinish = await withTaskGroup(of: Int?.self) { group in
            for _ in 0 ..< 64 {
                group.addTask {
                    for command in [TransferCommand.pause, .resume, .cancel] {
                        handle.send(command)
                        await Task.yield()
                    }
                    return nil
                }
            }
            group.addTask {
                await Task.yield()
                handle.finish(.success(1), final: .completed)
                return control.commands.count
            }
            var count: Int?
            for await result in group where result != nil {
                count = result
            }
            return count
        }
        XCTAssertEqual(control.commands.count, countAtFinish)
    }

    /// A command on its way to the control holds off a `finish` on another thread until the control has it.
    ///
    /// - Given: a handle in progress whose control holds each command until the test lets it go
    /// - When:
    ///    - a thread sends pause, and while the control holds it, another thread finishes the handle
    /// - Then:
    ///    - `finish` doesn't return within 100 ms of its call, and returns only after the command is let go, so the
    ///      control has the command first
    ///
    func testACommandOnItsWayHoldsOffTheFinish() {
        let control = HoldingTransferControl()
        let handle = TransferHandle<Int>(id: .new(), initial: .inProgress(10), control: control)
        let sent = DispatchSemaphore(value: 0)
        let finishing = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        // Threads, not tasks: under the test plan's strict pool, tasks would run one after another.
        Thread {
            handle.send(.pause)
            sent.signal()
        }.start()
        XCTAssertEqual(control.arrived.wait(timeout: .now() + 10), .success)
        Thread {
            finishing.signal()
            handle.finish(.success(1), final: .completed)
            control.record(.finishReturned)
            finished.signal()
        }.start()

        // The window starts when the thread is about to call `finish`, not when it starts, which may be later.
        XCTAssertEqual(finishing.wait(timeout: .now() + 10), .success)
        let finishedEarly = finished.wait(timeout: .now() + 0.1) == .success
        XCTAssertFalse(finishedEarly, "finish returned while the command was on its way")
        control.letGo()
        XCTAssertEqual(sent.wait(timeout: .now() + 10), .success)
        if !finishedEarly {
            XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        }
        XCTAssertEqual(control.events, [.command(.pause), .finishReturned])
    }

    /// A snapshot stored while another is on its way to a stream reaches the stream after it, whatever the stream's
    /// buffering.
    ///
    /// - Given: a handle in progress whose delivery hook, once, stores a newer snapshot
    /// - When:
    ///    - a stream starts, so the hook stores the newer snapshot while the stream's first one is on its way to it;
    ///      one snapshot is read, the handle finishes, and the stream is read to its end
    /// - Then:
    ///    - the bytes never fall, the last snapshot before the final one is the newer one, and the last is the final
    ///      snapshot
    ///
    func testASnapshotStoredDuringADeliveryArrivesAfterIt() async throws {
        let hook = OneShot()
        let handle = TransferHandle<Int>(
            id: .new(),
            initial: .inProgress(40),
            control: RecordingTransferControl(),
            willDeliver: { hook.run() }
        )
        hook.arm { [weak handle] in
            handle?.update(.inProgress(70))
        }

        let (received, latest) = try await bounded {
            var snapshots = handle.progress().makeAsyncIterator()
            var received: [S3TransferProgress] = []
            if let first = await snapshots.next() {
                received.append(first)
            }
            let latest = handle.snapshot
            handle.finish(.success(1), final: .completed)
            while let snapshot = await snapshots.next() {
                received.append(snapshot)
            }
            return (received, latest)
        }

        XCTAssertEqual(latest, .inProgress(70))
        // With `.bufferingNewest(1)` this compares one count; it catches a reorder once the buffer holds two or more.
        let bytes = received.dropLast().map(\.transferredBytes)
        XCTAssertEqual(bytes, bytes.sorted())
        XCTAssertEqual(received.dropLast().last, .inProgress(70))
        XCTAssertEqual(received.last, .completed)
    }

    /// A consumer that falls behind skips to the newest snapshot, but still gets the final one.
    ///
    /// - Given: a stream on a waiting handle that its consumer has not read
    /// - When:
    ///    - three updates are stored and one snapshot is read; then two more updates are stored, the handle finishes,
    ///      and the stream is read to its end
    /// - Then:
    ///    - the snapshot read is the third update, and the rest of the stream is just the final snapshot
    ///
    func testASlowConsumerSkipsToTheNewestSnapshot() async throws {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        let (newest, rest) = try await bounded {
            var snapshots = handle.progress().makeAsyncIterator()
            for bytes: Int64 in [10, 40, 70] {
                handle.update(.inProgress(bytes))
            }
            let newest = await snapshots.next()

            handle.update(.inProgress(80))
            handle.update(.inProgress(90))
            handle.finish(.success(1), final: .completed)
            var rest: [S3TransferProgress] = []
            while let snapshot = await snapshots.next() {
                rest.append(snapshot)
            }
            return (newest, rest)
        }
        XCTAssertEqual(newest, .inProgress(70))
        XCTAssertEqual(rest, [.completed])
    }

    /// A `finish` while another thread is delivering queues the final snapshot behind that delivery, so the stream
    /// ends only after the snapshot on its way and the final one.
    ///
    /// - Given: a stream whose consumer has read its first snapshot, on a handle whose delivery hook holds the next two
    ///   passes
    /// - When:
    ///    - a thread stores an update and is held before it delivers it; the handle finishes; and the held passes are
    ///      let go one at a time
    /// - Then:
    ///    - `finish` returns `true` at once; while the final snapshot's pass is held, the stream has the update and
    ///      hasn't ended; then it gets the final snapshot and ends
    ///
    func testAFinishDuringADeliveryQueuesBehindIt() async {
        let hold = DeliveryHold()
        let handle = TransferHandle<Int>(
            id: .new(),
            initial: .waiting,
            control: RecordingTransferControl(),
            willDeliver: { hold.run() }
        )
        let (recorder, consumer) = startRecording(handle.progress())
        let started = await waitUntil { recorder.snapshots == [.waiting] }
        XCTAssertTrue(started)

        hold.arm(passes: 2)
        // A thread, not a task: it is held while this test runs, also on the strict pool's one thread.
        Thread {
            handle.update(.inProgress(50))
        }.start()
        let updateHeld = await waitUntil { hold.heldCount == 1 }
        XCTAssertTrue(updateHeld)
        XCTAssertTrue(handle.finish(.success(1), final: .completed))

        hold.letGo()
        let finalHeld = await waitUntil { hold.heldCount == 2 }
        XCTAssertTrue(finalHeld)
        let gotUpdate = await waitUntil { recorder.snapshots == [.waiting, .inProgress(50)] }
        XCTAssertTrue(gotUpdate)
        XCTAssertFalse(recorder.isFinished)

        hold.letGo()
        let ended = await recorder.waitForEnd(of: consumer)
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.snapshots, [.waiting, .inProgress(50), .completed])
    }

    /// A stream started while another thread delivers gets the latest snapshot first, from that thread's next pass.
    ///
    /// - Given: a stream whose consumer has read its first snapshot, on a handle whose delivery hook holds the next pass
    /// - When:
    ///    - a thread stores an update and is held before it delivers it; a second stream starts; the pass is let go,
    ///      and the handle then finishes
    /// - Then:
    ///    - the second stream's first snapshot is the update, the latest one, and both streams then get the final
    ///      snapshot and end
    ///
    func testAStreamStartedDuringADeliveryGetsTheLatestSnapshotFirst() async {
        let hold = DeliveryHold()
        let handle = TransferHandle<Int>(
            id: .new(),
            initial: .waiting,
            control: RecordingTransferControl(),
            willDeliver: { hold.run() }
        )
        let (early, earlyConsumer) = startRecording(handle.progress())
        let started = await waitUntil { early.snapshots == [.waiting] }
        XCTAssertTrue(started)

        hold.arm(passes: 1)
        // A thread, not a task: it is held while this test runs, also on the strict pool's one thread.
        Thread {
            handle.update(.inProgress(50))
        }.start()
        let updateHeld = await waitUntil { hold.heldCount == 1 }
        XCTAssertTrue(updateHeld)
        let (late, lateConsumer) = startRecording(handle.progress())
        hold.letGo()
        let gotLatest = await waitUntil { late.snapshots == [.inProgress(50)] }
        XCTAssertTrue(gotLatest)

        handle.finish(.success(1), final: .completed)
        let ended = await waitForAllToEnd([(early, earlyConsumer), (late, lateConsumer)])
        XCTAssertTrue(ended)
        XCTAssertEqual(early.snapshots, [.waiting, .inProgress(50), .completed])
        XCTAssertEqual(late.snapshots, [.inProgress(50), .completed])
    }

    /// A `finish` that delivers yields the final snapshot to every stream before it resumes the waiters, so a task that
    /// stops its progress loop once `value` returns still finds the final snapshot in its stream.
    ///
    /// - Given: a stream consumed by a task, and a task awaiting `value` that cancels that consumer as soon as it gets
    ///   the value, on a handle whose delivery hook holds the next pass
    /// - When:
    ///    - a thread finishes the handle, so the pass of the final snapshot is held, and the pass is then let go
    /// - Then:
    ///    - `value` doesn't return within 100 ms while the pass is held; then it does, and the consumer got the final
    ///      snapshot before its stream ended
    ///
    func testAFinishYieldsTheFinalSnapshotBeforeItResumesTheWaiters() async throws {
        let hold = DeliveryHold()
        let handle = TransferHandle<Int>(
            id: .new(),
            initial: .waiting,
            control: RecordingTransferControl(),
            willDeliver: { hold.run() }
        )
        let (recorder, consumer) = startRecording(handle.progress())
        let started = await waitUntil { recorder.snapshots == [.waiting] }
        XCTAssertTrue(started)
        let returned = Counter()
        let waiter = Task {
            let value = try await handle.value
            // As an app's progress task that stops once `value` returns.
            consumer.cancel()
            returned.increment()
            return value
        }
        let waiting = await waitUntil { handle.waiterCount == 1 }
        XCTAssertTrue(waiting)

        hold.arm(passes: 1)
        // A thread, not a task: it is held while this test runs, also on the strict pool's one thread.
        Thread {
            handle.finish(.success(1), final: .completed)
        }.start()
        let finalHeld = await waitUntil { hold.heldCount == 1 }
        XCTAssertTrue(finalHeld)
        let returnedWhileHeld = await waitUntil(timeout: 0.1) { returned.value == 1 }
        XCTAssertFalse(returnedWhileHeld, "value returned before the final snapshot was yielded")

        hold.letGo()
        let value = try await bounded { try await waiter.value }
        XCTAssertEqual(value, 1)
        let ended = await recorder.waitForEnd(of: consumer)
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.snapshots, [.waiting, .completed])
    }

    /// Updates racing the finish never reach a stream after the final snapshot.
    ///
    /// - Given: a handle with 16 streams, each consumed by its own task
    /// - When:
    ///    - 8 tasks store 50 updates each, yielding between them, while another task finishes the handle; they
    ///      interleave only on a multi-threaded pool, and under the strict pool they run one at a time
    /// - Then:
    ///    - every stream ends with the final snapshot, which it gets once
    ///
    func testUpdatesRacingTheFinishNeverFollowTheFinalSnapshot() async {
        let handle = TransferHandle<Int>(id: .new(), initial: .waiting, control: RecordingTransferControl())
        let streams = (0 ..< 16).map { _ in startRecording(handle.progress()) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    for bytes in 1 ... 50 {
                        handle.update(.inProgress(Int64(bytes)))
                        await Task.yield()
                    }
                }
            }
            group.addTask {
                await Task.yield()
                handle.finish(.success(1), final: .completed)
            }
        }

        let ended = await waitForAllToEnd(streams)
        XCTAssertTrue(ended)
        for (recorder, _) in streams {
            XCTAssertEqual(recorder.snapshots.last, .completed)
            XCTAssertEqual(recorder.snapshots.count(where: { $0 == .completed }), 1)
        }
    }

    /// A thousand streams started while the transfer moves each get their snapshots in order, end with the final one,
    /// and leave nothing behind.
    ///
    /// - Given: a handle in progress
    /// - When:
    ///    - 1,000 tasks each iterate a new stream, while another task stores 99 rising updates, yielding between them,
    ///      and then finishes the handle; they interleave only on a multi-threaded pool
    /// - Then:
    ///    - every stream ends; in each the bytes never fall, and it ends with the final snapshot, which it gets once;
    ///      once released, the handle is gone and tells the control once
    ///
    func testAThousandSubscribersEachEndAtTheFinalSnapshot() async {
        let control = RecordingTransferControl()
        let id = TransferID.new()
        let final = S3TransferProgress(transferredBytes: 1_000, totalBytes: 1_000, state: .completed)
        weak var weakHandle: TransferHandle<Int>?
        do {
            let handle = TransferHandle<Int>(
                id: id,
                initial: S3TransferProgress(transferredBytes: 0, totalBytes: 1_000, state: .inProgress),
                control: control
            )
            weakHandle = handle
            let ended = Counter()
            let (streams, allEnded) = await withTaskGroup(of: [S3TransferProgress]?.self) { group in
                for _ in 0 ..< 1_000 {
                    group.addTask {
                        var snapshots: [S3TransferProgress] = []
                        for await snapshot in handle.progress() {
                            snapshots.append(snapshot)
                        }
                        ended.increment()
                        return snapshots
                    }
                }
                group.addTask {
                    for bytes in stride(from: 10, to: 1_000, by: 10) {
                        handle.update(S3TransferProgress(transferredBytes: Int64(bytes), totalBytes: 1_000, state: .inProgress))
                        await Task.yield()
                    }
                    handle.finish(.success(1), final: final)
                    return nil
                }
                // Cancelling the group ends a stream that never ends by itself, so the group can't hang.
                let allEnded = await waitUntil { ended.value == 1_000 }
                if !allEnded {
                    group.cancelAll()
                }
                var streams: [[S3TransferProgress]] = []
                for await snapshots in group {
                    if let snapshots {
                        streams.append(snapshots)
                    }
                }
                return (streams, allEnded)
            }

            XCTAssertTrue(allEnded)
            XCTAssertEqual(streams.count, 1_000)
            let outOfOrder = streams.count(where: { snapshots in
                snapshots.map(\.transferredBytes) != snapshots.map(\.transferredBytes).sorted()
            })
            XCTAssertEqual(outOfOrder, 0)
            let unfinished = streams.count(where: { snapshots in
                snapshots.last != final || snapshots.count(where: { $0.state == .completed }) != 1
            })
            XCTAssertEqual(unfinished, 0)
        }
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(id)])
    }
}
