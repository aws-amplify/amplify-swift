//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import ClientRuntime
import Foundation
import class SmithyHTTPAPI.HTTPRequest
import class SmithyHTTPAPI.HTTPResponse
import struct SmithyHTTPAPI.Headers

/// The headers of the HeadObject response an API call's output came from, for what the SDK's output loses: it reads
/// Content-Length into an `Int`, which loses 2 GiB or more on arm64_32 and reads a bad value as 0, and it takes only
/// the `x-amz-meta-` headers named in lowercase.
///
/// - Note: `@unchecked Sendable`: `recorded` is only touched while holding `lock`.
final class HeadObjectRecorder: @unchecked Sendable {
    /// The recorder of the HeadObject call running in this task, if any.
    @TaskLocal static var current: HeadObjectRecorder?

    private let lock = NSLock()
    private var recorded: HeadObjectHeaders?

    /// What the last recorded response held; `nil` if none was recorded, as with a service client that runs no
    /// interceptor.
    var headers: HeadObjectHeaders? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ headers: HeadObjectHeaders) {
        lock.lock()
        recorded = headers
        lock.unlock()
    }
}

/// What getProperties reads from a HeadObject response's headers itself.
struct HeadObjectHeaders: Equatable, Sendable {
    /// Content-Length; `nil` if there is none, or it isn't a whole number of bytes.
    let size: Int64?
    /// The `x-amz-meta-` headers, matched in any case, without that prefix and with their names in lowercase, as S3
    /// stores them. Each has its first value, as the SDK's output has.
    let metadata: [String: String]

    init(_ headers: Headers) {
        self.size = headers.value(for: "Content-Length").flatMap(Self.size)
        var metadata: [String: String] = [:]
        for header in headers.headers {
            let name = header.name.lowercased()
            guard name.hasPrefix(Self.metadataPrefix), let value = header.value.first else {
                continue
            }
            // Names that differ only in case are the same header, so a later one doesn't replace the first.
            let key = String(name.dropFirst(Self.metadataPrefix.count))
            if metadata[key] == nil {
                metadata[key] = value
            }
        }
        self.metadata = metadata
    }

    private static let metadataPrefix = "x-amz-meta-"

    private static func size(_ value: String) -> Int64? {
        guard let size = Int64(value), size >= 0 else {
            return nil
        }
        return size
    }
}

/// Adds `HeadObjectRecordingInterceptor` to every SDK operation.
struct HeadObjectRecordingInterceptorProvider: HttpInterceptorProvider, Sendable {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        HeadObjectRecordingInterceptor<InputType, OutputType>()
    }
}

/// Records a HeadObject's response in `HeadObjectRecorder.current`, once the SDK has made the output from it. A call
/// with no recorder, such as one through `s3Client`, is left alone.
struct HeadObjectRecordingInterceptor<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    func readAfterDeserialization(
        context: some AfterDeserialization<InputType, OutputType, HTTPRequest, HTTPResponse>
    ) async throws {
        guard let recorder = HeadObjectRecorder.current, context.getInput() is HeadObjectInput else {
            return
        }
        recorder.record(HeadObjectHeaders(context.getResponse().headers))
    }
}
