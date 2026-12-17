//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

/// Startup cleanup (§5.9) of the finished records a store holds, on a fake transport and a manual clock, with S3's calls
/// scripted: when it runs, the aborts it sends for failed and cancelled multipart uploads, and the removal of results no
/// list had for 7 days. The earlier launch is a seeded store; the clock's time is the reference date.
final class StartupCleanupTests: XCTestCase {

    // MARK: - When it runs

    /// Cleanup waits for a client's context, then runs once: a later bind sends nothing more, even for a record whose
    /// abort failed.
    ///
    /// - Given: a delivered cancelled multipart upload's record still to be aborted, `mpu-1`, whose abort S3 fails with
    ///   a 503, a staged file of no transfer, and a coordinator no client is bound to
    /// - When:
    ///    - it reattaches, then client A binds, then client B binds
    /// - Then:
    ///    - before A's bind S3 got no call and the file stays; after it, one abort of `mpu-1`, and the file is gone;
    ///      B's bind sends nothing more, and the store still holds the record with its upload ID
    ///
    func testCleanupWaitsForAClientsContextAndRunsOnce() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered()])
        harness.s3.failsEveryAbort()
        let orphan = try stage("ghost.0.1.download", in: harness.staging)
        let coordinator = harness.makeUnboundCoordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertTrue(exists(orphan))

        let clientA = try harness.makeClient(accessKeyId: "AKIDCLIENTA")
        coordinator.inbox.yield(.bind(clientA.core.context))
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        XCTAssertFalse(exists(orphan))

        let clientB = try harness.makeClient(accessKeyId: "AKIDCLIENTB")
        coordinator.inbox.yield(.bind(clientB.core.context))
        await coordinator.quiesce()
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let stored = await harness.store.stored
        XCTAssertEqual(stored.map(\.uploadId), ["mpu-1"])
        withExtendedLifetime((clientA, clientB)) {}
    }

    /// A store that keeps its records in memory, because another holder has its file, or that can't be read, skips
    /// cleanup as it skips reattach: nothing is aborted, and the staging directory, which another process may use, is
    /// left as it is, even once a later client binds.
    ///
    /// - Given: a memory-only store holding a delivered cancelled multipart upload's record still to be aborted, and a
    ///   store that can't be read, each with a staged file of no transfer in its bucket's staging directory
    /// - When:
    ///    - a client of each lists the transfers, and then another client of the bucket is created, which binds to the
    ///      bucket's coordinator
    /// - Then:
    ///    - neither sends S3 a call, and both files stay
    ///
    func testAMemoryOnlyOrUnreadableStoreSkipsCleanup() async throws {
        let local = try LocalFiles(for: self).file("video.mov", holding: objectBytes(100))
        let memoryOnly = InMemoryTransferStore(mode: .memoryOnly)
        try await memoryOnly.upsert(try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered())
        let stores: [(name: String, store: any TransferStore)] = [("memory-only", memoryOnly), ("unreadable", UnreadableTransferStore())]
        for (name, store) in stores {
            let s3 = ScriptedS3ServiceClient()
            let base = try makeTemporaryDirectory(for: self)
            var dependencies = CoordinatorHarness { _, _ in store }.dependencies
            dependencies.baseDirectory = base
            dependencies.serviceClientOverride = { _ in s3 }
            let orphan = try stage("ghost.0.1.download", in: StagingDirectory(scope: .test, baseDirectory: base))
            let client = try AmplifyS3Client.test(dependencies: dependencies)
            let coordinator = client.coordinator()

            _ = try await client.listTransfers()
            await coordinator.quiesce()
            let later = try AmplifyS3Client.test(dependencies: dependencies)
            await coordinator.quiesce()
            await coordinator.blockingIO.flush()

            XCTAssertEqual(s3.operations, [], name)
            XCTAssertTrue(exists(orphan), name)
            withExtendedLifetime(later) {}
        }
    }

    /// Cleanup starts only once the session's tasks are linked: a client that binds while they are being listed starts
    /// nothing yet, so a transfer that had not run for 7 days fails as stale at the link, though its file changed too.
    ///
    /// - Given: an upload saved in progress 8 days ago whose file has grown since, and a delivered cancelled multipart
    ///   upload's record still to be aborted, `mpu-1`, whose abort S3 confirms, on a coordinator no client is bound to,
    ///   whose session holds its listing
    /// - When:
    ///    - the coordinator lists the transfers; while the session's listing is held, a client binds, and the
    ///      coordinator settles; then the listing goes on
    /// - Then:
    ///    - while the listing is held, S3 got no call, though nothing was left in flight; after it, S3 got the abort of
    ///      `mpu-1`, and the upload fails with `.transfer`, not `.localFile`
    ///
    func testABindBeforeTheLinkStartsNoCleanup() async throws {
        let listGate = Gate()
        let harness = try ReattachHarness(for: self, transport: FakeTransport(listGate: listGate))
        let photo = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let video = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([
            try TransferRecord.upload("upload-1", of: photo, created: 1).written(ago: 8 * 86_400),
            try TransferRecord.cancelledMultipart("upload-2", of: video).markedDelivered()
        ])
        try objectBytes(120).write(to: photo)
        harness.s3.abortsEveryUpload()
        let coordinator = harness.makeUnboundCoordinator()
        let listing = Task { try await coordinator.listTransfers() }
        let held = await waitUntil { harness.transport.waitingListingCount == 1 }
        XCTAssertTrue(held)

        let client = try harness.makeClient()
        coordinator.inbox.yield(.bind(client.core.context))
        // A cleanup the bind started would have its abort and file work in flight, which this waits for.
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.operations, [])
        await listGate.open()
        let listed = try await listing.value
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "transfer")
        withExtendedLifetime(client) {}
    }

    /// Startup cleanup runs from the first read of the store that gives its records, not from one that failed: a store
    /// that can't be read at the first list, as before the device is first unlocked, is cleaned up once, after it is
    /// read at the next list.
    ///
    /// - Given: a store that can't be read yet, holding a delivered cancelled multipart upload's record still to be
    ///   aborted, `mpu-1`, whose abort S3 confirms, and a staged file of no transfer
    /// - When:
    ///    - the transfers are listed, and the coordinator settles; the store can then be read, and the transfers are
    ///      listed twice more
    /// - Then:
    ///    - after the first list, S3 got no call and the file stays; after the second, S3 got the abort of `mpu-1`, the
    ///      record is deleted and the file is gone; the third list sends nothing more
    ///
    func testCleanupRunsOnceFromTheFirstReadThatGivesTheRecords() async throws {
        let locked = Locked(true)
        let harness = try ReattachHarness(for: self, store: RecordingTransferStore(locked: locked))
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered()])
        let orphan = try stage("ghost.data", in: harness.staging)
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        _ = try await client.listTransfers()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.operations, [])
        XCTAssertTrue(exists(orphan))

        locked.update { $0 = false }
        _ = try await client.listTransfers()
        await coordinator.quiesce()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes, ["upload-1"])
        XCTAssertFalse(exists(orphan))

        _ = try await client.listTransfers()
        await coordinator.quiesce()
        XCTAssertEqual(harness.s3.operations, ["AbortMultipartUpload"])
        harness.s3.assertConsumed()
    }

    // MARK: - Pending aborts

    /// A multipart upload found in the store that reattach can't rebuild is failed and kept for a list as its failed
    /// copy, which startup cleanup sees: once a client's context is available, its upload is aborted, and once the abort
    /// clears, or S3 refuses it with `AccessDenied`, the kept record loses its upload ID, so the list that hands it out
    /// deletes it.
    ///
    /// - Given: for each answer, an upload saved in progress at revision 3 with a 4 MiB part size, where the plan keeps
    ///   5 MiB, as upload `mpu-1`, on a coordinator no client is bound to; S3 confirms the abort, or refuses it with
    ///   403 `AccessDenied`
    /// - When:
    ///    - the coordinator reattaches and settles; a client then binds, the coordinator settles, and it lists the
    ///      transfers
    /// - Then:
    ///    - before the bind, S3 got no call; after it, one abort of `mpu-1`; the record was written failed at revision 4
    ///      with `mpu-1`, then at 5 without it; the list has it, failed with `.transfer`, and deletes it
    ///
    func testAnUnrebuiltMultipartRecordIsAbortedOnceAClientCanAndLosesItsUploadId() async throws {
        for refuses in [false, true] {
            let harness = try ReattachHarness(for: self)
            let local = try harness.locals.file("video.mov", size: 2 * MultipartFixture.partSize + 100)
            await harness.seed([try .upload("upload-1", of: local, partSize: 4 * 1_024 * 1_024, uploadId: "mpu-1")])
            if refuses {
                harness.s3.failsEveryAbort(403, code: "AccessDenied")
            } else {
                harness.s3.abortsEveryUpload()
            }
            let coordinator = harness.makeUnboundCoordinator()
            await coordinator.finishReattach()
            await coordinator.quiesce()
            XCTAssertEqual(harness.s3.operations, [], "\(refuses)")

            let client = try harness.makeClient()
            coordinator.inbox.yield(.bind(client.core.context))
            await coordinator.quiesce()
            XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"], "\(refuses)")
            let upserts = await harness.store.upserts
            XCTAssertEqual(upserts.map(\.revision), [4, 5], "\(refuses)")
            XCTAssertEqual(upserts.map(\.state), [.failed, .failed], "\(refuses)")
            XCTAssertEqual(upserts.map(\.uploadId), ["mpu-1", nil], "\(refuses)")

            let listed = try await coordinator.listTransfers()
            XCTAssertEqual(listed.map(\.transferID), ["upload-1"], "\(refuses)")
            let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
            XCTAssertEqual(error.caseName, "transfer", "\(refuses)")
            await coordinator.quiesce()
            let log = await harness.store.log
            XCTAssertEqual(log, ["upsert 4 failed", "upsert 5 failed", "delete"], "\(refuses)")
            harness.s3.assertConsumed()
        }
    }

    /// A delivered failed or cancelled multipart upload's record has its upload aborted, and goes once S3 confirms the
    /// abort, or has no such upload.
    ///
    /// - Given: two delivered records still to be aborted: one cancelled with `mpu-1`, which S3 aborts, and one failed
    ///   with `mpu-2`, whose abort S3 answers with 404 `NoSuchUpload`
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - neither is listed; S3 got one abort of each, naming the bucket and each record's key; both records are
    ///      deleted, with no other write
    ///
    func testADeliveredRecordStillToBeAbortedGoesOnceItsAbortClears() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let failure = S3Error.service("S3 could not complete the request.", "Retry the operation later.")
        let failed = try TransferRecord.upload("upload-2", of: local, key: "public/b.mov", partSize: MultipartFixture.partSize, uploadId: "mpu-2")
            .finished(.failed, error: failure)
        await harness.seed([
            try TransferRecord.cancelledMultipart("upload-1", of: local, key: "public/a.mov").markedDelivered(),
            failed.markedDelivered()
        ])
        harness.s3.always("AbortMultipartUpload") { (input: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            guard input.uploadId == "mpu-1" else {
                throw TransferResponseFailure(statusCode: 404, s3ErrorCode: "NoSuchUpload")
            }
            return AbortMultipartUploadOutput()
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), [])
        let aborts = harness.s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).sorted { ($0.uploadId ?? "") < ($1.uploadId ?? "") }
        XCTAssertEqual(aborts.map(\.uploadId), ["mpu-1", "mpu-2"])
        XCTAssertEqual(aborts.map(\.key), ["public/a.mov", "public/b.mov"])
        XCTAssertEqual(aborts.map(\.bucket), ["my-app-bucket", "my-app-bucket"])
        let writes = await harness.store.writes
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes.sorted(), ["upload-1", "upload-2"])
        XCTAssertEqual(writes.count, 2)
        harness.s3.assertConsumed()
    }

    /// An abort that fails leaves the record as it is, upload ID and all, and the next launch's cleanup aborts it again.
    ///
    /// - Given: a delivered cancelled multipart upload's record still to be aborted, `mpu-1`, whose first abort S3
    ///   answers with a 503 and whose second it confirms
    /// - When:
    ///    - client A lists the transfers and is closed, and its coordinator drains; then client B lists them
    /// - Then:
    ///    - after A, the store holds the record unwritten, with its upload ID; B's coordinator aborts `mpu-1` again,
    ///      and the record goes
    ///
    func testAnAbortThatFailsKeepsTheRecordForTheNextLaunch() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let record = try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered()
        await harness.seed([record])
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        }
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
        var clientA: AmplifyS3Client? = try harness.makeClient()
        let coordinatorA = try XCTUnwrap(clientA).coordinator()
        _ = try await XCTUnwrap(clientA).listTransfers()
        await coordinatorA.quiesce()
        await clientA?.close()
        clientA = nil
        let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
        XCTAssertTrue(drained)
        var stored = await harness.store.stored
        XCTAssertEqual(stored, [record])
        var writes = await harness.store.writes
        XCTAssertEqual(writes, [])

        let clientB = try harness.makeClient()
        _ = try await clientB.listTransfers()
        await clientB.coordinator().quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1", "mpu-1"])
        stored = await harness.store.stored
        XCTAssertEqual(stored, [])
        writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        harness.s3.assertConsumed()
    }

    /// An abort S3 refuses with `AccessDenied`, as without `s3:AbortMultipartUpload`, would be refused at every later
    /// launch too, so it settles the record as a cleared abort does: a delivered record goes, and no later launch
    /// sends the abort again.
    ///
    /// - Given: a delivered cancelled multipart upload's record still to be aborted, `mpu-1`, whose abort S3 refuses
    ///   once with 403 `AccessDenied`
    /// - When:
    ///    - client A lists the transfers and is closed, and its coordinator drains; then client B lists them
    /// - Then:
    ///    - after A, the record is deleted, with no other write, and the store is empty; B's coordinator sends nothing,
    ///      so S3 got one abort of `mpu-1`
    ///
    func testAnAbortS3RefusesSettlesItsRecord() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered()])
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        try await listThenDrain(harness)
        var writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        let stored = await harness.store.stored
        XCTAssertEqual(stored, [])

        let clientB = try harness.makeClient()
        _ = try await clientB.listTransfers()
        await clientB.coordinator().quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        harness.s3.assertConsumed()
    }

    /// Only S3's `AccessDenied` code settles a record whose abort fails: one refused for credentials S3 didn't take,
    /// which new credentials or a corrected clock get past, though it is `S3Error.accessDenied` too, is kept and its
    /// abort sent again at the next launch.
    ///
    /// - Given: a delivered cancelled multipart upload's record still to be aborted, `mpu-1`, whose first abort S3
    ///   answers with 403 `ExpiredToken` and whose second it confirms
    /// - When:
    ///    - client A lists the transfers and is closed, and its coordinator drains; then client B lists them
    /// - Then:
    ///    - after A, the store holds the record unwritten, with its upload ID; B's coordinator aborts `mpu-1` again,
    ///      and the record goes
    ///
    func testAnAbortWithRejectedCredentialsIsSentAgain() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let record = try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered()
        await harness.seed([record])
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "ExpiredToken")
        }
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
        try await listThenDrain(harness)
        var stored = await harness.store.stored
        XCTAssertEqual(stored, [record])
        var writes = await harness.store.writes
        XCTAssertEqual(writes, [])

        let clientB = try harness.makeClient()
        _ = try await clientB.listTransfers()
        await clientB.coordinator().quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1", "mpu-1"])
        stored = await harness.store.stored
        XCTAssertEqual(stored, [])
        writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        harness.s3.assertConsumed()
    }

    /// An abort that keeps failing is given up once its record was last written more than 7 days ago, by the clock's
    /// date, so no abort is sent at every launch for ever: the record goes, and the bucket's lifecycle rule is left to
    /// remove the parts. One written exactly 7 days ago is kept for the next launch.
    ///
    /// - Given: two delivered cancelled multipart uploads' records still to be aborted, `mpu-1` last written 7 days and
    ///   a millisecond before the clock's time, and `mpu-2` exactly 7 days before; S3 fails every abort with a 503
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - both aborts are sent; the first record is deleted, with no other write; the store still holds the second,
    ///      unwritten, with `mpu-2`
    ///
    func testAnAbortThatKeepsFailingIsGivenUpAfterSevenDays() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let kept = try TransferRecord.cancelledMultipart("upload-2", of: local, uploadId: "mpu-2").markedDelivered().written(ago: sevenDays)
        await harness.seed([
            try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered().written(ago: sevenDays + 0.001),
            kept
        ])
        harness.s3.failsEveryAbort()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1", "mpu-2"])
        let writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        let stored = await harness.store.stored
        XCTAssertEqual(stored, [kept])
    }

    /// Cleanup sends at most `cleanupAbortLimit` of its aborts at once, so a store full of them doesn't hold up the
    /// client's other requests; each one that ends sends the next.
    ///
    /// - Given: six delivered cancelled multipart uploads' records still to be aborted, each of its own upload, whose
    ///   aborts S3 holds, then confirms
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then S3 lets the aborts through
    /// - Then:
    ///    - while S3 holds them, four aborts are sent and no other; then the other two follow, and all six records go
    ///
    func testCleanupSendsAtMostFourAbortsAtOnce() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed(try (1 ... 6).map { index in
            try TransferRecord.cancelledMultipart("upload-\(index)", of: local, uploadId: "mpu-\(index)").markedDelivered()
        })
        let abortGate = Gate()
        harness.s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) async -> AbortMultipartUploadOutput in
            await abortGate.wait()
            return AbortMultipartUploadOutput()
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        let sent = await waitUntil { harness.s3.operations.count == TransferCoordinator.cleanupAbortLimit }
        XCTAssertTrue(sent)
        await coordinator.barrier()
        await coordinator.blockingIO.flush()
        XCTAssertEqual(harness.s3.operations.count, 4)
        await abortGate.open()
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, (1 ... 6).map { "mpu-\($0)" })
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes.sorted(), (1 ... 6).map { "upload-\($0)" })
    }

    /// A result a list hands out before cleanup starts, while it waits for a client's context, is delivered: the list
    /// marks it so, and once the bind's cleanup clears its abort, its record goes.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, whose abort S3 confirms, on a coordinator
    ///   no client is bound to
    /// - When:
    ///    - the coordinator lists the transfers, and then a client binds
    /// - Then:
    ///    - the list has it, cancelled, with no S3 call; the bind's cleanup aborts `mpu-1`; the record is written
    ///      delivered at revision 5, then deleted
    ///
    func testAResultListedBeforeCleanupStartsGoesOnceItsAbortClears() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local)])
        harness.s3.abortsEveryUpload()
        let coordinator = harness.makeUnboundCoordinator()

        let listed = try await coordinator.listTransfers()
        await coordinator.quiesce()
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        XCTAssertEqual(harness.s3.operations, [])
        let client = try harness.makeClient()
        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled", "delete"])
        let stored = await harness.store.stored
        XCTAssertEqual(stored, [])
        withExtendedLifetime(client) {}
    }

    /// A transfer this coordinator took in before it read the store settles its own record: cleanup leaves the record
    /// the load read alone, so its upload isn't aborted twice.
    ///
    /// - Given: a multipart upload this coordinator runs, cancelled while its CreateMultipartUpload is held; S3 fails
    ///   its first abort with a 503, and would confirm another
    /// - When:
    ///    - its abort fails, which leaves its record delivered, with `mpu-1`; then the transfers are listed, which reads
    ///      the store and cleans up
    /// - Then:
    ///    - S3 got one abort of `mpu-1` only, and the store still holds the record, upload ID and all, for a later
    ///      coordinator
    ///
    func testARecordOfATransferTakenInBeforeTheLoadIsLeftToIt() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", size: 2 * MultipartFixture.partSize + 100)
        let createGate = Gate()
        harness.s3.once("CreateMultipartUpload") { (_: CreateMultipartUploadInput) async -> CreateMultipartUploadOutput in
            await createGate.wait()
            return CreateMultipartUploadOutput(uploadId: "mpu-1")
        }
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        }
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let operation = client.uploadFile(path: .fromString("public/video.mov"), local: local)
        let creating = await waitUntil { harness.s3.operations.contains("CreateMultipartUpload") }
        XCTAssertTrue(creating)
        operation.cancel()
        await createGate.open()
        let error = try await uploadFailure(of: operation)
        XCTAssertEqual(error.caseName, "cancelled")
        await client.coordinator().quiesce()
        var stored = await harness.store.stored
        XCTAssertEqual(stored.map(\.uploadId), ["mpu-1"])
        XCTAssertEqual(stored.map(\.delivered), [true])

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        stored = await harness.store.stored
        XCTAssertEqual(stored.map(\.uploadId), ["mpu-1"])
    }

    /// A cancelled multipart upload no handle got is aborted too. Once the abort clears, its record loses its upload ID
    /// and stays undelivered, and the entry kept for `listTransfers` matches the store: the list then hands it out once
    /// and deletes it.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, at revision 4, last written an hour ago,
    ///   whose abort S3 confirms
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then the transfers are listed twice
    /// - Then:
    ///    - the record is written at revision 5, without its upload ID and undelivered, dated now, so its 7 days start
    ///      again; the first list has it, its `value` throwing `.cancelled`, and deletes the record; the second list is
    ///      empty
    ///
    func testAnUndeliveredRecordLosesItsUploadIdOnceItsAbortClears() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).written(ago: 3_600)])
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.revision), [5])
        XCTAssertEqual(upserts.map(\.uploadId), [nil])
        XCTAssertEqual(upserts.map(\.delivered), [false])
        XCTAssertEqual(upserts.map(\.state), [.cancelled])
        XCTAssertEqual(upserts.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 0)])
        let listed = try await client.listTransfers()
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        await coordinator.quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled", "delete"])
        let stored = await harness.store.stored
        XCTAssertEqual(stored, [])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
    }

    /// An undelivered record whose abort S3 refuses with `AccessDenied` lets go of its upload as after a cleared abort:
    /// it loses its upload ID, and a list then hands it out once and deletes it, with no other abort.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, at revision 4, last written an hour ago,
    ///   whose abort S3 refuses once with 403 `AccessDenied`
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then the transfers are listed twice
    /// - Then:
    ///    - the record is written at revision 5, without its upload ID and undelivered, dated now; the first list has
    ///      it, its `value` throwing `.cancelled`, and deletes the record; the second list is empty; S3 got one abort
    ///
    func testAnUndeliveredRecordWhoseAbortS3RefusesLosesItsUploadId() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).written(ago: 3_600)])
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: 403, s3ErrorCode: "AccessDenied")
        }
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.revision), [5])
        XCTAssertEqual(upserts.map(\.uploadId), [nil])
        XCTAssertEqual(upserts.map(\.delivered), [false])
        XCTAssertEqual(upserts.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 0)])
        let listed = try await client.listTransfers()
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        await coordinator.quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled", "delete"])
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        harness.s3.assertConsumed()
    }

    /// A list that hands out an undelivered record while its abort is in flight marks it delivered, and the record goes
    /// once the abort clears.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, whose abort S3 holds, then confirms
    /// - When:
    ///    - the transfers are listed while the abort is held, and then it goes through
    /// - Then:
    ///    - the list has it, cancelled, and writes it at revision 5, delivered, with its upload ID; once the abort clears
    ///      the record is deleted
    ///
    func testAnUndeliveredRecordListedWhileItsAbortIsInFlightGoesOnceItClears() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local)])
        let abortGate = Gate()
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) async -> AbortMultipartUploadOutput in
            await abortGate.wait()
            return AbortMultipartUploadOutput()
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        let marked = await waitFor { await harness.store.upserts.count == 1 }
        XCTAssertTrue(marked)
        let upserts = await harness.store.upserts
        XCTAssertEqual(upserts.map(\.revision), [5])
        XCTAssertEqual(upserts.map(\.delivered), [true])
        XCTAssertEqual(upserts.map(\.uploadId), ["mpu-1"])
        await abortGate.open()
        await client.coordinator().quiesce()
        let log = await harness.store.log
        XCTAssertEqual(log, ["upsert 5 cancelled", "delete"])
        harness.s3.assertConsumed()
    }

    /// A completed multipart upload's record keeps its upload ID, but has nothing to abort: S3 made the object from it.
    ///
    /// - Given: a completed multipart upload's record no handle got, which keeps its upload ID `mpu-1`
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - it is listed, completed; S3 got no call, and the record is deleted
    ///
    func testACompletedMultipartUploadIsNotAborted() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let record = try TransferRecord.upload("upload-1", of: local, partSize: MultipartFixture.partSize, uploadId: "mpu-1")
            .finished(.completed, eTag: "\"etag-mpu\"")
        await harness.seed([record])
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-mpu\"")
        await client.coordinator().quiesce()
        XCTAssertEqual(harness.s3.operations, [])
        let log = await harness.store.log
        XCTAssertEqual(log, ["delete"])
    }

    /// Two records that name one upload send one abort, at most one per upload ID (T4), and both go once it clears.
    ///
    /// - Given: two delivered cancelled multipart uploads' records that both name `mpu-1`, whose abort S3 confirms
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - S3 got one abort, and both records are deleted
    ///
    func testRecordsOfOneUploadSendOneAbort() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([
            try TransferRecord.cancelledMultipart("upload-1", of: local).markedDelivered(),
            try TransferRecord.cancelledMultipart("upload-2", of: local).markedDelivered()
        ])
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1"])
        let writes = await harness.store.writes
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes.sorted(), ["upload-1", "upload-2"])
        XCTAssertEqual(writes.count, 2)
    }

    // MARK: - Results no list had for 7 days

    /// A finished record no handle got goes only once it was last written more than 7 days ago, by the clock's date:
    /// exactly 7 days is kept.
    ///
    /// - Given: three completed uploads' records no handle got, last written 7 days less a millisecond, exactly 7 days,
    ///   and 7 days and a millisecond before the clock's time
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the first two are listed, completed; the third isn't, and its record was deleted first, before the list
    ///      deleted the other two
    ///
    func testAFinishedRecordGoesOnlyOnceNoListHadItForMoreThanSevenDays() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let ages: [TimeInterval] = [sevenDays - 0.001, sevenDays, sevenDays + 0.001]
        await harness.seed(try ages.enumerated().map { index, age in
            try TransferRecord.upload("upload-\(index + 1)", of: local, created: TimeInterval(index))
                .finished(.completed, eTag: "\"etag\"")
                .written(ago: age)
        })
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["upload-1", "upload-2"])
        XCTAssertEqual(listed.map { $0.kind.state }, [.completed, .completed])
        let writes = await harness.store.writes
        let deletes = await harness.store.deletes
        XCTAssertEqual(deletes.first, "upload-3")
        XCTAssertEqual(deletes.sorted(), ["upload-1", "upload-2", "upload-3"])
        XCTAssertEqual(writes.count, 3)
    }

    /// A stale result doesn't take one of the 1,000 slots the coordinator keeps results in for `listTransfers`: startup
    /// cleanup removes it anyway, so a fresh one past it is listed in this launch, before it goes stale too.
    ///
    /// - Given: 1,000 completed uploads' records no handle got, last written 10 days ago, then two last written an hour
    ///   ago
    /// - When:
    ///    - the transfers are listed
    /// - Then:
    ///    - the list has the two recent ones; the 1,000 stale records are deleted, and so are the two the list handed
    ///      out
    ///
    func testAStaleResultLeavesItsListSlotToAFreshOne() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        let limit = TransferCoordinator.undeliveredLimit
        var records = try (1 ... limit).map { index in
            try TransferRecord.upload("stale-\(index)", of: local, created: TimeInterval(index)).finished(.completed).written(ago: 10 * 86_400)
        }
        records += try (1 ... 2).map { index in
            try TransferRecord.upload("recent-\(index)", of: local, created: TimeInterval(limit + index)).finished(.completed).written(ago: 3_600)
        }
        await harness.seed(records)
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()
        await client.coordinator().quiesce()

        XCTAssertEqual(listed.map(\.transferID), ["recent-1", "recent-2"])
        let deletes = await harness.store.deletes
        XCTAssertEqual(Set(deletes), Set((1 ... limit).map { "stale-\($0)" } + ["recent-1", "recent-2"]))
        XCTAssertEqual(deletes.count, limit + 2)
    }

    /// A finished multipart upload no list had for more than 7 days is aborted, and its record goes once the abort
    /// clears; a list meanwhile no longer has it.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, last written 8 days ago, whose abort S3
    ///   holds, then confirms
    /// - When:
    ///    - the transfers are listed while the abort is held, and then it goes through
    /// - Then:
    ///    - the list is empty, and the store gets no write until the abort clears; then the record is deleted
    ///
    func testAStaleFinishedMultipartUploadGoesAfterItsAbort() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local).written(ago: 8 * 86_400)])
        let abortGate = Gate()
        harness.s3.once("AbortMultipartUpload") { (_: AbortMultipartUploadInput) async -> AbortMultipartUploadOutput in
            await abortGate.wait()
            return AbortMultipartUploadOutput()
        }
        let client = try harness.makeClient()

        let listed = try await client.listTransfers()

        XCTAssertEqual(listed.map(\.transferID), [])
        var writes = await harness.store.writes
        XCTAssertEqual(writes, [])
        await abortGate.open()
        await client.coordinator().quiesce()
        writes = await harness.store.writes
        XCTAssertEqual(writes, [.delete(TransferID("upload-1"))])
        harness.s3.assertConsumed()
    }

    /// The finished records the coordinator doesn't keep for `listTransfers`, past its limit, are cleaned up too: one no
    /// list had for more than 7 days goes after its abort, and a recent one loses its upload ID once its abort clears.
    ///
    /// - Given: 1,000 completed uploads' records no handle got, then two cancelled multipart uploads' records past the
    ///   limit, `mpu-1` last written 8 days ago and `mpu-2` an hour ago, whose aborts S3 confirms
    /// - When:
    ///    - the coordinator reattaches and cleans up
    /// - Then:
    ///    - S3 got both aborts; the first record is deleted, and the second written at revision 5 without its upload ID,
    ///      still undelivered, dated now; no other record is written
    ///
    func testFinishedRecordsPastTheListsLimitAreCleanedUpToo() async throws {
        let harness = try ReattachHarness(for: self)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        let limit = TransferCoordinator.undeliveredLimit
        var records = try (1 ... limit).map { index in
            try TransferRecord.upload("kept-\(index)", of: local, created: TimeInterval(index)).finished(.completed)
        }
        let stale = try TransferRecord.upload("stale", of: local, partSize: MultipartFixture.partSize, uploadId: "mpu-1", created: 2_000)
            .finished(.cancelled, error: UploadMachine.cancelled)
            .written(ago: 8 * 86_400)
        let recent = try TransferRecord.upload("recent", of: local, partSize: MultipartFixture.partSize, uploadId: "mpu-2", created: 2_001)
            .finished(.cancelled, error: UploadMachine.cancelled)
            .written(ago: 3_600)
        records += [stale, recent]
        await harness.seed(records)
        harness.s3.abortsEveryUpload()
        let client = try harness.makeClient()
        let coordinator = client.coordinator()

        await coordinator.finishReattach()
        await coordinator.quiesce()

        XCTAssertEqual(harness.s3.abortedUploadIds, ["mpu-1", "mpu-2"])
        let writes = await harness.store.writes
        XCTAssertEqual(writes.count, 2)
        XCTAssertTrue(writes.contains(.delete(TransferID("stale"))))
        let rewritten = await harness.store.upserts
        XCTAssertEqual(rewritten.map(\.id), [TransferID("recent")])
        XCTAssertEqual(rewritten.map(\.revision), [5])
        XCTAssertEqual(rewritten.map(\.uploadId), [nil])
        XCTAssertEqual(rewritten.map(\.delivered), [false])
        XCTAssertEqual(rewritten.map(\.updatedAt), [Date(timeIntervalSinceReferenceDate: 0)])
    }

    /// A store write of the cleanup's that fails is the writer's to log, as for any transfer, and fails nothing: the
    /// result is still listed, once.
    ///
    /// - Given: a cancelled multipart upload's record no handle got, `mpu-1`, whose abort S3 confirms, in a store that
    ///   fails the write of the record without its upload ID
    /// - When:
    ///    - the coordinator reattaches and cleans up, and then the transfers are listed twice
    /// - Then:
    ///    - the writer logs that the transfer is no longer saved; the first list has it, its `value` throwing
    ///      `.cancelled`, and the second is empty
    ///
    func testAStoreWriteThatFailsDuringCleanupFailsNothing() async throws {
        let logs = RecordingLogSink.shared
        let store = RecordingTransferStore { $0.id == TransferID("upload-1") && $0.uploadId == nil }
        let harness = try ReattachHarness(for: self, store: store)
        let local = try harness.locals.file("video.mov", holding: objectBytes(100))
        await harness.seed([try TransferRecord.cancelledMultipart("upload-1", of: local)])
        harness.s3.abortsEveryUpload()
        let before = logs.recorded.count
        let client = try harness.makeClient()
        let coordinator = client.coordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()

        let upserts = await store.upserts
        XCTAssertEqual(upserts.map(\.uploadId), [nil])
        XCTAssertTrue(logs.recorded.dropFirst(before).contains { $0.contains("Transfer upload-1 is no longer saved") })
        let listed = try await client.listTransfers()
        XCTAssertEqual(listed.map(\.transferID), ["upload-1"])
        let error = try await uploadFailure(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(error.caseName, "cancelled")
        let again = try await client.listTransfers()
        XCTAssertEqual(again.map(\.transferID), [])
    }

    // MARK: - Logs

    /// The check's count is of the uploads it found unfinished: one that ended while its file was checked, and is gone,
    /// isn't failed or counted.
    ///
    /// - Given: an upload saved in progress whose session still runs its attempt 1's task, and whose file has grown
    ///   since, on a coordinator no client is bound to, linked; and the blocking-I/O queue held
    /// - When:
    ///    - a client binds, which starts the cleanup, whose check waits for the queue; the task's 200 comes, and the
    ///      upload, with no handle, is kept for a list and gone from the running transfers; then the queue goes on
    /// - Then:
    ///    - the upload completed with that response, and the check logs that it found no upload whose file is missing or
    ///      changed
    ///
    func testAnUploadThatEndsWhileItsFileIsCheckedIsNotCounted() async throws {
        let logs = RecordingLogSink.shared
        let id = "upload-1"
        let harness = try ReattachHarness(for: self, transport: FakeTransport(earlierTasks: [earlierTag(id).taskDescription]))
        let local = try harness.locals.file("photo.jpg", holding: objectBytes(100))
        await harness.seed([try TransferRecord.upload(id, of: local)])
        try objectBytes(120).write(to: local)
        let coordinator = harness.makeUnboundCoordinator()
        await coordinator.finishReattach()
        await coordinator.quiesce()
        XCTAssertEqual(harness.transport.resumedTags, [earlierTag(id)])
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        coordinator.blockingIO.queue.async { hold.wait() }
        let before = logs.recorded.count
        let client = try harness.makeClient()

        coordinator.inbox.yield(.bind(client.core.context))
        await coordinator.barrier()
        harness.transport.emit(.completed(earlierTag(id), uploaded(headers: ["ETag": "\"etag-1\""])))
        let gone = await waitFor { await !coordinator.holds(TransferID(id)) }
        XCTAssertTrue(gone)
        hold.signal()
        await coordinator.quiesce()

        let listed = try await coordinator.listTransfers()
        let result = try await boundedValue(of: try XCTUnwrap(listed.first).uploadOperation())
        XCTAssertEqual(result.item.eTag, "\"etag-1\"")
        let lines = logs.recorded.dropFirst(before)
        XCTAssertTrue(lines.contains { $0.hasSuffix("found 0 unfinished uploads of its store whose local file is missing or changed.") }, "\(lines)")
        withExtendedLifetime(client) {}
    }

    /// Cleanup's logs give counts only: no key, no path.
    ///
    /// - Given: a delivered cancelled multipart upload's record still to be aborted, whose abort S3 confirms, a
    ///   completed record no list had for 8 days, an upload saved in progress 8 days ago with no task left, a paused
    ///   upload whose file has grown since, each of its own key, and a staged file of no transfer
    /// - When:
    ///    - a client lists the transfers
    /// - Then:
    ///    - the coordinator's lines count one stale transfer at the link, one abort, one removal and one file to check as
    ///      cleanup starts, one changed file and one deleted entry; none names a key or a path
    ///
    func testCleanupLogsCountsOnly() async throws {
        let logs = RecordingLogSink.shared
        let harness = try ReattachHarness(for: self)
        let video = try harness.locals.file("video.mov", holding: objectBytes(100))
        let stale = try harness.locals.file("stale.jpg", holding: objectBytes(100))
        let changed = try harness.locals.file("changed.jpg", holding: objectBytes(100))
        let keys = ["secret-key", "other-key", "stale-key", "changed-key"]
        await harness.seed([
            try TransferRecord.cancelledMultipart("upload-1", of: video, key: "public/secret-key.mov").markedDelivered(),
            try TransferRecord.upload("upload-2", of: video, key: "public/other-key.jpg", created: 1).finished(.completed).written(ago: 8 * 86_400),
            try TransferRecord.upload("upload-3", of: stale, key: "public/stale-key.jpg", created: 2).written(ago: 8 * 86_400),
            try TransferRecord.upload("upload-4", of: changed, key: "public/changed-key.jpg", state: .paused, created: 3)
        ])
        try objectBytes(120).write(to: changed)
        harness.s3.abortsEveryUpload()
        try stage("ghost.0.1.download", in: harness.staging)
        let before = logs.recorded.count
        let client = try harness.makeClient()

        _ = try await client.listTransfers()
        await client.coordinator().quiesce()

        let lines = logs.recorded.dropFirst(before).filter { $0.contains("Transfer coordinator ") }
        let expected = [
            "linked 2 loaded transfers to the session's 0 tasks, 0 of which were of no transfer; 1 that had not run for more than 7 days failed.",
            "starts its cleanup: 1 finished transfers' multipart uploads to abort, 1 finished transfers no list had for more than 7 days "
                + "to remove, and 1 uploads' local files to check.",
            "found 1 unfinished uploads of its store whose local file is missing or changed.",
            "deleted 1 of the 1 entries of its staging directory, which no transfer needs, and any copy across volumes a killed "
                + "download left beside the local file of 0 loaded downloads."
        ]
        for line in expected {
            XCTAssertTrue(lines.contains { $0.hasSuffix(line) }, "\(line) is not in \(lines)")
        }
        for line in lines {
            XCTAssertFalse(line.contains("/"), line)
            for key in keys {
                XCTAssertFalse(line.contains(key), line)
            }
        }
    }
}

/// Has a client of `harness` list the transfers, which cleans up its store, then closes it and waits until its
/// coordinator has drained, so the store is closed for the next client.
private func listThenDrain(_ harness: ReattachHarness, file: StaticString = #filePath, line: UInt = #line) async throws {
    var client: AmplifyS3Client? = try harness.makeClient()
    let coordinator = try XCTUnwrap(client).coordinator()
    _ = try await XCTUnwrap(client).listTransfers()
    await coordinator.quiesce()
    await client?.close()
    client = nil
    let drained = await waitUntil { harness.registry.coordinatorCount == 0 }
    XCTAssertTrue(drained, file: file, line: line)
}

private extension S3Transfer.Kind {
    /// The state of the transfer's operation.
    var state: S3TransferState {
        switch self {
        case .upload(let operation):
            operation.state
        case .download(let operation):
            operation.state
        }
    }
}
