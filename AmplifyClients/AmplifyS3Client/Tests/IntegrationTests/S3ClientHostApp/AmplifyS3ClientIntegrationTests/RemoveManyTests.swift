//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyS3Client
import AWSS3
import Foundation
import Smithy
import SmithyHTTPAPI
import XCTest

/// S3 may report a batch's keys in another order than it was sent them, so these tests compare keys as sets.
final class RemoveManyTests: XCTestCase {

    /// 1,001 keys go in two DeleteObjects calls, 1,000 and then 1, which S3 accepts with the SDK's CRC32 checksum, and
    /// S3 reports every key as removed, though no object has one.
    ///
    /// - Given: 1,001 keys under a new, empty prefix, and a client whose SDK engine records each DeleteObjects
    ///   request it sends
    /// - When:
    ///    - `removeMany` is called for them
    /// - Then:
    ///    - `removedItems` has the 1,001 keys, and `failures` and `unsentPaths` are empty
    ///    - two first attempts were sent, with 1,000 keys and then 1, each with `x-amz-sdk-checksum-algorithm: crc32`
    ///      and an `x-amz-checksum-crc32`, which S3 accepted
    ///
    func testRemoveManySends1001KeysInTwoRequests() async throws {
        let recorder = DeleteObjectsRecorder()
        let client = try makeClient(configureClient: recorder.configureClient)
        let prefix = S3IntegrationEnvironment.makePrefix()
        let keys = (0 ..< 1_001).map { "\(prefix)missing-\($0).txt" }

        let result = try await client.removeMany(paths: keys.map { .fromString($0) })

        XCTAssertEqual(result.removedItems.count, keys.count)
        XCTAssertEqual(Set(result.removedItems.map(\.path)), Set(keys))
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(result.unsentPaths, [])
        let requests = recorder.firstAttempts
        XCTAssertEqual(requests.map(\.keyCount), [1_000, 1])
        XCTAssertEqual(requests.map(\.checksumAlgorithm), ["crc32", "crc32"])
        XCTAssertEqual(requests.count(where: { $0.checksum?.isEmpty == false }), 2)
    }

    /// `removeMany` removes an object that `putObject` stored, so `getProperties` no longer finds it.
    ///
    /// - Given: an object stored with `s3Client.putObject` under a new prefix, which `getProperties` finds, and a key
    ///   under that prefix with no object
    /// - When:
    ///    - `removeMany` is called for both keys
    /// - Then:
    ///    - `removedItems` has both keys, and `failures` is empty
    ///    - `getProperties` for the stored key then throws `.notFound`, with status 404 and the SDK's `NotFound` code
    ///
    func testRemoveManyRemovesAStoredObject() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let stored = prefix + "stored.txt"
        let missing = prefix + "missing.txt"
        try await put(Data("removeMany deletes this object.".utf8), at: stored, with: client)
        let item = try await client.getProperties(path: .fromString(stored))
        XCTAssertEqual(item.path, stored)

        let result = try await client.removeMany(paths: [.fromString(stored), .fromString(missing)])

        XCTAssertEqual(Set(result.removedItems.map(\.path)), [stored, missing])
        XCTAssertEqual(result.failures, [])
        await assertNotFound(stored, with: client)
    }

    /// A key with characters XML escapes, and a carriage return, which S3 reads as a line feed unless it is escaped
    /// too, reaches S3 as it was given: S3 removes that object and reports its key unchanged.
    ///
    /// - Given: an object stored with `s3Client.putObject`, whose key has a space, "<", ">", "&", quotes, a non-ASCII
    ///   letter and a carriage return before a line feed
    /// - When:
    ///    - `removeMany` is called for its key
    /// - Then:
    ///    - `removedItems` has the key exactly, and `failures` is empty
    ///    - `getProperties` for the key then throws `.notFound`
    ///
    func testAKeyWithCharactersXMLEscapesIsRemoved() async throws {
        let client = try makeClient()
        let key = S3IntegrationEnvironment.makePrefix() + "a <b> & \"c\" 'd' é\r\n.txt"
        try await put(Data("removeMany deletes this object.".utf8), at: key, with: client)

        let result = try await client.removeMany(paths: [.fromString(key)])

        XCTAssertEqual(result.removedItems.map(\.path), [key])
        XCTAssertEqual(result.failures, [])
        await assertNotFound(key, with: client)
    }

    /// Two keys that differ only in Unicode normalization are two objects in S3, and `removeMany` removes both and
    /// reports each with the bytes it was sent with.
    ///
    /// - Given: objects stored with `s3Client.putObject` under a new prefix at "café.txt" in NFC and in NFD
    /// - When:
    ///    - `removeMany` is called for both keys
    /// - Then:
    ///    - `removedItems` has both keys, byte for byte, and `failures` is empty
    ///    - `getProperties` for each key then throws `.notFound`
    ///
    func testKeysThatDifferOnlyInNormalizationAreBothRemoved() async throws {
        let client = try makeClient()
        let prefix = S3IntegrationEnvironment.makePrefix()
        let nfc = prefix + "caf\u{E9}.txt"
        let nfd = prefix + "cafe\u{301}.txt"
        try await put(Data("NFC".utf8), at: nfc, with: client)
        try await put(Data("NFD".utf8), at: nfd, with: client)

        let result = try await client.removeMany(paths: [.fromString(nfc), .fromString(nfd)])

        // By bytes: a Set of Strings would merge the two forms.
        XCTAssertEqual(Set(result.removedItems.map { Array($0.path.utf8) }), [Array(nfc.utf8), Array(nfd.utf8)])
        XCTAssertEqual(result.failures, [])
        await assertNotFound(nfc, with: client)
        await assertNotFound(nfd, with: client)
    }

    /// A key the guest may not remove comes back in `failures` with S3's `AccessDenied`, and the call still removes
    /// the other keys.
    ///
    /// - Given: a key under `protected/`, where guests may read but not remove, and a key under a new prefix in the
    ///   guest-accessible `public/` area; neither has an object
    /// - When:
    ///    - `removeMany` is called for both
    /// - Then:
    ///    - `failures` has the protected key, with the code `AccessDenied` and a message
    ///    - `removedItems` has the public key
    ///
    func testAKeyTheGuestMayNotRemoveIsAFailure() async throws {
        let client = try makeClient()
        let denied = "protected/s3-client-integ/\(UUID().uuidString)/denied.txt"
        let allowed = S3IntegrationEnvironment.makePrefix() + "allowed.txt"

        let result = try await client.removeMany(paths: [.fromString(denied), .fromString(allowed)])

        XCTAssertEqual(result.failures.map(\.path), [denied])
        XCTAssertEqual(result.failures.map(\.code), ["AccessDenied"])
        XCTAssertNotNil(result.failures.first?.message)
        XCTAssertEqual(result.removedItems.map(\.path), [allowed])
    }

    // MARK: - Helpers

    private func makeClient(configureClient: AmplifyS3ClientSDKConfigurationProvider? = nil) throws -> AmplifyS3Client {
        let environment = try S3IntegrationEnvironment.shared()
        return try AmplifyS3Client(
            credentialsProvider: environment.credentialsProvider,
            clientConfiguration: environment.clientConfiguration,
            options: AmplifyS3ClientOptions(configureClient: configureClient)
        )
    }

    /// Stores `data` at `key` as "text/plain" with `s3Client`. Its deletion is registered first, so it runs when the
    /// test ends, whether the test passes or fails.
    private func put(_ data: Data, at key: String, with client: AmplifyS3Client) async throws {
        let bucket = try S3IntegrationEnvironment.shared().clientConfiguration.bucket
        addTeardownBlock {
            _ = try await client.s3Client.deleteObject(input: DeleteObjectInput(bucket: bucket, key: key))
        }
        _ = try await client.s3Client.putObject(input: PutObjectInput(
            body: .data(data),
            bucket: bucket,
            contentType: "text/plain",
            key: key
        ))
    }

    /// Fails unless `getProperties` throws `.notFound` for `key`, with status 404 and the SDK's `NotFound` code.
    private func assertNotFound(
        _ key: String,
        with client: AmplifyS3Client,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let item = try await client.getProperties(path: .fromString(key))
            XCTFail("Expected .notFound, not \(item)", file: file, line: line)
        } catch {
            guard case .notFound = error as? S3Error else {
                return XCTFail("Expected .notFound, not \(error)", file: file, line: line)
            }
            XCTAssertEqual((error as? S3Error)?.statusCode, 404, file: file, line: line)
            XCTAssertEqual((error as? S3Error)?.s3ErrorCode, "NotFound", file: file, line: line)
        }
    }
}

/// Records what each DeleteObjects request carries, then sends the request on.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
private final class DeleteObjectsRecorder: @unchecked Sendable {
    /// One DeleteObjects attempt.
    struct Request: Sendable {
        /// The SDK's `amz-sdk-request` header, such as "attempt=1; max=3".
        let attempt: String?
        /// How many keys the body has.
        let keyCount: Int
        let checksumAlgorithm: String?
        let checksum: String?
    }

    private let lock = NSLock()
    private var recorded: [Request] = []

    /// The first attempt of each request, in the order sent; an SDK retry repeats a request with a later attempt.
    var firstAttempts: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.attempt?.hasPrefix("attempt=1;") == true }
    }

    /// Wraps the SDK's engine, which sees each request as signed.
    var configureClient: AmplifyS3ClientSDKConfigurationProvider {
        { configuration in
            configuration.httpClientEngine = Engine(target: configuration.httpClientEngine, recorder: self)
        }
    }

    private func record(_ request: Request) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }

    private struct Engine: HTTPClient {
        let target: any HTTPClient
        let recorder: DeleteObjectsRecorder

        func send(request: HTTPRequest) async throws -> HTTPResponse {
            if request.method == .post, request.destination.url?.query == "delete" {
                recorder.record(Request(
                    attempt: request.headers.value(for: "amz-sdk-request"),
                    keyCount: Self.keyCount(in: request.body),
                    checksumAlgorithm: request.headers.value(for: "x-amz-sdk-checksum-algorithm"),
                    checksum: request.headers.value(for: "x-amz-checksum-crc32")
                ))
            }
            return try await target.send(request: request)
        }

        /// The `<Object>` elements in an XML body the SDK holds in memory, which it does for DeleteObjects.
        private static func keyCount(in body: ByteStream) -> Int {
            guard case .data(let data?) = body else {
                return 0
            }
            return String(decoding: data, as: UTF8.self).components(separatedBy: "<Object>").count - 1
        }
    }
}
