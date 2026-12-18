//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

extension TransportRequest {
    /// The URL request of an upload, and the file it sends; `nil` for a download.
    var upload: (request: URLRequest, file: URL)? {
        guard case .upload(let request, let file) = self else {
            return nil
        }
        return (request, file)
    }
}

extension LocalFiles {
    /// A new file `name` in the directory, holding `data`.
    func file(_ name: String, holding data: Data) throws -> URL {
        let file = url(name)
        try data.write(to: file)
        return file
    }

    /// A new sparse file `name` in the directory of `size` bytes, which takes no time to write whatever its size.
    func file(_ name: String, size: Int64) throws -> URL {
        let file = url(name)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
        return file
    }
}

/// An upload's response: S3's `status` and `headers`, with no body.
func uploaded(_ status: Int = 200, headers: [String: String] = [:]) -> Result<TaskResponse, any Error> {
    .success(TaskResponse(statusCode: status, headers: headers))
}

/// An upload's error response: `status` and S3's error XML for `code`, which an upload's completion carries as its body.
func uploadFailed(_ status: Int, code: String, message: String) -> Result<TaskResponse, any Error> {
    .success(TaskResponse(statusCode: status, body: S3Responses.errorXML(code: code, message: message)))
}

/// The query items of `url`, decoded, by name; the first of a name that repeats.
func queryItems(of url: URL?) -> [String: String] {
    let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
}

/// The attributes of a local file of `size` bytes modified `modified` seconds after the reference date, whose inode
/// number is `inode`.
func attributes(size: Int64, modified: TimeInterval = 0, inode: UInt64 = 1) -> UploadSource.Attributes {
    UploadSource.Attributes(size: size, modificationDate: Date(timeIntervalSinceReferenceDate: modified), inode: inode)
}

extension AmplifyS3ClientOptions {
    /// Options whose uploads go multipart only above `threshold` bytes, and whose stall timeout is `stallTimeout`
    /// seconds, or none if `nil`.
    static func uploads(threshold: Int64 = 5 * 1_024 * 1_024, stallTimeout: TimeInterval? = nil) -> AmplifyS3ClientOptions {
        AmplifyS3ClientOptions(
            multipartUploadThreshold: threshold,
            progressStallTimeout: stallTimeout.map(S3StallTimeout.seconds) ?? .disabled
        )
    }
}
