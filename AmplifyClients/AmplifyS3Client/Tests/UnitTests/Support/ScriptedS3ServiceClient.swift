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

/// One recorded S3 call: the operation's name and its input.
///
/// - Note: `@unchecked Sendable`: the inputs are SDK input structs or `S3Presign`, which are `Sendable`, held as `Any`.
struct S3Call: @unchecked Sendable {
    let operation: String
    let input: Any
}

/// A presign call's input and expiry.
struct S3Presign<Input: Sendable>: Sendable {
    let input: Input
    let expiration: TimeInterval
}

enum ScriptedS3Error: Error, Equatable {
    /// The test did not script this operation: a call it did not expect.
    case notScripted(String)
    /// A script's input or output type does not match the operation's.
    case wrongType(String)
}

/// Answers S3 calls from scripts, in place of an SDK client. It records every call in order. An operation with no
/// script throws `ScriptedS3Error.notScripted`, and `assertConsumed()` fails the test if a script was never used.
///
/// Operations are named as in the S3 API (`"HeadObject"`); presigns are `"PresignGetObject"`, `"PresignPutObject"`
/// and `"PresignUploadPart"`, with an `S3Presign` input. `getURL` presigns with the SDK configuration, so its presigns
/// never reach this client.
///
/// - Note: `@unchecked Sendable`: `recorded`, `queued`, `fallbacks` and `usedFallbacks` are only touched while holding
///   `lock`.
final class ScriptedS3ServiceClient: S3ServiceClient, @unchecked Sendable {
    typealias Script = @Sendable (Any) async throws -> Any

    private let lock = NSLock()
    private var recorded: [S3Call] = []
    private var queued: [String: [Script]] = [:]
    private var fallbacks: [String: Script] = [:]
    private var usedFallbacks: Set<String> = []

    /// Every call, in order.
    var calls: [S3Call] {
        withLock { recorded }
    }

    /// The name of every call, in order.
    var operations: [String] {
        calls.map(\.operation)
    }

    /// The inputs of every `operation` call, in order. Fails the test if one is not an `Input`.
    func inputs<Input>(
        _ operation: String,
        as type: Input.Type = Input.self,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [Input] {
        calls.filter { $0.operation == operation }.compactMap { call in
            guard let input = call.input as? Input else {
                XCTFail("A \(operation) input is a \(Swift.type(of: call.input)), not a \(Input.self)", file: file, line: line)
                return nil
            }
            return input
        }
    }

    /// Answers the next `operation` call with `script`. Queued answers are used in order, before `always`.
    func once<Input, Output>(_ operation: String, _ script: @escaping @Sendable (Input) async throws -> Output) {
        withLock { queued[operation, default: []].append(Self.erase(operation, script)) }
    }

    /// Answers every `operation` call with `script`, once the answers queued with `once` are used up.
    func always<Input, Output>(_ operation: String, _ script: @escaping @Sendable (Input) async throws -> Output) {
        withLock { fallbacks[operation] = Self.erase(operation, script) }
    }

    /// Fails the test if a script was never used: a call it scripted never happened. Call it from `tearDown`.
    func assertConsumed(file: StaticString = #filePath, line: UInt = #line) {
        let unused = withLock {
            queued.filter { !$0.value.isEmpty }.map { "\($0.key) ×\($0.value.count)" }
                + fallbacks.keys.filter { !usedFallbacks.contains($0) }.map { "\($0) (always)" }
        }
        XCTAssertEqual(unused.sorted(), [], "scripted S3 answers were never used", file: file, line: line)
    }

    func headObject(input: HeadObjectInput) async throws -> HeadObjectOutput {
        try await answer("HeadObject", input)
    }

    func listObjectsV2(input: ListObjectsV2Input) async throws -> ListObjectsV2Output {
        try await answer("ListObjectsV2", input)
    }

    func deleteObject(input: DeleteObjectInput) async throws -> DeleteObjectOutput {
        try await answer("DeleteObject", input)
    }

    func deleteObjects(input: DeleteObjectsInput) async throws -> DeleteObjectsOutput {
        try await answer("DeleteObjects", input)
    }

    func copyObject(input: CopyObjectInput) async throws -> CopyObjectOutput {
        try await answer("CopyObject", input)
    }

    func createMultipartUpload(input: CreateMultipartUploadInput) async throws -> CreateMultipartUploadOutput {
        try await answer("CreateMultipartUpload", input)
    }

    func completeMultipartUpload(input: CompleteMultipartUploadInput) async throws -> CompleteMultipartUploadOutput {
        try await answer("CompleteMultipartUpload", input)
    }

    func abortMultipartUpload(input: AbortMultipartUploadInput) async throws -> AbortMultipartUploadOutput {
        try await answer("AbortMultipartUpload", input)
    }

    func listParts(input: ListPartsInput) async throws -> ListPartsOutput {
        try await answer("ListParts", input)
    }

    func presignedURLForGetObject(input: GetObjectInput, expiration: TimeInterval) async throws -> URL {
        try await answer("PresignGetObject", S3Presign(input: input, expiration: expiration))
    }

    func presignedURLForPutObject(input: PutObjectInput, expiration: TimeInterval) async throws -> URL {
        try await answer("PresignPutObject", S3Presign(input: input, expiration: expiration))
    }

    func presignedURLForUploadPart(input: UploadPartInput, expiration: TimeInterval) async throws -> URL {
        try await answer("PresignUploadPart", S3Presign(input: input, expiration: expiration))
    }

    private func answer<Input: Sendable, Output>(_ operation: String, _ input: Input) async throws -> Output {
        let script = withLock { () -> Script? in
            recorded.append(S3Call(operation: operation, input: input))
            if var next = queued[operation], !next.isEmpty {
                let first = next.removeFirst()
                queued[operation] = next
                return first
            }
            if let fallback = fallbacks[operation] {
                usedFallbacks.insert(operation)
                return fallback
            }
            return nil
        }
        guard let script else {
            throw ScriptedS3Error.notScripted(operation)
        }
        guard let output = try await script(input) as? Output else {
            throw ScriptedS3Error.wrongType(operation)
        }
        return output
    }

    private static func erase<Input, Output>(
        _ operation: String,
        _ script: @escaping @Sendable (Input) async throws -> Output
    ) -> Script {
        { input in
            guard let input = input as? Input else {
                throw ScriptedS3Error.wrongType(operation)
            }
            return try await script(input)
        }
    }

    private func withLock<Value>(_ body: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
