//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import Foundation
import XCTest

/// Clients of `.test` whose bucket's store holds what an earlier launch saved, on a fake transport whose first session
/// has that launch's tasks, with S3's calls scripted, in a base directory of their own.
struct ReattachHarness {
    let coordinators: CoordinatorHarness
    let store: RecordingTransferStore
    let s3 = ScriptedS3ServiceClient()
    let baseDirectory: URL
    let locals: LocalFiles

    /// - Parameters:
    ///   - store: The bucket's store, shared by every coordinator, which keeps its records when one closes it.
    ///   - transport: Its first session has the earlier launch's tasks.
    ///   - storeScope: The scope whose coordinators have `store`, as the store of a `cacheIdentifier`; the others' have an
    ///     empty store each. `nil` gives every scope `store`.
    init(
        for test: XCTestCase,
        store: RecordingTransferStore = RecordingTransferStore(),
        transport: FakeTransport = FakeTransport(),
        storeScope: TransferScope? = nil
    ) throws {
        self.store = store
        self.coordinators = CoordinatorHarness(transport: transport) { scope, _ -> any TransferStore in
            storeScope.map { $0 == scope } ?? true ? store : InMemoryTransferStore(mode: .persistent)
        }
        self.baseDirectory = try makeTemporaryDirectory(for: test)
        self.locals = try LocalFiles(for: test)
    }

    var transport: FakeTransport {
        coordinators.transport
    }

    var registry: CoordinatorRegistry {
        coordinators.registry
    }

    /// The dependencies every client and coordinator of the harness shares.
    var dependencies: ClientDependencies {
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = baseDirectory
        let s3 = s3
        dependencies.serviceClientOverride = { _ in s3 }
        return dependencies
    }

    /// A client of the bucket whose credentials provider's access key ID is `accessKeyId`.
    func makeClient(accessKeyId: String = "AKIDEXAMPLE", options: AmplifyS3ClientOptions = .uploads(threshold: 100)) throws -> AmplifyS3Client {
        try AmplifyS3Client.test(
            options: options,
            dependencies: dependencies,
            credentialsProvider: TestCredentialsProvider(accessKeyId: accessKeyId)
        )
    }

    /// A coordinator of `.test` built outside the registry, which no client binds until the test does: no client's
    /// context is registered or bound for it.
    func makeUnboundCoordinator() -> TransferCoordinator {
        TransferCoordinator(
            scope: .test,
            environment: CoordinatorEnvironment(dependencies),
            predecessor: nil,
            registry: CoordinatorRegistry()
        )
    }

    /// Holds `records` and their `parts` in the store, as the earlier launch left them.
    func seed(_ records: [TransferRecord], parts: [PartRecord] = []) async {
        await store.seed(records, parts: parts)
    }
}

/// The tag of attempt `attempt` of transfer `id`'s part `part`, 0 for a transfer with one request.
func earlierTag(_ id: String, part: Int = 0, attempt: Int = 1) -> TaskTag {
    TaskTag(transfer: TransferID(id), part: part, attempt: attempt)
}

extension TransferRecord {
    /// An `uploadFile`'s record of `local` to `key`, as an earlier launch saved it at revision 3: with the file's size,
    /// modification date and inode number now, and the content type `image/jpeg`; multipart with `partSize`.
    static func upload(
        _ id: String,
        of local: URL,
        key: String = "public/photo.jpg",
        state: S3TransferState = .inProgress,
        kind: TransferKind = .uploadFile,
        partSize: Int64? = nil,
        uploadId: String? = nil,
        created: TimeInterval = 0
    ) throws -> TransferRecord {
        let attributes = try UploadSource.inspect(local)
        var record = TransferRecord.make(id, revision: 3, kind: kind, state: state, created: created, key: key)
        record.contentType = "image/jpeg"
        record.metadata = ["camera": "X100"]
        record.source = local
        record.size = attributes.size
        record.sourceModificationDate = attributes.modificationDate
        record.sourceInode = attributes.inode
        record.partSize = partSize
        record.uploadId = uploadId
        return record
    }

    /// A `downloadFile`'s record of `key` to `local`, as an earlier launch saved it at revision 3, pinned to `eTag`.
    static func download(
        _ id: String,
        to local: URL,
        key: String = "public/video.mp4",
        state: S3TransferState = .inProgress,
        eTag: String? = nil,
        resumeData: Data? = nil,
        created: TimeInterval = 0
    ) -> TransferRecord {
        var record = TransferRecord.make(id, revision: 3, kind: .downloadFile, state: state, created: created, key: key)
        record.destination = local
        record.eTag = eTag
        record.resumeData = resumeData
        return record
    }

    /// `self`, finished with `state` and not delivered: completed with an object's `ETag` and version ID, or ended with
    /// `error`.
    func finished(_ state: S3TransferState, eTag: String? = nil, versionID: String? = nil, error: S3Error? = nil) -> TransferRecord {
        var record = self
        record.state = state
        record.revision += 1
        record.eTag = eTag
        record.versionID = versionID
        record.lastError = error.map(StoredError.init)
        return record
    }
}

/// A store that holds its file but whose records can't be read, as one whose file is damaged; it writes as a store in
/// memory does.
actor UnreadableTransferStore: TransferStore {
    private var table = TransferTable()
    /// How many times its records were asked for.
    private(set) var loadCount = 0

    func open() throws -> TransferStoreMode {
        .persistent
    }

    func load() throws -> [StoredTransfer] {
        loadCount += 1
        throw TransferStoreFailure.read(FixtureError())
    }

    func upsert(_ record: TransferRecord) throws -> Bool {
        table.upsert(record)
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

extension S3Transfer {
    /// The upload's operation; fails the test for a download.
    func uploadOperation(file: StaticString = #filePath, line: UInt = #line) throws -> S3Operation<S3UploadResult> {
        guard case .upload(let operation) = kind else {
            XCTFail("\(transferID) is a download", file: file, line: line)
            throw FixtureError()
        }
        return operation
    }

    /// The download's operation; fails the test for an upload.
    func downloadOperation(file: StaticString = #filePath, line: UInt = #line) throws -> S3Operation<S3DownloadResult> {
        guard case .download(let operation) = kind else {
            XCTFail("\(transferID) is an upload", file: file, line: line)
            throw FixtureError()
        }
        return operation
    }
}
