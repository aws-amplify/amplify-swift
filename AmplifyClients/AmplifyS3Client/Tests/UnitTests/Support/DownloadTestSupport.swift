//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

extension S3Operation {
    /// The tag of the transfer's `attempt`.
    func tag(_ attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: TransferID(transferID), part: 0, attempt: attempt)
    }
}

extension TransportRequest {
    /// The URL request of a new download; `nil` for a resumed download or an upload.
    var download: URLRequest? {
        guard case .download(let request) = self else {
            return nil
        }
        return request
    }

    /// The resume data of a resumed download; `nil` for a new download or an upload.
    var resumeData: Data? {
        guard case .resumeDownload(let data) = self else {
            return nil
        }
        return data
    }
}

/// Files a test stages as a download's body would be, in a directory removed when the test ends.
struct StagedFiles {
    let directory: URL

    init(for test: XCTestCase) throws {
        self.directory = try makeTemporaryDirectory(for: test)
    }

    /// A new file holding `data`.
    func stage(_ data: Data) throws -> URL {
        let file = directory.appendingPathComponent("\(UUID().uuidString).download", isDirectory: false)
        try data.write(to: file)
        return file
    }

    /// A new directory where a staged file would be, which exists but can't be read as one.
    func stageUnreadable() throws -> URL {
        let file = directory.appendingPathComponent("\(UUID().uuidString).download", isDirectory: false)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        return file
    }

    /// The files still in the directory.
    var remaining: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }
}

/// A download's response: `status`, `headers`, and the staged `file` its body is in, with the file's size, as the
/// transport finds it.
func downloaded(_ status: Int = 200, headers: [String: String] = [:], file: URL) -> Result<TaskResponse, any Error> {
    let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
    return .success(TaskResponse(statusCode: status, headers: headers, file: file, fileSize: size?.int64Value))
}

/// A download's failure with `code`, as a lost connection's, after which URLSession kept its bytes as `resumeData`;
/// `eTag` is that of the response the task had got.
func interrupted(_ code: URLError.Code, resumeData: Data, eTag: String? = nil) -> Result<TaskResponse, any Error> {
    .failure(ResumableDownloadFailure(error: URLError(code), resumeData: resumeData, eTag: eTag))
}

/// Resume data `LiveSession` accepts, a property-list dictionary, holding `marker`.
func resumeData(_ marker: String) -> Data {
    // A dictionary of one string always serializes.
    try! PropertyListSerialization.data(fromPropertyList: ["marker": marker], format: .binary, options: 0)
}

/// `count` bytes counting up from 0 and wrapping at 256, so a slice of them shows where it was cut.
func objectBytes(_ count: Int) -> Data {
    Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0) })
}
