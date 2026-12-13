//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import Foundation
import SmithyHTTPAPI
import XCTest

/// A client whose uploads run on a fake transport and a manual clock, with S3's multipart calls scripted, and a base
/// directory of its own for the parts' copies, removed when the test ends.
struct MultipartUploadHarness {
    let coordinators: CoordinatorHarness
    let s3 = ScriptedS3ServiceClient()
    let client: AmplifyS3Client
    let baseDirectory: URL
    let locals: LocalFiles

    /// - Parameters:
    ///   - configuration: The client's; by default `my-app-bucket` in `us-east-1`.
    ///   - options: The client's; by default uploads go multipart above 100 bytes, with 5 MiB parts.
    ///   - engine: Sends the SDK's requests in place of the scripted client, when given.
    init(
        for test: XCTestCase,
        configuration: AmplifyS3ClientConfiguration = .test,
        options: AmplifyS3ClientOptions = .uploads(threshold: 100),
        transport: FakeTransport = FakeTransport(),
        store: (any TransferStore)? = nil,
        engine: CapturingHTTPClient? = nil,
        credentialsProvider: any AWSCredentialsProvider = TestCredentialsProvider()
    ) throws {
        let makeStore: @Sendable (TransferScope, URL) -> any TransferStore = if let store {
            { _, _ in store }
        } else {
            { _, _ in InMemoryTransferStore() }
        }
        self.coordinators = CoordinatorHarness(transport: transport, makeStore: makeStore)
        self.baseDirectory = try makeTemporaryDirectory(for: test)
        self.locals = try LocalFiles(for: test)
        var dependencies = coordinators.dependencies
        dependencies.baseDirectory = baseDirectory
        if let engine {
            dependencies.baseHTTPClientEngine = engine
        } else {
            let s3 = s3
            dependencies.serviceClientOverride = { _ in s3 }
        }
        self.client = try AmplifyS3Client.test(
            configuration: configuration,
            options: options,
            dependencies: dependencies,
            credentialsProvider: credentialsProvider
        )
    }

    var transport: FakeTransport {
        coordinators.transport
    }

    var clock: ManualTransferClock {
        coordinators.clock
    }

    var coordinator: TransferCoordinator {
        client.coordinator()
    }

    /// Returns once the coordinator is quiet, with the completions of the tasks it stopped meanwhile applied: the fake
    /// transport reports each as the coordinator cancels it, after the first quiesce's barrier.
    func quiesce() async {
        await coordinator.quiesce()
        await coordinator.quiesce()
    }

    /// The tags of the tasks made, of `operation`'s transfer only.
    func madeTags(of operation: S3Operation<S3UploadResult>) -> [TaskTag] {
        transport.madeTags.filter { $0.transfer.stringValue == operation.transferId }
    }

    /// The scope's staging directory, where the parts' copies are.
    var staging: StagingDirectory {
        StagingDirectory(scope: .test, baseDirectory: baseDirectory)
    }

    /// The files in the staging directory.
    var stagedFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: staging.url.path).sorted()) ?? []
    }

    /// The request of each task made, by tag.
    var requests: [TaskTag: TransportRequest] {
        Dictionary(zip(transport.madeTags, transport.madeRequests), uniquingKeysWith: { first, _ in first })
    }

    /// Answers each CreateMultipartUpload with `uploadId`, once `gate` opens if there is one.
    func scriptCreate(_ uploadId: String = "mpu-1", after gate: Gate? = nil) {
        s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            await gate?.wait()
            return CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: uploadId)
        }
    }

    /// Answers each CreateMultipartUpload of a key with the upload ID `mpu-<the key's last path component>`.
    func scriptCreatePerKey() {
        s3.always("CreateMultipartUpload") { (input: CreateMultipartUploadInput) in
            let name = input.key.map { ($0 as NSString).lastPathComponent } ?? ""
            return CreateMultipartUploadOutput(bucket: input.bucket, key: input.key, uploadId: "mpu-\(name)")
        }
    }

    /// Answers each CompleteMultipartUpload with the object's `eTag` and `versionId`, once `gate` opens if there is one.
    func scriptComplete(eTag: String = "\"etag-mpu\"", versionId: String? = nil, after gate: Gate? = nil) {
        s3.always("CompleteMultipartUpload") { (input: CompleteMultipartUploadInput) in
            await gate?.wait()
            return CompleteMultipartUploadOutput(bucket: input.bucket, eTag: eTag, key: input.key, versionId: versionId)
        }
    }

    /// Answers each AbortMultipartUpload, once `gate` opens if there is one.
    func scriptAbort(after gate: Gate? = nil) {
        s3.always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in
            await gate?.wait()
            return AbortMultipartUploadOutput()
        }
    }

    /// The upload IDs of the AbortMultipartUpload calls, in order.
    var abortedUploads: [String?] {
        s3.inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).map(\.uploadId)
    }

    /// The S3 calls named `operation`.
    func calls(_ operation: String) -> Int {
        s3.operations.count(where: { $0 == operation })
    }

    /// Completes part `part`'s `attempt` with S3's 200 and the ETag `"etag-<part>"`.
    func upload(_ part: Int, attempt: Int = 1, of operation: S3Operation<S3UploadResult>) {
        transport.emit(.completed(operation.partTag(part, attempt), MultipartFixture.uploaded(part)))
    }
}

extension S3Operation {
    /// The tag of part `part`'s `attempt`.
    func partTag(_ part: Int, _ attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: TransferID(transferId), part: part, attempt: attempt)
    }
}

/// A capturing engine's answers to an upload's multipart calls: CreateMultipartUpload makes `uploadId`, and
/// CompleteMultipartUpload the object with `eTag` and `versionId`; anything else is S3's 204.
func multipartResponses(
    uploadId: String = "mpu-1",
    eTag: String = "\"etag-mpu\"",
    versionId: String = "version-1"
) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
    { request in
        let names = request.queryItems?.map(\.name) ?? []
        let body: String
        var headers = ["Content-Type": "application/xml"]
        switch request.method {
        case .post where names.contains("uploads"):
            body = """
            <?xml version="1.0" encoding="UTF-8"?>
            <InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Bucket>my-app-bucket</Bucket>\
            <Key>public/video.mov</Key><UploadId>\(uploadId)</UploadId></InitiateMultipartUploadResult>
            """
        case .post:
            headers["x-amz-version-id"] = versionId
            body = """
            <?xml version="1.0" encoding="UTF-8"?>
            <CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Bucket>my-app-bucket</Bucket>\
            <Key>public/video.mov</Key><ETag>\(eTag.replacingOccurrences(of: "\"", with: "&quot;"))</ETag>\
            </CompleteMultipartUploadResult>
            """
        default:
            return HTTPResponse(headers: Headers(), body: .noStream, statusCode: .noContent)
        }
        return HTTPResponse(headers: Headers(headers), body: .data(Data(body.utf8)), statusCode: .ok)
    }
}

/// `count` bytes in a pattern of period 251, a prime, which divides no mebibyte, part size or copy step: bytes read
/// from an offset a whole number of those away from the right one differ from the right ones.
func offsetPattern(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        for index in 0 ..< count {
            buffer[index] = UInt8(index % 251)
        }
    }
    return data
}

/// `operation`'s value, or a test failure once `timeout` seconds pass without it, so that a regression fails a test
/// instead of hanging it. Cancelling the waiter leaves the transfer as it is (D8).
func boundedValue<Value: Sendable>(
    of operation: S3Operation<Value>,
    timeout: TimeInterval = 10,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value?.self) { group in
        group.addTask {
            try await operation.value
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else {
            XCTFail("The transfer had no result after \(timeout) s", file: file, line: line)
            throw FixtureError()
        }
        return value
    }
}

/// The error `operation`'s value throws, within `boundedValue`'s bound; fails the test if it returns.
func uploadFailure(
    of operation: S3Operation<S3UploadResult>,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> S3Error {
    do {
        let result = try await boundedValue(of: operation, file: file, line: line)
        XCTFail("Expected the upload to fail, not to upload \(result.item.path)", file: file, line: line)
        throw FixtureError()
    } catch let error as S3Error {
        return error
    }
}
