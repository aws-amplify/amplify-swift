//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// Whose credentials a transfer found in the store runs with (§5.9, §5.10's binding): the first open client bound to
/// its coordinator, else the first open one registered for its bucket, never a closed or released one, which it then
/// keeps, with that client's stall timeout. Each test tells the clients apart by their access key IDs, which the
/// presigned PUT's `X-Amz-Credential` names.
final class ReattachCredentialsTests: XCTestCase {

    /// A client bound to the coordinator is taken before one only registered for the bucket, even one registered
    /// earlier.
    ///
    /// - Given: an upload saved paused, client X, which never uses the bucket, and client Y, both created before the
    ///   bucket's coordinator
    /// - When:
    ///    - Y lists the transfers, which binds it, and resumes the upload
    /// - Then:
    ///    - the upload's PUT is signed with Y's key
    ///
    func testABoundClientIsTakenBeforeARegisteredOne() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: local, state: .paused)])
        let clientX = try harness.makeClient(accessKeyId: "AKIDCLIENTX")
        let clientY = try harness.makeClient(accessKeyId: "AKIDCLIENTY")

        let listed = try await clientY.listTransfers()
        try XCTUnwrap(listed.first).uploadOperation().resume()
        await clientY.coordinator().quiesce()

        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTY"])
        withExtendedLifetime((clientX, clientY)) {}
    }

    /// A transfer found in the store keeps the context it took for its later requests, even once that client is
    /// closed and another client binds, as a transfer a client started keeps its client's (D16).
    ///
    /// - Given: an upload saved in progress with no task, listed by client A, whose PUT is signed with A's key
    /// - When:
    ///    - A closes, client B is created, which binds, and the PUT fails with a lost connection, so the next attempt
    ///      presigns again after its backoff
    /// - Then:
    ///    - the next PUT is signed with A's key too
    ///
    func testATransferFoundInTheStoreKeepsTheContextItTook() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let clientA = try harness.makeClient(accessKeyId: "AKIDCLIENTA")
        let coordinator = clientA.coordinator()
        _ = try await clientA.listTransfers()
        await coordinator.quiesce()
        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTA"])

        await clientA.close()
        let clientB = try harness.makeClient(accessKeyId: "AKIDCLIENTB")
        await coordinator.barrier()
        harness.transport.emit(.completed(earlierTag("upload-1"), .failure(URLError(.networkConnectionLost))))
        let clock = harness.coordinators.clock
        let armed = await waitUntil { clock.deadlines.count == 1 }
        XCTAssertTrue(armed, "\(clock.deadlines)")
        clock.advance(to: clock.deadlines.first ?? 0)
        let made = await waitUntil { harness.transport.madeTags.count == 2 }
        XCTAssertTrue(made, "\(harness.transport.madeTags)")

        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTA", "AKIDCLIENTA"])
        withExtendedLifetime((clientA, clientB)) {}
    }

    /// A transfer saved in one `cacheIdentifier`'s store takes only the credentials of a client with that identifier:
    /// another user's client of the bucket, and one with none, neither list it nor sign its requests.
    ///
    /// - Given: an upload saved paused in the store of the `cacheIdentifier` "user-a", and clients of the bucket with
    ///   "user-b" and with none, created first
    /// - When:
    ///    - the two list the bucket's transfers, then a client with "user-a" lists them and resumes the upload
    /// - Then:
    ///    - the first two lists are empty; A's has the upload, and its PUT is signed with A's key alone
    ///
    func testASavedTransferTakesOnlyAClientWithItsCacheIdentifier() async throws {
        let userA = TransferScope(bucket: "my-app-bucket", region: "us-east-1", cacheIdentifier: "user-a")
        let harness = try ReattachHarness(for: self, storeScope: userA)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: local, state: .paused)])
        let clientB = try harness.makeClient(accessKeyId: "AKIDCLIENTB", options: AmplifyS3ClientOptions(cacheIdentifier: "user-b"))
        let shared = try harness.makeClient(accessKeyId: "AKIDSHARED")

        let listedByB = try await clientB.listTransfers()
        let listedByShared = try await shared.listTransfers()
        let clientA = try harness.makeClient(accessKeyId: "AKIDCLIENTA", options: AmplifyS3ClientOptions(cacheIdentifier: "user-a"))
        let listed = try await clientA.listTransfers()
        try XCTUnwrap(listed.first { $0.transferID == "upload-1" }).uploadOperation().resume()
        await clientA.coordinator(for: userA).quiesce()

        XCTAssertEqual(listedByB.map(\.transferID), [])
        XCTAssertEqual(listedByShared.map(\.transferID), [])
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTA"])
        withExtendedLifetime((clientB, shared)) {}
    }

    /// A client released without `close()` is skipped as a closed one is, even while a transfer it started keeps its
    /// context alive: a transfer found in the store takes the next open client's.
    ///
    /// - Given: an upload saved paused, and client A, whose own upload runs, which the app then releases
    /// - When:
    ///    - client B lists the transfers and resumes the saved upload
    /// - Then:
    ///    - A's context is alive and closed, and the saved upload's PUT is signed with B's key
    ///
    func testAReleasedClientsContextIsSkippedWhileItsTransferRuns() async throws {
        let harness = try ReattachHarness(for: self)
        let earlier = try harness.locals.file("earlier.jpg", holding: objectBytes(10))
        let running = try harness.locals.file("running.jpg", holding: objectBytes(10))
        await harness.seed([try .upload("upload-1", of: earlier, state: .paused)])
        var clientA: AmplifyS3Client? = try harness.makeClient(accessKeyId: "AKIDCLIENTA")
        let upload = try XCTUnwrap(clientA).uploadFile(path: .fromString("public/running.jpg"), local: running)
        let coordinator = try XCTUnwrap(clientA).coordinator()
        await coordinator.quiesce()
        weak var contextA: ServiceContext?
        contextA = clientA?.core.context
        clientA = nil
        await coordinator.quiesce()
        XCTAssertEqual(contextA?.isClosed, true)

        let clientB = try harness.makeClient(accessKeyId: "AKIDCLIENTB")
        let listed = try await clientB.listTransfers()
        try XCTUnwrap(listed.first { $0.transferID == "upload-1" }).uploadOperation().resume()
        await coordinator.quiesce()

        XCTAssertEqual(credentials(harness.transport), ["AKIDCLIENTA", "AKIDCLIENTB"])
        withExtendedLifetime((upload, clientB)) {}
    }

    /// A rebuilt upload takes the stall timeout of the client whose context it takes, since its own isn't saved: one
    /// whose PUT has sent bytes and then makes no progress for it fails with reason `.stall`.
    ///
    /// - Given: an upload of 100 bytes saved in progress with no task, and a client with a 60 s stall timeout
    /// - When:
    ///    - the client lists the transfers, so the upload's new PUT runs from 0 s, when it reports 10 bytes sent, and
    ///      the clock reaches 50 s, where the watchdog's window opens, then 60 s
    /// - Then:
    ///    - the upload fails with `.transfer`, reason `.stall`
    ///
    func testARebuiltUploadTakesItsClientsStallTimeout() async throws {
        let harness = try ReattachHarness(for: self, transport: FakeTransport(onResume: { [.progress($0, bytes: 10, total: 100)] }))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        await coordinator.quiesce()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(harness.transport.madeTags, [earlierTag("upload-1")])
        let opening = await coordinator.wakeDeadline
        XCTAssertEqual(opening, seconds(50))
        harness.coordinators.clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)
        harness.coordinators.clock.advance(to: seconds(60))

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
    }

    /// A rebuilt upload that adopts its earlier launch's PUT takes its client's stall timeout as it links, though no
    /// request of that attempt needs credentials: one whose adopted PUT has sent bytes and then makes no progress for
    /// it fails with `.stall`.
    ///
    /// - Given: an upload of 100 bytes saved in progress whose attempt 1's task the session still runs, having sent 40
    ///   of them, and a client with a 60 s stall timeout
    /// - When:
    ///    - the client lists the transfers at 0 s, which adopts the task, and the clock reaches 50 s, where the
    ///      watchdog's window opens, then 60 s, with no progress
    /// - Then:
    ///    - the adopted task is resumed and none made, and the upload counts its 40 bytes; it fails with `.transfer`,
    ///      reason `.stall`
    ///
    func testAnUploadThatAdoptsItsTaskTakesItsClientsStallTimeout() async throws {
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription], bytesSent: { _ in 40 })
        let harness = try ReattachHarness(for: self, transport: transport)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        let coordinator = client.coordinator()

        let listed = try await client.listTransfers()
        await coordinator.quiesce()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag("upload-1")])
        XCTAssertEqual(harness.transport.madeTags, [])
        XCTAssertEqual(operation.handle.snapshot, S3TransferProgress(transferredBytes: 40, totalBytes: 100, state: .inProgress))
        let opening = await coordinator.wakeDeadline
        XCTAssertEqual(opening, seconds(50))
        harness.coordinators.clock.advance(to: seconds(50))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(60) }
        XCTAssertTrue(windowOpened)
        harness.coordinators.clock.advance(to: seconds(60))

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
    }

    /// A rebuilt upload that adopted its PUT with no open client for its bucket takes the stall timeout of the first
    /// client that binds, armed from the bind.
    ///
    /// - Given: an upload of 100 bytes saved in progress whose attempt 1's task the session still runs, having sent 40
    ///   of them, on a coordinator no client is bound or registered for
    /// - When:
    ///    - it reattaches, adopting the task, and at 5 s a client with a 60 s stall timeout binds
    /// - Then:
    ///    - before the bind nothing is armed; from it the watchdog's window opens at 55 s; at 65 s, with no progress,
    ///      the upload fails with `.transfer`, reason `.stall`
    ///
    func testAnAdoptedUploadTakesTheStallTimeoutOfAClientThatBindsLater() async throws {
        let transport = FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription], bytesSent: { _ in 40 })
        let harness = try ReattachHarness(for: self, transport: transport)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let coordinator = harness.makeUnboundCoordinator()
        let listed = try await coordinator.listTransfers()
        await coordinator.quiesce()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag("upload-1")])
        let unbound = await coordinator.wakeDeadline
        XCTAssertNil(unbound)

        let clock = harness.coordinators.clock
        clock.advance(to: seconds(5))
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.quiesce()
        let opening = await coordinator.wakeDeadline
        XCTAssertEqual(opening, seconds(55))
        clock.advance(to: seconds(55))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(65) }
        XCTAssertTrue(windowOpened)
        clock.advance(to: seconds(65))

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
        withExtendedLifetime(client) {}
    }

    /// A rebuilt upload whose adopted PUT has sent nothing isn't watched until the PUT sends: URLSession may hold the
    /// task back, past the session's connections per host, or in a background session that starts it later. From its
    /// first progress report it is, and it stalls once it sends nothing more for the client's stall timeout.
    ///
    /// - Given: an upload of 100 bytes saved in progress whose attempt 1's task the session still runs, having sent
    ///   none of them, and a client with a 60 s stall timeout
    /// - When:
    ///    - the client lists the transfers at 0 s, which adopts the task, and the clock reaches 120 s; the task then
    ///      reports 10 bytes sent, and nothing more
    /// - Then:
    ///    - until the report nothing is armed, and the upload is in progress, its task neither cancelled nor made
    ///      again; from the report the watchdog's window opens at 170 s, and at 180 s the upload fails with
    ///      `.transfer`, reason `.stall`
    ///
    func testAnAdoptedUploadIsWatchedOnlyOnceItsTaskSendsBytes() async throws {
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag("upload-1").taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try .upload("upload-1", of: local)])
        let client = try harness.makeClient(options: .uploads(threshold: 100, stallTimeout: 60))
        let coordinator = client.coordinator()
        let clock = harness.coordinators.clock

        let listed = try await client.listTransfers()
        await coordinator.quiesce()
        let operation = try XCTUnwrap(listed.first).uploadOperation()
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag("upload-1")])
        let unarmed = await coordinator.wakeDeadline
        XCTAssertNil(unarmed)
        clock.advance(to: seconds(120))
        await coordinator.quiesce()
        XCTAssertEqual(operation.state, .inProgress)
        XCTAssertEqual(harness.transport.cancelledTags, [])
        XCTAssertEqual(harness.transport.madeTags, [])

        harness.transport.emit(.progress(earlierTag("upload-1"), bytes: 10, total: 100))
        let armed = await waitFor { await coordinator.wakeDeadline == seconds(170) }
        XCTAssertTrue(armed)
        clock.advance(to: seconds(170))
        let windowOpened = await waitFor { await coordinator.wakeDeadline == seconds(180) }
        XCTAssertTrue(windowOpened)
        clock.advance(to: seconds(180))

        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "transfer")
        XCTAssertEqual((error.underlyingError as? TransferFailure)?.reason, .stall)
    }

    /// The access key ID each made task's presigned PUT names, in the order the tasks were made.
    private func credentials(_ transport: FakeTransport) -> [String] {
        transport.madeRequests.map { request in
            let credential = queryItems(of: request.upload?.request.url)["X-Amz-Credential"] ?? ""
            return String(credential.prefix { $0 != "/" })
        }
    }
}
