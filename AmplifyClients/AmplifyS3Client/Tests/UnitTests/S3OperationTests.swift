//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class S3OperationTests: XCTestCase {

    /// The operation's ID, state, progress and value are its handle's.
    ///
    /// - Given: an operation on a waiting handle, with a stream from the operation consumed by a task
    /// - When:
    ///    - the handle stores two updates and then a result
    /// - Then:
    ///    - `transferID` is the handle's ID, `state` follows each snapshot, the stream gets every snapshot and ends, and
    ///      `value` returns the handle's result
    ///
    func testTheOperationReadsItsHandle() async throws {
        let handle = TransferHandle<S3UploadResult>(id: TransferID("upload-1"), initial: .waiting, control: RecordingTransferControl())
        let operation = S3Operation(handle: handle)
        XCTAssertEqual(operation.transferID, "upload-1")
        XCTAssertEqual(operation.state, .waiting)

        let (recorder, consumer) = startRecording(operation.progress)
        let started = await waitUntil { recorder.snapshots == [.waiting] }
        XCTAssertTrue(started)
        handle.update(.inProgress(40))
        XCTAssertEqual(operation.state, .inProgress)
        let moved = await waitUntil { recorder.snapshots.count == 2 }
        XCTAssertTrue(moved)
        handle.update(.paused(40))
        XCTAssertEqual(operation.state, .paused)
        let paused = await waitUntil { recorder.snapshots.count == 3 }
        XCTAssertTrue(paused)

        let result = S3UploadResult(item: S3Item(path: "public/a.jpg", size: 100, eTag: "\"etag\""))
        handle.finish(.success(result), final: .completed)
        XCTAssertEqual(operation.state, .completed)
        let value = try await bounded { try await operation.value }
        XCTAssertEqual(value, result)
        let ended = await recorder.waitForEnd(of: consumer)
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.snapshots, [.waiting, .inProgress(40), .paused(40), .completed])
    }

    /// The operation's controls send their commands through its handle, in order, until the transfer finishes.
    ///
    /// - Given: an operation on a handle in progress
    /// - When:
    ///    - `pause()`, `resume()` and `cancel()` are called, the handle finishes, and each is called again
    /// - Then:
    ///    - the control got pause, resume and cancel, with the transfer's ID, and nothing after the finish
    ///
    func testTheControlsSendCommandsThroughTheHandle() {
        let control = RecordingTransferControl()
        let id = TransferID("upload-2")
        let operation = S3Operation(handle: TransferHandle<S3UploadResult>(id: id, initial: .inProgress(10), control: control))
        operation.pause()
        operation.resume()
        operation.cancel()
        operation.handle.finish(.failure(.cancelled("The transfer was cancelled.", "Start it again.")), final: .cancelled(10))
        operation.pause()
        operation.resume()
        operation.cancel()

        withExtendedLifetime(operation) {
            XCTAssertEqual(control.events, [.command(.pause, id), .command(.resume, id), .command(.cancel, id)])
        }
    }

    /// The operation holds its handle: the handle lives as long as the operation, and its release reaches the control
    /// once.
    ///
    /// - Given: an operation, and only a weak reference to its handle
    /// - When:
    ///    - the operation is released
    /// - Then:
    ///    - the handle lived until then, and the control got `handleReleased` once, with no command
    ///
    func testAnOperationHoldsItsHandle() {
        let control = RecordingTransferControl()
        let id = TransferID("upload-3")
        weak var weakHandle: TransferHandle<S3UploadResult>?
        do {
            let operation = S3Operation(handle: TransferHandle<S3UploadResult>(id: id, initial: .waiting, control: control))
            weakHandle = operation.handle
            withExtendedLifetime(operation) {
                XCTAssertNotNil(weakHandle)
                XCTAssertTrue(control.events.isEmpty)
            }
        }
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(id)])
    }

    /// A stream that is being consumed keeps the transfer's handle alive after its operation is released, and still
    /// gets every update and the final snapshot.
    ///
    /// - Given: an operation whose progress stream a task consumes, and only weak references to the operation and its
    ///   handle
    /// - When:
    ///    - the operation is released, and the handle then stores an update and finishes
    /// - Then:
    ///    - the operation is gone but the handle is not; the consumer gets the update and the final snapshot, and its
    ///      stream ends; then the handle is gone too, and the control heard of its release once
    ///
    func testADroppedOperationStillDeliversToALiveConsumer() async {
        let control = RecordingTransferControl()
        let id = TransferID("upload-4")
        weak var weakOperation: S3Operation<S3UploadResult>?
        weak var weakHandle: TransferHandle<S3UploadResult>?
        let recorder: ProgressRecorder
        let consumer: Task<Void, Never>
        do {
            let operation = S3Operation(handle: TransferHandle<S3UploadResult>(id: id, initial: .waiting, control: control))
            weakOperation = operation
            weakHandle = operation.handle
            (recorder, consumer) = startRecording(operation.progress)
        }
        let started = await waitUntil { recorder.snapshots == [.waiting] }
        XCTAssertTrue(started)
        XCTAssertNil(weakOperation)
        XCTAssertNotNil(weakHandle)

        weakHandle?.update(.inProgress(60))
        let updated = await waitUntil { recorder.snapshots == [.waiting, .inProgress(60)] }
        XCTAssertTrue(updated)
        weakHandle?.finish(.success(S3UploadResult(item: S3Item(path: "public/b.jpg"))), final: .completed)

        let ended = await recorder.waitForEnd(of: consumer)
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.snapshots, [.waiting, .inProgress(60), .completed])
        XCTAssertNil(weakHandle)
        XCTAssertEqual(control.events, [.released(id)])
    }

    /// An operation built with `init(failedWith:)`, as a closed client's transfer APIs return, is on a handle that has
    /// already finished.
    ///
    /// - Given: two operations built with `init(failedWith:)` and the closed client's error
    /// - When:
    ///    - one's controls are called, its progress is read twice, its value is awaited twice, and its handle is asked
    ///      to finish again
    /// - Then:
    ///    - state is `.failed`; each stream yields one `(0, nil, .failed)` snapshot and ends; value throws the error
    ///      both times; the second finish is refused; and each operation has its own UUID `transferID`
    ///
    func testAFailedOperationHasAlreadyFinished() async {
        let closed = ExpectedS3Error(
            caseName: "configuration",
            description: "This AmplifyS3Client is closed.",
            suggestion: "Create a new AmplifyS3Client, and use it instead of this one."
        )
        let operation = S3Operation<S3UploadResult>(failedWith: ClientLifecycle.closedClient)
        let other = S3Operation<S3UploadResult>(failedWith: ClientLifecycle.closedClient)
        operation.pause()
        operation.resume()
        operation.cancel()

        XCTAssertEqual(operation.state, .failed)
        for _ in 0 ..< 2 {
            let snapshots = try? await bounded {
                var snapshots: [S3TransferProgress] = []
                for await snapshot in operation.progress {
                    snapshots.append(snapshot)
                }
                return snapshots
            }
            XCTAssertEqual(snapshots, [S3TransferProgress(transferredBytes: 0, totalBytes: nil, state: .failed)])
            do {
                _ = try await bounded { try await operation.value }
                XCTFail("Expected an error")
            } catch {
                assertS3Error(error, closed)
            }
        }
        XCTAssertFalse(operation.handle.finish(.success(S3UploadResult(item: S3Item(path: "public/a.jpg"))), final: .completed))
        XCTAssertEqual(operation.state, .failed)
        XCTAssertNotNil(UUID(uuidString: operation.transferID))
        XCTAssertNotEqual(operation.transferID, other.transferID)
    }
}
