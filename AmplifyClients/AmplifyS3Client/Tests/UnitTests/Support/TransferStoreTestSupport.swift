//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
@preconcurrency import SQLite
import XCTest

/// The scopes store tests use: `my-photos` in `us-east-1`, whose hash is the golden one, and another bucket in the same
/// region.
extension TransferScope {
    static let photos = TransferScope(bucket: "my-photos", region: "us-east-1")
    static let videos = TransferScope(bucket: "my-videos", region: "us-east-1")
}

/// A home directory that exists on no machine, so tests never depend on the real one.
let testHome = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

/// When a test writes a part, unless it needs a date of its own: 100 seconds after the reference date, later than
/// `TransferRecord.make`'s.
let partWritten = Date(timeIntervalSinceReferenceDate: 100)

/// A fresh store of each kind, named for failure messages: an SQLite one that holds its file, an SQLite one that
/// keeps its records in memory, each in a new temporary directory, and an in-memory one.
func makeStores(for test: XCTestCase) async throws -> [(name: String, store: any TransferStore)] {
    let persistent = SQLiteTransferStore(scope: .photos, baseDirectory: try makeTemporaryDirectory(for: test), homeDirectory: testHome)
    // Opened while another store holds the file, so it stays memory-only after that store lets go.
    let lockedBase = try makeTemporaryDirectory(for: test)
    let holder = SQLiteTransferStore(scope: .photos, baseDirectory: lockedBase, homeDirectory: testHome)
    try await holder.open()
    let memoryOnly = SQLiteTransferStore(scope: .photos, baseDirectory: lockedBase, homeDirectory: testHome)
    let mode = try await memoryOnly.open()
    await holder.close()
    XCTAssertEqual(mode, .memoryOnly)
    return [
        ("SQLiteTransferStore", persistent),
        ("SQLiteTransferStore, memory-only", memoryOnly),
        ("InMemoryTransferStore", InMemoryTransferStore())
    ]
}

extension TransferRecord {
    /// A record with only the required fields set, created `created` seconds after the reference date.
    static func make(
        _ id: String,
        revision: Int64 = 1,
        kind: TransferKind = .uploadFile,
        state: S3TransferState = .inProgress,
        created: TimeInterval = 0,
        key: String = "public/photo.jpg"
    ) -> TransferRecord {
        TransferRecord(
            id: TransferID(id),
            kind: kind,
            state: state,
            revision: revision,
            key: key,
            createdAt: Date(timeIntervalSinceReferenceDate: created),
            updatedAt: Date(timeIntervalSinceReferenceDate: created + 1)
        )
    }

    /// A record with every field set to a value that is easy to get wrong: a key with a NUL and characters outside
    /// ASCII, a KMS key ID with a NUL, fractional dates, a file in `home` and one outside it, and a failure with S3's
    /// status and code.
    static func everyField(_ id: String = "every-field", revision: Int64 = 7, home: URL = testHome) -> TransferRecord {
        let failure = S3Error.service(
            "S3 is busy. S3 returned HTTP 503 SlowDown.",
            "Retry later.",
            TransferResponseFailure(statusCode: 503, s3ErrorCode: "SlowDown")
        )
        return TransferRecord(
            id: TransferID(id),
            kind: .uploadFile,
            state: .paused,
            revision: revision,
            key: "public/photos/caf\u{E9} \u{0}\u{1F3D4}.jpg",
            createdAt: Date(timeIntervalSinceReferenceDate: 786_000_000.123_456_7),
            updatedAt: Date(timeIntervalSinceReferenceDate: 786_000_100.987_654_3),
            delivered: true,
            contentType: "image/jpeg; name=\"caf\u{E9}\"",
            metadata: ["Author": "Zo\u{EB}", "empty": "", "note": "a \"quoted\"\u{0} value"],
            serverSideEncryption: .awsKMS(keyID: "alias/transfers\u{0}key"),
            useAccelerateEndpoint: true,
            source: home.appendingPathComponent("Documents/photo one.jpg", isDirectory: false),
            destination: URL(fileURLWithPath: "/Volumes/External/photo one.jpg", isDirectory: false),
            size: Int64.max,
            sourceModificationDate: Date(timeIntervalSinceReferenceDate: 785_999_000.5),
            sourceInode: UInt64.max,
            bytesRange: .closed(100 ... 199),
            uploadId: "upload-1",
            partSize: 5_242_880,
            eTag: "\"etag-1\"",
            versionID: "version-1",
            lastModified: Date(timeIntervalSinceReferenceDate: 785_000_000.25),
            resumeData: Data([0, 1, 2, 255]),
            lastError: StoredError(failure)
        )
    }
}

extension PartRecord {
    static func make(_ transferID: String, _ number: Int, eTag: String? = nil) -> PartRecord {
        PartRecord(transferID: TransferID(transferID), number: number, size: Int64(number) * 10, eTag: eTag)
    }
}

/// Fails unless `body` throws the store failure with `description` and `suggestion`, whose texts name neither the
/// key nor any of `hidden`, and, given `sqliteCode`, with an SQLite error of that code underneath.
func assertStoreFailure(
    _ description: String,
    _ suggestion: String,
    hiding hidden: [String] = [],
    sqliteCode: Int32? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("Expected S3Error.transfer", file: file, line: line)
    } catch {
        assertS3Error(
            error,
            ExpectedS3Error(caseName: "transfer", description: description, suggestion: suggestion),
            file: file,
            line: line
        )
        let texts = [(error as? S3Error)?.errorDescription ?? "", (error as? S3Error)?.recoverySuggestion ?? ""]
        for text in texts {
            for value in hidden + ["/", "public/"] {
                XCTAssertFalse(text.contains(value), "\"\(text)\" names \"\(value)\"", file: file, line: line)
            }
        }
        if let sqliteCode {
            let underlying = (error as? S3Error)?.underlyingError
            let code = underlying.flatMap { SQLiteTransferFile.resultCode(of: $0) }
            XCTAssertEqual(code, sqliteCode, "\(String(describing: underlying))", file: file, line: line)
        }
    }
}

/// A connection of the test's own to a store's file, which SQLite lets it open beside the store's.
func rawConnection(_ store: SQLiteTransferStore) throws -> Connection {
    try Connection(store.location.storeFile.path)
}

/// Every row `sql` returns through `connection`.
func allRows(_ connection: Connection, _ sql: String) throws -> [[Binding?]] {
    let statement = try connection.prepare(sql)
    var rows: [[Binding?]] = []
    while let row = try statement.failableNext() {
        rows.append(row)
    }
    return rows
}

/// The log lines that contain `text`.
func loggedLines(containing text: String) -> [String] {
    RecordingLogSink.shared.recorded.filter { $0.contains(text) }
}

/// The warning a store logs when it replaces its damaged file, `detail` saying what SQLite found.
func replacementLine(of scope: TransferScope, _ detail: String) -> String {
    "warn AmplifyS3Client: Transfer store \(scope.hash16) was damaged (\(detail)), so it was replaced with an empty store; "
        + "its transfers can't be resumed."
}

/// Overwrites page `page`, counted from 1, of a closed store's file with 0xa5 bytes, after the file's 100-byte header
/// on page 1.
func overwriteStorePage(_ page: Int64, of location: TransferStoreLocation, pageSize: Int64) throws {
    let header: Int64 = page == 1 ? 100 : 0
    let handle = try FileHandle(forWritingTo: location.storeFile)
    try handle.seek(toOffset: UInt64((page - 1) * pageSize + header))
    try handle.write(contentsOf: Data(repeating: 0xa5, count: Int(pageSize - header)))
    try handle.close()
}
