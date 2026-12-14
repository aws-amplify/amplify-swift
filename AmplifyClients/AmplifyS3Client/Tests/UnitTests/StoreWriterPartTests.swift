//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class StoreWriterPartTests: XCTestCase {

    /// A part write saves the part as its transfer's revision, in order with the transfer's other writes.
    ///
    /// - Given: a writer over a store that logs its calls
    /// - When:
    ///    - a transfer's record is written at revision 1, then its parts 1 and 2 at revisions 2 and 3
    /// - Then:
    ///    - the store was called in that order, every write was acknowledged in order, and the store holds the record
    ///      at revision 3 with both parts
    ///
    func testAPartWriteSavesThePartAtItsRevision() async throws {
        let store = ScriptedTransferStore()
        let acknowledged = TokenLog()
        let writer = StoreWriter(predecessor: nil, makeStore: { store }, acknowledge: { acknowledged.append($0) })
        let first = PartRecord.make("a", 1, eTag: "\"etag-1\"")
        let second = PartRecord.make("a", 2)
        let writes: [StoreWriter.Write] = [
            .upsert(.make("a")),
            .part(first, revision: 2, updatedAt: partWritten),
            .part(second, revision: 3, updatedAt: partWritten)
        ]
        for (number, write) in writes.enumerated() {
            XCTAssertTrue(writer.enqueue(write, token: StoreToken(transfer: TransferID("a"), write: UInt64(number + 1))))
        }
        await writer.flush()

        let calls = await store.calls
        XCTAssertEqual(calls, ["upsert a 1", "part a 1 2", "part a 2 3"])
        XCTAssertEqual(acknowledged.tokens.map(\.write), [1, 2, 3])
        let saved = try await store.load()
        XCTAssertEqual(saved.map(\.record.revision), [3])
        XCTAssertEqual(saved.first?.parts, [first, second])
    }
}
