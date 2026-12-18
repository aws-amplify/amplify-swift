//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// How a `handleBackgroundEvents(identifier:)` call waits for the end of its session's events (§5.10), on the fake
/// transport and the manual clock, with the store lookup injected: the session may report that end before the call or
/// after it, the call then waits for the work the events started, the wait is bounded, and the call returns once the
/// records the events changed are saved.
final class BackgroundEventsTests: XCTestCase {

    // MARK: - Either order

    /// A call waits for its session's end of events, and returns once the session reports it.
    ///
    /// - Given: no client of the bucket, and a store that holds nothing
    /// - When:
    ///    - a call handles the bucket's session's events, and once it waits, the session reports their end
    /// - Then:
    ///    - while it waits, the call holds the one lease of a coordinator it built, bound to no client, whose session
    ///      it opened; once the session reports the end, it returns `.handled`, before its bound, which the clock never
    ///      reaches
    ///
    func testACallReturnsOnceItsSessionReportsTheEndOfItsEvents() async throws {
        let harness = try ReattachHarness(for: self)
        XCTAssertEqual(harness.registry.coordinatorCount, 0)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        XCTAssertNil(call.result)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 1)
        XCTAssertEqual(harness.transport.openCount, 1)
        let bound = await coordinator.liveBoundContexts
        XCTAssertTrue(bound.isEmpty)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.coordinators.clock.now(), 0)
    }

    /// A call returns at once when its session reported the end of its events before it, as it can while the app
    /// runs, and it joins the coordinator a client holds.
    ///
    /// - Given: a client that listed the bucket's transfers, so its coordinator's session is open, and whose session
    ///   then reports the end of its background events
    /// - When:
    ///    - a call handles the events
    /// - Then:
    ///    - it returns `.handled` without waiting, on that coordinator and its one session, and took the report; the
    ///      client's lease is all that is left, and the coordinator is live
    ///
    func testACallReturnsAtOnceWhenItsSessionReportedTheEndBeforeIt() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        let coordinator = client.coordinator()
        XCTAssertEqual(harness.transport.openCount, 1)
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), 0)

        let handled = await BackgroundEventsCall(with: harness.dependencies).value()

        XCTAssertEqual(handled, .handled)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        XCTAssertEqual(harness.transport.openCount, 1)
        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertTrue(state.coordinator === coordinator)
        XCTAssertEqual(state.leaseCount, 1)
        XCTAssertFalse(state.isInvalidating)
        withExtendedLifetime(client) {}
    }

    /// The log has a line for a report kept with no call waiting, and for a call that takes it and finds the work its
    /// events started done.
    ///
    /// - Given: a client that listed the bucket's transfers, so its coordinator's session is open
    /// - When:
    ///    - the session reports the end of its background events, with no call waiting; then a call handles them
    /// - Then:
    ///    - the report is kept, with a line saying so; the call takes it and returns `.handled` at once, with a line
    ///      saying it handled the events and their work
    ///
    func testTheLogSaysAReportWasKeptAndTheCallThatTookItHandledTheWork() async throws {
        let logs = RecordingLogSink.shared
        let keptLine = "\(TransferScope.test.hash16) its session's background events ended with no call waiting"
        let handledLine = "\(TransferScope.test.hash16) handled its session's background events and the work they started"
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        let coordinator = client.coordinator()
        // So that the call finds the work done as it takes the report.
        await coordinator.quiesce()
        let keptBefore = logs.recorded.count(where: { $0.contains(keptLine) })
        let handledBefore = logs.recorded.count(where: { $0.contains(handledLine) })

        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), 0)
        XCTAssertEqual(logs.recorded.count(where: { $0.contains(keptLine) }), keptBefore + 1)
        let handled = await BackgroundEventsCall(with: harness.dependencies).value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(logs.recorded.count(where: { $0.contains(handledLine) }), handledBefore + 1)
        withExtendedLifetime(client) {}
    }

    /// After a relaunch the session reports the events it kept, and then their end, as it opens, before it lists its
    /// tasks: the call returns once the tasks are linked, and the events before the end have reached their transfer,
    /// whose record is saved by then.
    ///
    /// - Given: no client, an upload saved in progress whose PUT finished while the app was gone, and a session that
    ///   holds its listing
    /// - When:
    ///    - a call handles the events; while the listing is held, the session reports the PUT's 200, then the end of
    ///      the events; then it lists its tasks
    /// - Then:
    ///    - the call returns `.handled` without waiting; the upload's completed record, which no handle got, is saved
    ///      at the next revision, with the PUT's ETag
    ///
    func testEventsReportedAsTheSessionOpensReachTheirTransferBeforeTheCallReturns() async throws {
        let listGate = Gate()
        addTeardownBlock {
            Task { await listGate.open() }
        }
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let listing = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(listing)
        harness.transport.emit(.completed(earlierTag("upload-1"), uploaded(headers: ["ETag": "\"etag-1\""])))
        harness.transport.emit(.finishedBackgroundEvents)
        await listGate.open()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 completed"])
        let saved = await harness.store.upserts.first
        XCTAssertEqual(saved?.eTag, "\"etag-1\"")
        XCTAssertEqual(saved?.delivered, false)
    }

    /// The session's report of the end of its events, with no call waiting, outlasts the task events after it and the
    /// bound, and goes to one call: the next waits for the next report.
    ///
    /// - Given: a client whose 10-byte upload's PUT runs, and whose session reports the end of its background events
    ///   at 0 s, then the PUT's progress, 5 bytes of 10
    /// - When:
    ///    - at 20 s, the bound after the report, a call handles the events, then a second one does
    /// - Then:
    ///    - the progress reached the upload, and the first call returns `.handled` without waiting; the second waits,
    ///      since the first took the report, until the session reports the end again, and then returns `.handled`
    ///
    func testAReportBeforeTheCallOutlastsTaskEventsAndGoesToOneCall() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        let upload = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let coordinator = client.coordinator()
        await coordinator.quiesce()
        let tag = TaskTag(transfer: TransferID(upload.transferID), part: 0, attempt: 1)
        XCTAssertEqual(harness.transport.resumedTags, [tag])

        harness.transport.emit(.finishedBackgroundEvents)
        harness.transport.emit(.progress(tag, bytes: 5, total: 10))
        await coordinator.barrier()
        XCTAssertEqual(upload.handle.snapshot.transferredBytes, 5)
        harness.coordinators.clock.advance(to: seconds(20))
        let first = await BackgroundEventsCall(with: harness.dependencies).value()
        XCTAssertEqual(first, .handled)

        let second = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        XCTAssertNil(second.result)
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await second.value()
        XCTAssertEqual(handled, .handled)
    }

    /// A report from more than the bound before a call is a past wake's, as one that came after its own call stopped
    /// waiting: the call drops it and waits for its own.
    ///
    /// - Given: a client that listed the bucket's transfers, so its coordinator's session is open, and a call that
    ///   stopped waiting at its bound, 20 s, after which the session reported the end of the events
    /// - When:
    ///    - at 40 s and 1 ns, just past the bound after that report, a second call handles the events
    /// - Then:
    ///    - the report was kept, at 20 s; the second call drops it and waits until the session reports the end again,
    ///      and then returns `.handled`
    ///
    func testAReportFromMoreThanTheBoundBeforeACallIsAPastWakes() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        let coordinator = client.coordinator()
        let clock = harness.coordinators.clock
        let first = BackgroundEventsCall(with: harness.dependencies)
        let firstWaiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(firstWaiting === coordinator)
        clock.advance(to: seconds(20))
        let firstHandled = await first.value()
        XCTAssertEqual(firstHandled, .handled)
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), seconds(20))

        clock.advance(to: seconds(40) + 1)
        let second = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        XCTAssertNil(second.result)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await second.value()

        XCTAssertEqual(handled, .handled)
        withExtendedLifetime(client) {}
    }

    /// A report kept before the device slept is a past wake's, though the uptime clock, which stops while the device
    /// sleeps, says it came less than the bound before the next call: its age counts the sleep.
    ///
    /// - Given: a client that listed the bucket's transfers, so its coordinator's session is open, and a call that
    ///   stopped waiting at its bound, 20 s, after which the session reported the end of the events
    /// - When:
    ///    - the device sleeps for an hour, with the uptime still at 20 s, and then a second call handles the events
    /// - Then:
    ///    - the report was kept; the second call drops it and waits until the session reports the end again, and then
    ///      returns `.handled`, with the uptime still at 20 s
    ///
    func testAReportKeptBeforeTheDeviceSleptIsAPastWakes() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        let coordinator = client.coordinator()
        let clock = harness.coordinators.clock
        let first = BackgroundEventsCall(with: harness.dependencies)
        let firstWaiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(firstWaiting === coordinator)
        clock.advance(to: seconds(20))
        let firstHandled = await first.value()
        XCTAssertEqual(firstHandled, .handled)
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), seconds(20))

        clock.deviceSleeps(for: seconds(3_600))
        let second = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        XCTAssertNil(second.result)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await second.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(clock.now(), seconds(20))
        withExtendedLifetime(client) {}
    }

    /// A report kept before the call outlives the coordinator it came to, which drains before the call comes: the call
    /// builds a new coordinator and returns at once.
    ///
    /// - Given: a client whose 10-byte upload's PUT runs, released, so only the upload keeps its coordinator
    /// - When:
    ///    - the session reports the PUT's 200, then the end of the events, and the coordinator drains; then a call
    ///      handles the events
    /// - Then:
    ///    - the report was kept; the call builds a new coordinator, which opens a new session, takes the report and
    ///      returns `.handled` without waiting, with the clock unmoved
    ///
    func testAReportBeforeTheCallOutlivesACoordinatorThatDrainsFirst() async throws {
        let harness = try ReattachHarness(for: self)
        var client: AmplifyS3Client? = try harness.makeClient()
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        let upload = try XCTUnwrap(client).uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let coordinator = try XCTUnwrap(client).coordinator()
        await coordinator.quiesce()
        let tag = TaskTag(transfer: TransferID(upload.transferID), part: 0, attempt: 1)
        client = nil
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 0)

        harness.transport.emit(.completed(tag, uploaded(headers: ["ETag": "\"etag-1\""])))
        harness.transport.emit(.finishedBackgroundEvents)
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), 0)
        let handled = await BackgroundEventsCall(with: harness.dependencies).value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.coordinators.clock.now(), 0)
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        withExtendedLifetime(upload) {}
    }

    // MARK: - Several calls

    /// Calls for different identifiers wait for their own sessions: a session's report lets only its own call return.
    ///
    /// - Given: no client, and a lookup that knows two buckets
    /// - When:
    ///    - a call handles each bucket's events, and once both wait, the second bucket's session reports the end of its
    ///      events, then the first's
    /// - Then:
    ///    - each bucket has its own coordinator and session; the second bucket's report lets only its call return,
    ///      `.handled`, while the first still waits; the first's report then lets it return, `.handled`
    ///
    func testCallsForDifferentIdentifiersWaitForTheirOwnSessions() async throws {
        let harness = try ReattachHarness(for: self)
        let scopes: [TransferScope] = [.test, .photos]

        let first = BackgroundEventsCall(of: .test, with: harness.dependencies, knowing: scopes)
        let second = BackgroundEventsCall(of: .photos, with: harness.dependencies, knowing: scopes)
        let firstWaiting = await harness.registry.coordinator(of: .test, onceWaiting: 1)
        let secondWaiting = await harness.registry.coordinator(of: .photos, onceWaiting: 1)
        let firstCoordinator = try XCTUnwrap(firstWaiting)
        XCTAssertNotNil(secondWaiting)
        XCTAssertFalse(firstWaiting === secondWaiting)
        XCTAssertEqual(
            Set(harness.transport.sessions.map(\.identifier)),
            [TransferScope.test.sessionIdentifier, TransferScope.photos.sessionIdentifier]
        )
        harness.transport.emit(.finishedBackgroundEvents, from: .photos)
        let secondHandled = await second.value()
        XCTAssertEqual(secondHandled, .handled)
        await firstCoordinator.barrier()
        XCTAssertNil(first.result)
        let stillWaiting = await firstCoordinator.backgroundEventsWaiterCount
        XCTAssertEqual(stillWaiting, 1)
        harness.transport.emit(.finishedBackgroundEvents, from: .test)
        let firstHandled = await first.value()

        XCTAssertEqual(firstHandled, .handled)
    }

    /// One report of the end of the events lets every call waiting for it return, and is not kept for a later one.
    ///
    /// - Given: no client
    /// - When:
    ///    - two calls handle the bucket's events at once, and once both wait, the session reports the end once
    /// - Then:
    ///    - both held a lease of one coordinator, which opened one session; both return `.handled`, and no report is
    ///      kept
    ///
    func testOneReportLetsEveryWaitingCallReturn() async throws {
        let harness = try ReattachHarness(for: self)

        let first = BackgroundEventsCall(with: harness.dependencies)
        let second = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 2)
        XCTAssertNotNil(waiting)
        XCTAssertEqual(harness.registry.state(of: .test)?.leaseCount, 2)
        XCTAssertEqual(harness.transport.openCount, 1)
        harness.transport.emit(.finishedBackgroundEvents)
        let firstHandled = await first.value()
        let secondHandled = await second.value()

        XCTAssertEqual(firstHandled, .handled)
        XCTAssertEqual(secondHandled, .handled)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
    }

    /// A report that comes while calls still reattach and open the session finds none waiting, yet lets every one of
    /// them return, and isn't kept for a later call.
    ///
    /// - Given: no client, and a session that holds its listing
    /// - When:
    ///    - two calls handle the bucket's events; once both have reached its coordinator, while the listing is held, the
    ///      session reports the end of the events; then it lists its tasks
    /// - Then:
    ///    - after the report, with the listing held, both calls still wait for the session's opening; once it lists,
    ///      both return `.handled`, with the clock unmoved, and no report is kept
    ///
    func testAReportWhileCallsOpenTheSessionLetsThemAllReturn() async throws {
        let listGate = Gate()
        addTeardownBlock {
            Task { await listGate.open() }
        }
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))

        let first = BackgroundEventsCall(with: harness.dependencies)
        let second = BackgroundEventsCall(with: harness.dependencies)
        let arrived = await waitFor { await harness.registry.state(of: .test)?.coordinator.lastBackgroundEventsCall == 2 }
        XCTAssertTrue(arrived)
        let listing = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(listing)
        let coordinator = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let bothOpening = await waitFor { await coordinator.openingWaiterCount == 2 }
        XCTAssertTrue(bothOpening)
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        let stillOpening = await coordinator.openingWaiterCount
        XCTAssertEqual(stillOpening, 2)
        XCTAssertNil(first.result)
        XCTAssertNil(second.result)
        await listGate.open()
        let firstHandled = await first.value()
        let secondHandled = await second.value()

        XCTAssertEqual(firstHandled, .handled)
        XCTAssertEqual(secondHandled, .handled)
        XCTAssertEqual(harness.coordinators.clock.now(), 0)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
    }

    /// A report that comes while a call opens the session is that call's: it counts the report, which isn't kept, so
    /// a call that comes after the report waits for the next one.
    ///
    /// - Given: no client, and a session that holds its listing
    /// - When:
    ///    - a call handles the bucket's events; once it waits for the opening, the session reports the end of the
    ///      events; then a second call comes; then the listing goes, and later the session reports the end again
    /// - Then:
    ///    - no report is kept; the first call returns `.handled`, while the second waits for the end of the events,
    ///      until the second report
    ///
    func testAReportWhileACallOpensTheSessionIsNotKeptForACallAfterIt() async throws {
        let listGate = Gate()
        addTeardownBlock {
            Task { await listGate.open() }
        }
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))

        let first = BackgroundEventsCall(with: harness.dependencies)
        let listing = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(listing)
        let coordinator = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        let second = BackgroundEventsCall(with: harness.dependencies)
        let bothOpening = await waitFor { await coordinator.openingWaiterCount == 2 }
        XCTAssertTrue(bothOpening)
        await listGate.open()
        let firstHandled = await first.value()
        XCTAssertEqual(firstHandled, .handled)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        XCTAssertNil(second.result)
        harness.transport.emit(.finishedBackgroundEvents)
        let secondHandled = await second.value()

        XCTAssertEqual(secondHandled, .handled)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
    }

    // MARK: - The bound

    /// The wait ends at its bound, 20 s after the call started, before its lookup, on the coordinator's clock, with no
    /// report: the call returns `.handled`, so that the app's completion handler runs.
    ///
    /// - Given: no client, and a session whose opening is held
    /// - When:
    ///    - a call starts at 0 s; the clock reaches 15 s before the session opens; then, while the call waits, it
    ///      reaches just before 20 s, then 20 s
    /// - Then:
    ///    - the wake task is armed for 20 s, the bound counted from the call's start; just before it the call still
    ///      waits; at 20 s it returns `.handled`
    ///
    func testTheWaitEndsAtItsBoundCountedFromTheCallsStart() async throws {
        let openGate = Gate()
        addTeardownBlock {
            Task { await openGate.open() }
        }
        let harness = try ReattachHarness(for: self, transport: FakeTransport(openGate: openGate))
        let clock = harness.coordinators.clock
        XCTAssertEqual(TransferCoordinator.backgroundEventsTimeout, 20)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let opening = await waitFor { await harness.registry.state(of: .test)?.coordinator.isOpeningSession == true }
        XCTAssertTrue(opening)
        clock.advance(to: seconds(15))
        await openGate.open()
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(20))
        clock.advance(to: seconds(20) - 1)
        await coordinator.barrier()
        XCTAssertNil(call.result)
        clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let left = await coordinator.backgroundEventsWaiterCount
        XCTAssertEqual(left, 0)
    }

    /// Each call's wait ends at its own bound: a tick at one call's bound ends only that call's wait.
    ///
    /// - Given: no client
    /// - When:
    ///    - a call handles the bucket's events at 0 s, and a second at 10 s; the clock reaches 20 s, then 30 s
    /// - Then:
    ///    - the wake task is armed for 20 s; at 20 s only the first call returns, `.handled`, and the wake task is
    ///      armed for 30 s, the second's bound, at which it returns `.handled`
    ///
    func testEachCallsWaitEndsAtItsOwnBound() async throws {
        let harness = try ReattachHarness(for: self)
        let clock = harness.coordinators.clock
        let first = BackgroundEventsCall(with: harness.dependencies)
        let firstWaiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(firstWaiting)
        clock.advance(to: seconds(10))
        let second = BackgroundEventsCall(with: harness.dependencies)
        let bothWaiting = await harness.registry.coordinator(onceWaiting: 2)
        XCTAssertTrue(bothWaiting === coordinator)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(20))

        clock.advance(to: seconds(20))
        let firstHandled = await first.value()
        XCTAssertEqual(firstHandled, .handled)
        await coordinator.barrier()
        let left = await coordinator.backgroundEventsWaiterCount
        XCTAssertEqual(left, 1)
        let rearmed = await coordinator.wakeDeadline
        XCTAssertEqual(rearmed, seconds(30))
        XCTAssertNil(second.result)
        clock.advance(to: seconds(30))
        let secondHandled = await second.value()

        XCTAssertEqual(secondHandled, .handled)
    }

    /// The bound counts from before the store lookup, so the time the lookup took is part of it.
    ///
    /// - Given: no client, and a lookup that takes 5 s
    /// - When:
    ///    - a call starts at 0 s, and waits; the clock reaches just before 20 s, then 20 s
    /// - Then:
    ///    - the wake task is armed for 20 s, not 25 s; just before it the call still waits; at 20 s it returns
    ///      `.handled`
    ///
    func testTheBoundCountsTheTimeTheLookupTook() async throws {
        let harness = try ReattachHarness(for: self)
        let clock = harness.coordinators.clock

        let call = BackgroundEventsCall(identifier: TransferScope.test.sessionIdentifier, with: harness.dependencies) { _, _ in
            clock.advance(by: seconds(5))
            return .test
        }
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(20))
        clock.advance(to: seconds(20) - 1)
        await coordinator.barrier()
        XCTAssertNil(call.result)
        clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(clock.now(), seconds(20))
    }

    /// The bound ends a call's wait for the session's opening too: the opening goes on after the call, and keeps the
    /// coordinator until it ends.
    ///
    /// - Given: no client, and a session whose opening is held
    /// - When:
    ///    - a call handles the bucket's events, and while the opening is held the clock reaches 20 s; then the opening
    ///      goes
    /// - Then:
    ///    - at 20 s the call returns `.handled`, with no session opened and no call waiting, and the coordinator stays,
    ///      with no lease, still opening; once the opening goes, the session opens, and the coordinator drains
    ///
    func testTheBoundEndsAWaitForTheSessionsOpening() async throws {
        let openGate = Gate()
        addTeardownBlock {
            Task { await openGate.open() }
        }
        let harness = try ReattachHarness(for: self, transport: FakeTransport(openGate: openGate))

        let call = BackgroundEventsCall(with: harness.dependencies)
        let opening = await waitFor { await harness.registry.state(of: .test)?.coordinator.isOpeningSession == true }
        XCTAssertTrue(opening)
        let coordinator = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let waiting = await coordinator.openingWaiterCount
        XCTAssertEqual(waiting, 1)
        harness.coordinators.clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.openCount, 0)
        let left = await coordinator.backgroundEventsWaiters.count
        XCTAssertEqual(left, 0)
        let afterCall = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertTrue(afterCall.coordinator === coordinator)
        XCTAssertEqual(afterCall.leaseCount, 0)
        XCTAssertFalse(afterCall.isInvalidating)
        let stillOpening = await coordinator.isOpeningSession
        XCTAssertTrue(stillOpening)
        await openGate.open()
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        XCTAssertEqual(harness.transport.openCount, 1)
        XCTAssertEqual(harness.transport.liveSessionCount, 0)
    }

    /// A waiting call's bound wakes the coordinator before a transfer's later deadline, and the transfer's deadline
    /// stays armed after the call.
    ///
    /// - Given: a client with a 60 s stall timeout, whose 10-byte upload's PUT runs and reports its first byte sent at
    ///   0 s, so its watchdog decides at 50 s
    /// - When:
    ///    - a call handles the events, and the clock reaches 20 s
    /// - Then:
    ///    - the wake task, armed for 50 s, is armed for 20 s, the call's bound, while the call waits; at 20 s the call
    ///      returns `.handled`, the upload still runs, and the wake task is armed for 50 s again
    ///
    func testACallsBoundWakesTheCoordinatorBeforeALaterTransferDeadline() async throws {
        let harness = try ReattachHarness(for: self)
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        let upload = client.uploadFile(path: .fromString("public/photo.jpg"), local: local)
        let coordinator = client.coordinator()
        await coordinator.quiesce()
        let tag = TaskTag(transfer: TransferID(upload.transferID), part: 0, attempt: 1)
        harness.transport.emit(.progress(tag, bytes: 1, total: 10))
        await coordinator.quiesce()
        let armedForTheUpload = await coordinator.wakeDeadline
        XCTAssertEqual(armedForTheUpload, seconds(50))

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(20))
        harness.coordinators.clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        await coordinator.barrier()
        let rearmed = await coordinator.wakeDeadline
        XCTAssertEqual(rearmed, seconds(50))
        XCTAssertEqual(upload.handle.snapshot.state, .inProgress)
        withExtendedLifetime(client) {}
    }

    /// Cancelling the calling task ends its wait at once, as SwiftUI cancels a background task's action when its time
    /// runs out: the call returns `.handled`, as at its bound.
    ///
    /// - Given: no client
    /// - When:
    ///    - a call handles the bucket's events, and once it waits, its task is cancelled
    /// - Then:
    ///    - the call returns `.handled`, with the clock unmoved and no report, and no call waits any more
    ///
    func testCancellingTheCallingTaskEndsItsWait() async throws {
        let harness = try ReattachHarness(for: self)
        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)

        call.cancel()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.coordinators.clock.now(), 0)
        await coordinator.barrier()
        let left = await coordinator.backgroundEventsWaiterCount
        XCTAssertEqual(left, 0)
    }

    /// Cancelling the calling task while it waits for reattach and the session's opening ends the call at once too:
    /// they go on without it, and no wait of the call comes back.
    ///
    /// - Given: no client, an upload saved in progress whose PUT the session still runs, and a session that holds its
    ///   listing
    /// - When:
    ///    - a call handles the bucket's events; once it waits for the opening, which waits for the listing, its task is
    ///      cancelled; then the listing goes
    /// - Then:
    ///    - the call returns `.handled` at once, with the listing still held and the clock unmoved, and no call waits;
    ///      once the listing goes, the upload adopts its PUT, no call waits, and the coordinator stays for the upload
    ///
    func testCancellingTheCallWhileItOpensTheSessionEndsItAtOnce() async throws {
        let listGate = Gate()
        addTeardownBlock {
            Task { await listGate.open() }
        }
        let tag = earlierTag("upload-1")
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate, earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let listing = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(listing)
        let coordinator = try XCTUnwrap(harness.registry.state(of: .test)?.coordinator)
        let opening = await coordinator.openingWaiterCount
        XCTAssertEqual(opening, 1)
        call.cancel()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.waitingListingCount, 1)
        XCTAssertEqual(harness.coordinators.clock.now(), 0)
        let left = await coordinator.backgroundEventsWaiters.isEmpty
        XCTAssertTrue(left)
        await listGate.open()
        let opened = await waitFor { await coordinator.backgroundEventsOpenings.isEmpty }
        XCTAssertTrue(opened)
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [tag])
        let stillNone = await coordinator.backgroundEventsWaiters.isEmpty
        XCTAssertTrue(stillNone)
        let state = try XCTUnwrap(harness.registry.state(of: .test))
        XCTAssertTrue(state.coordinator === coordinator)
        XCTAssertEqual(state.leaseCount, 0)
        XCTAssertFalse(state.isInvalidating)
    }

    /// Cancelling a call that waits for the work its session's events started ends that wait at once, and the log names
    /// the work, not the events, which had ended.
    ///
    /// - Given: a client of the bucket, created before the call, and a multipart upload of three parts saved in
    ///   progress, with part 1 stored, whose ListParts the test holds
    /// - When:
    ///    - a call handles the events; once it waits, the session reports their end; once the call waits for the
    ///      work, its task is cancelled
    /// - Then:
    ///    - the call returns `.handled` at once, with ListParts still in flight; the log has a line for a cancelled
    ///      wait for the work, and none for a cancelled wait for the events
    ///
    func testCancellingACallThatWaitsForTheWorkLogsTheWork() async throws {
        let logs = RecordingLogSink.shared
        let workLine = "\(TransferScope.test.hash16) stopped waiting for the work its session's background events started"
        let eventsLine = "\(TransferScope.test.hash16) stopped waiting for its session's background events: the call was cancelled"
        let harness = try ReattachHarness(for: self)
        let listGate = try await seedUploadWhoseListPartsWaits(in: harness)
        let client = try harness.makeClient()
        let workBefore = logs.recorded.count(where: { $0.contains(workLine) })
        let eventsBefore = logs.recorded.count(where: { $0.contains(eventsLine) })

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        call.cancel()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let inFlight = await coordinator.effectCount
        XCTAssertGreaterThan(inFlight, 0)
        XCTAssertEqual(logs.recorded.count(where: { $0.contains(workLine) }), workBefore + 1)
        XCTAssertEqual(logs.recorded.count(where: { $0.contains(eventsLine) }), eventsBefore)
        await listGate.open()
        withExtendedLifetime(client) {}
    }

    /// The wake task a waiting call arms runs at the coordinator's priority, whatever the priority of the app's task
    /// that made the call.
    ///
    /// - Given: no client, a store that holds its file, and a clock that records the priority of each task that sleeps
    ///   on it
    /// - When:
    ///    - a call made at background priority handles the bucket's events, and waits
    /// - Then:
    ///    - the one task asleep on the clock, the wake task armed for the call's bound, runs at the coordinator's
    ///      priority; once the clock reaches the bound, the call returns `.handled`
    ///
    func testTheWakeTaskAWaitingCallArmsRunsAtTheCoordinatorsPriority() async throws {
        let clock = PriorityRecordingClock()
        let dependencies = ClientDependencies.test(clock: clock, makeStore: { _, _ in InMemoryTransferStore(mode: .persistent) })

        let call = BackgroundEventsCall(with: dependencies, priority: .background)
        // Polled, not awaited, so the call's task isn't escalated.
        let armed = await waitUntil { clock.priorities.count == 1 }
        XCTAssertTrue(armed)
        XCTAssertEqual(clock.priorities, [TransferCoordinator.taskPriority])
        clock.manual.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
    }

    // MARK: - The work the events started

    /// A call returns only once the records its events changed are saved: after the end of the events, it waits for
    /// the writes they caused.
    ///
    /// - Given: no client, an upload saved in progress whose PUT the session still runs, and a store whose calls the
    ///   test can hold
    /// - When:
    ///    - a call handles the events and waits; the store is held; the PUT's 200 arrives, then the end of the events;
    ///      and then the store is let go
    /// - Then:
    ///    - once the end lets the call stop waiting for it, the upload's completed record is still to be saved, and the
    ///      call waits for it, without returning; once the store is let go, it returns `.handled`, with the record
    ///      saved
    ///
    func testACallReturnsOnlyOnceTheRecordsItsEventsChangedAreSaved() async throws {
        guard #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *) else {
            throw XCTSkip("Holding the store needs a dispatch queue as its actor's executor.")
        }
        let store = HeldTransferStore()
        addTeardownBlock { store.letGo() }
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription])
        let coordinators = CoordinatorHarness(transport: transport) { _, _ in store }
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = try makeTemporaryDirectory(for: self)
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        await store.seed([try .upload("upload-1", of: local)])

        let call = BackgroundEventsCall(with: dependencies)
        let waiting = await coordinators.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        XCTAssertEqual(transport.resumedTags, [earlierTag("upload-1")])
        store.hold()
        transport.emit(.completed(earlierTag("upload-1"), uploaded(headers: ["ETag": "\"etag-1\""])))
        transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        await coordinator.barrier()
        let unsaved = await coordinator.pendingWrites
        XCTAssertEqual(unsaved, 1)
        XCTAssertNil(call.result)
        store.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.state), [.completed])
    }

    /// A call whose wait ends at its bound still returns only once the writes queued by then are saved: it flushes the
    /// writer after the wait, however the wait ended.
    ///
    /// - Given: no client, an upload saved in progress whose PUT the session still runs, and a store whose calls the
    ///   test can hold
    /// - When:
    ///    - a call handles the events and waits; the store is held; the PUT's 200 arrives, but no end of the events; the
    ///      clock reaches 20 s; and then the store is let go
    /// - Then:
    ///    - at 20 s the call's wait is over, but the upload's completed record is still to be saved, and the call waits
    ///      for it, without returning; once the store is let go, it returns `.handled`, with the record saved
    ///
    func testACallWhoseWaitEndsAtItsBoundStillReturnsOnlyOnceItsWritesAreSaved() async throws {
        guard #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *) else {
            throw XCTSkip("Holding the store needs a dispatch queue as its actor's executor.")
        }
        let store = HeldTransferStore()
        addTeardownBlock { store.letGo() }
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription])
        let coordinators = CoordinatorHarness(transport: transport) { _, _ in store }
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = try makeTemporaryDirectory(for: self)
        let local = try LocalFiles(for: self).file("photo.jpg", holding: objectBytes(100))
        await store.seed([try .upload("upload-1", of: local)])

        let call = BackgroundEventsCall(with: dependencies)
        let waiting = await coordinators.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        store.hold()
        transport.emit(.completed(earlierTag("upload-1"), uploaded(headers: ["ETag": "\"etag-1\""])))
        let unsaved = await waitFor { await coordinator.pendingWrites == 1 }
        XCTAssertTrue(unsaved)
        coordinators.clock.advance(to: seconds(20))
        let waitEnded = await waitFor { await coordinator.backgroundEventsWaiterCount == 0 }
        XCTAssertTrue(waitEnded)
        let returnedEarly = await waitFor(timeout: 1) { call.result != nil }
        XCTAssertFalse(returnedEarly)
        store.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.state), [.completed])
    }

    /// A finished download's move into its file is work the events started: the call returns only once the file is
    /// there and the download's completed record is saved.
    ///
    /// - Given: no client, a download saved in progress whose GET the session still runs, and the coordinator's
    ///   blocking-I/O queue, which moves staged files, held
    /// - When:
    ///    - a call handles the events and waits; the GET's 200 arrives, with its body staged, then the end of the
    ///      events; and then the queue is let go
    /// - Then:
    ///    - once the end lets the call stop waiting for it, the call waits for the move, without returning, with nothing
    ///      saved and no file at the destination; once the queue is let go, it returns `.handled`, with the file at its
    ///      destination and the completed record saved
    ///
    func testACallReturnsOnlyOnceAFinishedDownloadIsInItsFileAndSaved() async throws {
        let tag = earlierTag("download-1")
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download("download-1", to: destination)])
        let staged = try StagedFiles(for: self).stage(objectBytes(10))

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        XCTAssertEqual(harness.transport.resumedTags, [tag])
        let queue = HeldQueue(coordinator.blockingIO.queue, for: self)
        harness.transport.emit(.completed(tag, downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: staged)))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        XCTAssertNil(call.result)
        let unsaved = await harness.store.log
        XCTAssertEqual(unsaved, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        queue.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 completed"])
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
    }

    /// A call that takes a report kept before it still waits for the work the events started: a finished download's
    /// move into its file, and its record.
    ///
    /// - Given: a client that listed the bucket's transfers, so a download saved in progress adopted the GET its session
    ///   still runs, and the coordinator's blocking-I/O queue, which moves staged files, held
    /// - When:
    ///    - the GET's 200 arrives, with its body staged, then the end of the events, with no call waiting; then a call
    ///      handles the events; and then the queue is let go
    /// - Then:
    ///    - the report is kept; the call takes it and waits for the move, without returning, with nothing saved and no
    ///      file at the destination; once the queue is let go, it returns `.handled`, with the file at its destination
    ///      and the completed record saved
    ///
    func testACallThatTakesAKeptReportWaitsForAFinishedDownloadsFile() async throws {
        let tag = earlierTag("download-1")
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let destination = harness.locals.url("video.mp4")
        await harness.seed([TransferRecord.download("download-1", to: destination)])
        let staged = try StagedFiles(for: self).stage(objectBytes(10))
        let client = try harness.makeClient()
        _ = try await client.listTransfers()
        let coordinator = client.coordinator()
        XCTAssertEqual(harness.transport.resumedTags, [tag])

        let queue = HeldQueue(coordinator.blockingIO.queue, for: self)
        harness.transport.emit(.completed(tag, downloaded(headers: ["ETag": "\"etag-1\"", "Content-Length": "10"], file: staged)))
        harness.transport.emit(.finishedBackgroundEvents)
        await coordinator.barrier()
        XCTAssertEqual(harness.registry.keptFinishedBackgroundEvents(of: .test), 0)
        let call = BackgroundEventsCall(with: harness.dependencies)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        XCTAssertNil(call.result)
        XCTAssertNil(harness.registry.keptFinishedBackgroundEvents(of: .test))
        let unsaved = await harness.store.log
        XCTAssertEqual(unsaved, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        queue.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 4 completed"])
        XCTAssertEqual(try Data(contentsOf: destination), objectBytes(10))
        withExtendedLifetime(client) {}
    }

    /// The next part a finished part's slot starts is work the events started: the call returns only once that part's
    /// task is made and resumed, so the session has it before the app's completion handler runs.
    ///
    /// - Given: a client's multipart upload of six parts, whose parts 1 to 4 run, the part slot limit, and the
    ///   coordinator's blocking-I/O queue, which copies parts, held
    /// - When:
    ///    - a call handles the events and waits; part 1's 200 arrives, then the end of the events; and then the queue
    ///      is let go
    /// - Then:
    ///    - once the end lets the call stop waiting for it, the call waits for part 5's copy, without returning, and
    ///      part 5 has no task; once the queue is let go, it returns `.handled`, with part 5's task, copied, presigned
    ///      and made after the end, resumed
    ///
    func testACallReturnsOnlyOnceTheNextPartOfAMultipartUploadHasItsTask() async throws {
        let partSize = MultipartFixture.partSize
        let harness = try ReattachHarness(for: self)
        harness.s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-1")
        }
        let client = try harness.makeClient()
        let local = try harness.locals.file("video.mov", size: 5 * partSize + 100)
        let upload = client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let coordinator = client.coordinator()
        await coordinator.quiesce()
        let id = TransferID(upload.transferID)
        let running = (1 ... 4).map { TaskTag(transfer: id, part: $0, attempt: 1) }
        XCTAssertEqual(Set(harness.transport.resumedTags), Set(running))

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        let queue = HeldQueue(coordinator.blockingIO.queue, for: self)
        harness.transport.emit(.completed(running[0], uploaded(headers: ["ETag": "\"etag-1\""])))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        XCTAssertNil(call.result)
        XCTAssertEqual(Set(harness.transport.resumedTags), Set(running))
        queue.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(Set(harness.transport.resumedTags), Set(running + [TaskTag(transfer: id, part: 5, attempt: 1)]))
        withExtendedLifetime(upload) {}
    }

    /// A retry the events started is work they started too: the call waits out its backoff, which ends before the
    /// call's bound, until the retry's task is made and resumed, so that the session has it once the app is suspended.
    ///
    /// - Given: a client of the bucket, created before the call, an upload saved in progress whose PUT the session
    ///   still runs, and the coordinator's blocking-I/O queue, which checks the upload's file, held from the backoff's
    ///   end
    /// - When:
    ///    - a call handles the events and waits; the PUT gets S3's 503 `SlowDown`, then the session reports the end of
    ///      the events; then the clock reaches the backoff's end, 0.25 s; and then the queue is let go
    /// - Then:
    ///    - after the end, the call waits, with the wake task armed for 0.25 s and no task made; at 0.25 s it still
    ///      waits, with attempt 2's file check in flight and no task made; once the queue is let go, it returns
    ///      `.handled`, with attempt 2's task, checked, presigned and made after the backoff, resumed
    ///
    func testACallWaitsForARetryItsEventsStartedUntilItsTaskIsResumed() async throws {
        let tag = earlierTag("upload-1")
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        XCTAssertEqual(harness.transport.resumedTags, [tag])
        harness.transport.emit(.completed(tag, slowDown))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(0.25))
        XCTAssertNil(call.result)
        XCTAssertEqual(harness.transport.madeTags, [])
        // Startup cleanup's file work, on the queue held next, is through first.
        await coordinator.quiesce()
        let queue = HeldQueue(coordinator.blockingIO.queue, for: self)
        harness.coordinators.clock.advance(to: seconds(0.25))
        let checking = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(checking)
        XCTAssertNil(call.result)
        let stillSettling = await coordinator.settlingWaiterCount
        XCTAssertEqual(stillSettling, 1)
        XCTAssertEqual(harness.transport.madeTags, [])
        queue.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.resumedTags, [tag, earlierTag("upload-1", attempt: 2)])
        withExtendedLifetime(client) {}
    }

    /// A part's retry is work the events started too: the call waits out the part's backoff until the part's next task
    /// is made and resumed.
    ///
    /// - Given: a client's multipart upload of two parts, both running, so a part slot is free once one ends, and the
    ///   coordinator's blocking-I/O queue, which copies parts, held from part 1's backoff's end
    /// - When:
    ///    - a call handles the events and waits; part 1 gets S3's 503 `SlowDown` and part 2 its 200, then the session
    ///      reports the end of the events; then the clock reaches part 1's backoff's end, 0.25 s; and then the queue is
    ///      let go
    /// - Then:
    ///    - after the end, the call waits, with the wake task armed for 0.25 s; at 0.25 s it still waits, with part 1's
    ///      copy in flight and no task of its attempt 2 made; once the queue is let go, it returns `.handled`, with
    ///      part 1's attempt 2, copied, presigned and made after the backoff, resumed
    ///
    func testACallWaitsForAPartsRetryUntilItsTaskIsResumed() async throws {
        let harness = try ReattachHarness(for: self)
        harness.s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-1")
        }
        let client = try harness.makeClient()
        let local = try harness.locals.file("video.mov", size: MultipartFixture.partSize + 100)
        let upload = client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let coordinator = client.coordinator()
        await coordinator.quiesce()
        let id = TransferID(upload.transferID)
        let running = (1 ... 2).map { TaskTag(transfer: id, part: $0, attempt: 1) }
        XCTAssertEqual(Set(harness.transport.resumedTags), Set(running))

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        harness.transport.emit(.completed(running[0], slowDown))
        harness.transport.emit(.completed(running[1], uploaded(headers: ["ETag": "\"etag-2\""])))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let armed = await coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(0.25))
        XCTAssertNil(call.result)
        await coordinator.quiesce()
        let queue = HeldQueue(coordinator.blockingIO.queue, for: self)
        harness.coordinators.clock.advance(to: seconds(0.25))
        let copying = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(copying)
        XCTAssertNil(call.result)
        let stillSettling = await coordinator.settlingWaiterCount
        XCTAssertEqual(stillSettling, 1)
        XCTAssertEqual(Set(harness.transport.madeTags), Set(running))
        queue.letGo()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.transport.resumedTags.count, 3)
        XCTAssertEqual(harness.transport.resumedTags.last, TaskTag(transfer: id, part: 1, attempt: 2))
        withExtendedLifetime(upload) {}
    }

    /// A multipart upload that fails for good while another part runs aborts its upload only once that part's stopped
    /// task has ended: the call waits for that end and then for the abort, so that S3 doesn't keep the stored parts
    /// while the app is suspended.
    ///
    /// - Given: a client's multipart upload of two parts, both running, whose part 2's cancellation the session reports
    ///   only when the test says, and S3's AbortMultipartUpload
    /// - When:
    ///    - a call handles the events and waits; part 1 gets S3's 403 `AccessDenied`, so the upload fails and stops
    ///      part 2; then the session reports the end of the events; once the failed record is saved, the session
    ///      reports part 2's cancelled end
    /// - Then:
    ///    - with part 2's end still to come, the call still waits for the work, and no abort is sent; once it comes,
    ///      the call returns `.handled`, with the abort of `mpu-1` sent
    ///
    func testACallWaitsForAFailedMultipartUploadsStoppedPartAndItsAbort() async throws {
        let harness = try ReattachHarness(for: self)
        harness.s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-1")
        }
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in
            AbortMultipartUploadOutput()
        }
        let client = try harness.makeClient()
        let local = try harness.locals.file("video.mov", size: MultipartFixture.partSize + 100)
        let upload = client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let coordinator = client.coordinator()
        await coordinator.quiesce()
        let id = TransferID(upload.transferID)
        let running = (1 ... 2).map { TaskTag(transfer: id, part: $0, attempt: 1) }
        XCTAssertEqual(Set(harness.transport.resumedTags), Set(running))
        // Its cancellation then reports nothing, until the test emits its end.
        harness.transport.finishWithoutReporting(running[1])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === coordinator)
        harness.transport.emit(.completed(running[0], uploadFailed(403, code: "AccessDenied", message: "Access Denied")))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        await coordinator.quiesce()
        let stillSettling = await coordinator.settlingWaiterCount
        XCTAssertEqual(stillSettling, 1)
        XCTAssertNil(call.result)
        XCTAssertFalse(harness.s3.operations.contains("AbortMultipartUpload"))
        harness.transport.emit(.completed(running[1], .failure(URLError(.cancelled))))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).map(\.uploadId), ["mpu-1"])
        withExtendedLifetime(upload) {}
    }

    /// A retry whose backoff ends after the call's bound isn't waited for: the call couldn't wait for its task.
    ///
    /// - Given: a client of the bucket, created before the call, and an upload saved in progress whose PUT the session
    ///   still runs
    /// - When:
    ///    - a call handles the events at 0 s and waits; at 19.875 s the PUT gets S3's 503 `SlowDown`, so its retry
    ///      waits until 20.125 s, past the call's bound; then the session reports the end of the events
    /// - Then:
    ///    - the call returns `.handled` at once, with the clock still at 19.875 s and no task made; no call waits any
    ///      more
    ///
    func testACallDoesNotWaitForARetryThatStartsAfterItsBound() async throws {
        let tag = earlierTag("upload-1")
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [tag.taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient()
        let clock = harness.coordinators.clock

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        clock.advance(to: seconds(19.875))
        harness.transport.emit(.completed(tag, slowDown))
        harness.transport.emit(.finishedBackgroundEvents)
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(clock.now(), seconds(19.875))
        XCTAssertEqual(harness.transport.madeTags, [])
        let left = await coordinator.settlingWaiterCount
        XCTAssertEqual(left, 0)
        withExtendedLifetime(client) {}
    }

    /// A backoff that its machine keeps past the wake's `.due`, as a machine that ignores it does, is no retry the call
    /// waits for: the call returns at that backoff's tick, not at its bound.
    ///
    /// - Given: a client's test transfer whose machine ignores `.due`, and whose task runs
    /// - When:
    ///    - a call handles the events and waits; the task gets S3's 503 `SlowDown`, so the machine backs off, and the
    ///      session reports the end of the events; then the clock reaches the backoff's end, 0.25 s
    /// - Then:
    ///    - the call waits for the backoff, with the wake armed for its end; at 0.25 s the `.due` the machine ignores
    ///      leaves it no retry to wait for, and the call returns `.handled`, with the clock at 0.25 s
    ///
    func testACallDoesNotWaitForABackoffItsMachineKeepsPastItsDue() async throws {
        let harness = CoordinatorHarness()
        let client = try harness.makeClient()
        let transfer = client.submit(harness.machine(ignoresDue: true))
        await transfer.coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [transfer.tag()])

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        XCTAssertTrue(waiting === transfer.coordinator)
        harness.transport.emit(.completed(transfer.tag(), slowDown))
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await transfer.coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let armed = await transfer.coordinator.wakeDeadline
        XCTAssertEqual(armed, seconds(0.25))
        harness.clock.advance(to: seconds(0.25))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(harness.clock.now(), seconds(0.25))
        withExtendedLifetime(client) {}
    }

    /// With a client registered at launch, a multipart upload rebuilt after a relaunch sends ListParts, and the call
    /// waits for it and for the remaining parts' tasks.
    ///
    /// - Given: a client of the bucket, created before the call, and a multipart upload of three parts saved in
    ///   progress, with part 1 stored, whose ListParts the test holds
    /// - When:
    ///    - a call handles the events; once it waits, the session reports their end; then ListParts answers
    /// - Then:
    ///    - after the end, the call waits for ListParts, without returning, and no part's task is made; once ListParts
    ///      answers, it returns `.handled`, with parts 2 and 3 started
    ///
    func testACallWaitsForTheListPartsOfAnUploadItRebuiltWithARegisteredClient() async throws {
        let harness = try ReattachHarness(for: self)
        let listGate = try await seedUploadWhoseListPartsWaits(in: harness)
        let client = try harness.makeClient()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let listing = await waitUntil { harness.s3.operations == ["ListParts"] }
        XCTAssertTrue(listing)
        XCTAssertNil(call.result)
        XCTAssertEqual(harness.transport.madeTags, [])
        await listGate.open()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        XCTAssertEqual(Set(harness.transport.resumedTags), [earlierTag("upload-1", part: 2), earlierTag("upload-1", part: 3)])
        withExtendedLifetime(client) {}
    }

    /// The wait for the work the events started ends at the call's bound too.
    ///
    /// - Given: a client of the bucket, created before the call, and a multipart upload of three parts saved in
    ///   progress, with part 1 stored, whose ListParts the test holds
    /// - When:
    ///    - a call handles the events; once it waits, the session reports their end; once ListParts is all that is in
    ///      flight, startup cleanup's file work being through, the clock reaches 20 s; and then ListParts answers
    /// - Then:
    ///    - at 20 s the call returns `.handled`, with ListParts in flight and no part's task made; once ListParts
    ///      answers, parts 2 and 3 start
    ///
    func testTheWaitForTheWorkTheEventsStartedEndsAtTheBound() async throws {
        let harness = try ReattachHarness(for: self)
        let listGate = try await seedUploadWhoseListPartsWaits(in: harness)
        let client = try harness.makeClient()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let onlyListParts = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(onlyListParts)
        harness.coordinators.clock.advance(to: seconds(20))
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let inFlight = await coordinator.effectCount
        XCTAssertEqual(inFlight, 1)
        XCTAssertEqual(harness.transport.madeTags, [])
        await listGate.open()
        await coordinator.quiesce()
        XCTAssertEqual(Set(harness.transport.resumedTags), [earlierTag("upload-1", part: 2), earlierTag("upload-1", part: 3)])
        withExtendedLifetime(client) {}
    }

    // MARK: - Startup cleanup

    /// With a client's context at the link, startup cleanup runs then, and its work is in flight too: the call waits
    /// for it, as for the work the events started, so a finished record's multipart upload is aborted first.
    ///
    /// - Given: a client of the bucket, created before the call, and a multipart upload saved cancelled, which no handle
    ///   got, whose upload `mpu-1` is still to be aborted, with S3's AbortMultipartUpload held
    /// - When:
    ///    - a call handles the events; once it waits, the session reports their end; then S3 answers the abort
    /// - Then:
    ///    - after the end, the call waits for the abort, without returning, with nothing saved; once S3 answers, it
    ///      returns `.handled`, with the record saved again without its upload ID
    ///
    func testACallWaitsForTheStartupCleanupsAbort() async throws {
        let harness = try ReattachHarness(for: self)
        let abortGate = try await seedCancelledUploadWhoseAbortWaits(in: harness)
        let client = try harness.makeClient()

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        let aborting = await waitUntil { harness.s3.operations == ["AbortMultipartUpload"] }
        XCTAssertTrue(aborting)
        XCTAssertNil(call.result)
        let unsaved = await harness.store.log
        XCTAssertEqual(unsaved, [])
        await abortGate.open()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled"])
        let saved = await harness.store.upserts
        XCTAssertEqual(saved.map(\.uploadId), [nil])
        withExtendedLifetime(client) {}
    }

    /// With no client's context at the link, startup cleanup waits for one: a client created while the call waits
    /// starts it at its bind, and the call waits for that work too, so the record's multipart upload is aborted first.
    ///
    /// - Given: no client, and a multipart upload saved cancelled, which no handle got, whose upload `mpu-1` is still
    ///   to be aborted, with S3's AbortMultipartUpload held
    /// - When:
    ///    - a call handles the events; once it waits, a client of the bucket is created; once only the abort is in
    ///      flight, the session reports the end of the events; then S3 answers the abort
    /// - Then:
    ///    - with no client, nothing is in flight or sent; the client's bind sends the abort; after the end, the call
    ///      waits for it, without returning, with nothing saved; once S3 answers, it returns `.handled`, with the
    ///      record saved again without its upload ID
    ///
    func testACallWaitsForTheStartupCleanupThatAClientCreatedDuringTheWaitStarts() async throws {
        let harness = try ReattachHarness(for: self)
        let abortGate = try await seedCancelledUploadWhoseAbortWaits(in: harness)

        let call = BackgroundEventsCall(with: harness.dependencies)
        let waiting = await harness.registry.coordinator(onceWaiting: 1)
        let coordinator = try XCTUnwrap(waiting)
        let inFlight = await coordinator.effectCount
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(harness.s3.operations, [])
        let client = try harness.makeClient()
        let aborting = await waitUntil { harness.s3.operations == ["AbortMultipartUpload"] }
        XCTAssertTrue(aborting)
        let onlyTheAbort = await waitFor { await coordinator.effectCount == 1 }
        XCTAssertTrue(onlyTheAbort)
        harness.transport.emit(.finishedBackgroundEvents)
        let settling = await waitFor { await coordinator.settlingWaiterCount == 1 }
        XCTAssertTrue(settling)
        XCTAssertNil(call.result)
        let unsaved = await harness.store.log
        XCTAssertEqual(unsaved, [])
        await abortGate.open()
        let handled = await call.value()

        XCTAssertEqual(handled, .handled)
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled"])
        let saved = await harness.store.upserts
        XCTAssertEqual(saved.map(\.uploadId), [nil])
        withExtendedLifetime(client) {}
    }

    // MARK: - Helpers

    /// S3's 503 `SlowDown`, as an upload's completion carries it: a failure the upload retries after a backoff.
    private var slowDown: Result<TaskResponse, any Error> {
        uploadFailed(503, code: "SlowDown", message: "Please reduce your request rate.")
    }

    /// Seeds a multipart upload of three parts saved in progress, with part 1 stored, of which S3 has part 1, and
    /// scripts its ListParts to answer once the gate returned opens, which the test's end opens too.
    private func seedUploadWhoseListPartsWaits(in harness: ReattachHarness) async throws -> Gate {
        let partSize = MultipartFixture.partSize
        let local = try harness.locals.file("video.mov", size: 2 * partSize + 100)
        await harness.seed(
            [try .upload("upload-1", of: local, partSize: partSize, uploadId: "mpu-1")],
            parts: [PartRecord(transferID: TransferID("upload-1"), number: 1, size: partSize, eTag: "\"etag-1\"")]
        )
        let listGate = Gate()
        addTeardownBlock {
            Task { await listGate.open() }
        }
        harness.s3.always("ListParts") { (_: ListPartsInput) async -> ListPartsOutput in
            await listGate.wait()
            return ListPartsOutput(isTruncated: false, parts: [S3ClientTypes.Part(eTag: "\"etag-1\"", partNumber: 1, size: Int(partSize))])
        }
        return listGate
    }

    /// Seeds a multipart upload saved cancelled, which no handle got, whose upload `mpu-1` is still to be aborted, and
    /// scripts its AbortMultipartUpload to answer once the gate returned opens, which the test's end opens too.
    private func seedCancelledUploadWhoseAbortWaits(in harness: ReattachHarness) async throws -> Gate {
        let local = try harness.locals.file("video.mov", size: MultipartFixture.partSize + 100)
        await harness.seed([try .cancelledMultipart("upload-1", of: local)])
        let abortGate = Gate()
        addTeardownBlock {
            Task { await abortGate.open() }
        }
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) async -> AbortMultipartUploadOutput in
            await abortGate.wait()
            return AbortMultipartUploadOutput()
        }
        return abortGate
    }
}

/// Holds a dispatch queue from its creation until `letGo()`, which resumes it once; the test's end lets it go too.
private final class HeldQueue: Sendable {
    private let queue: DispatchQueue
    private let isHeld = Locked(true)

    init(_ queue: DispatchQueue, for test: XCTestCase) {
        self.queue = queue
        queue.suspend()
        test.addTeardownBlock { [self] in
            letGo()
        }
    }

    func letGo() {
        isHeld.update { held in
            if held {
                queue.resume()
                held = false
            }
        }
    }
}

/// A store that keeps its records in memory, holding its file, whose calls run on a dispatch queue the test can hold:
/// while held, a call waits, with no thread blocked, until the test lets the queue go.
@available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *)
private actor HeldTransferStore: TransferStore {
    private nonisolated let queue = DispatchSerialQueue(label: "HeldTransferStore")
    /// Whether `queue` is suspended, so it is resumed exactly once.
    private nonisolated let isHeld = Locked(false)
    private var table = TransferTable()
    /// The records upserted, in order.
    private(set) var upserts: [TransferRecord] = []

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Holds every call from now on, until `letGo()`.
    nonisolated func hold() {
        isHeld.update { held in
            if !held {
                queue.suspend()
                held = true
            }
        }
    }

    /// Lets the held calls run; does nothing if none are held.
    nonisolated func letGo() {
        isHeld.update { held in
            if held {
                queue.resume()
                held = false
            }
        }
    }

    /// Holds `records`, as an earlier launch left them, without counting them as upserts.
    func seed(_ records: [TransferRecord]) {
        for record in records {
            _ = table.upsert(record)
        }
    }

    func open() throws -> TransferStoreMode {
        .persistent
    }

    func load() throws -> [StoredTransfer] {
        table.load()
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        upserts.append(record)
        return table.upsert(record)
    }

    func upsert(_ part: PartRecord, revision: Int64, updatedAt: Date) throws -> Bool {
        table.upsert(part, revision: revision, updatedAt: updatedAt)
    }

    func delete(_ id: TransferID) throws -> Int64 {
        table.delete(id)
    }

    func purgeTombstones() throws -> Int {
        table.purgeTombstones()
    }

    func close() {}
}
