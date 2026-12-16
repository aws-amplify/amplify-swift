//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class TransferCoordinatorSessionTests: XCTestCase {

    /// A session the system invalidates while the coordinator is live is let go, and the next task opens a new one.
    ///
    /// - Given: a client whose transfer ran to its end on the scope's session
    /// - When:
    ///    - the session reports `.invalidated`, as one the system invalidated does, and then a second transfer is
    ///      submitted
    /// - Then:
    ///    - a second session was opened for the second transfer, which completes, and the coordinator is still live
    ///
    func testASessionTheSystemInvalidatesIsReplacedForTheNextTask() async throws {
        let harness = CoordinatorHarness(transport: .completingEveryTask())
        let client = try harness.makeClient()
        let first = client.submit(harness.machine())
        _ = try await first.handle.value
        await first.coordinator.quiesce()
        XCTAssertEqual(harness.transport.openCount, 1)

        harness.transport.emit(.invalidated)
        await first.coordinator.barrier()
        let second = client.submit(harness.machine())
        _ = try await second.handle.value

        XCTAssertTrue(second.coordinator === first.coordinator)
        XCTAssertEqual(harness.transport.openCount, 2)
        XCTAssertEqual(harness.log.lines(for: second.id), ["start", "created 1", "completed 1 200"])
        let phase = await first.coordinator.phase
        XCTAssertEqual(phase, .live)
    }
}
