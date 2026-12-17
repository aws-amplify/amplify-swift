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

/// Startup cleanup's age for a stale record, 7 days, in seconds.
let sevenDays: TimeInterval = 604_800

extension TransferRecord {
    /// `self`, last written `age` seconds before the manual clock's start, the reference date, which a harness's clock
    /// reads until a test advances it.
    func written(ago age: TimeInterval) -> TransferRecord {
        var record = self
        record.updatedAt = Date(timeIntervalSinceReferenceDate: -age)
        return record
    }

    /// `self`, its result delivered to a handle.
    func markedDelivered() -> TransferRecord {
        var record = self
        record.delivered = true
        return record
    }

    /// A multipart upload's record of `local`, saved cancelled with its upload `uploadId` still to be aborted, at
    /// revision 4, not delivered.
    static func cancelledMultipart(_ id: String, of local: URL, uploadId: String = "mpu-1", key: String = "public/video.mov") throws -> TransferRecord {
        try TransferRecord.upload(id, of: local, key: key, partSize: MultipartFixture.partSize, uploadId: uploadId)
            .finished(.cancelled, error: UploadMachine.cancelled)
    }
}

extension ScriptedS3ServiceClient {
    /// Answers every AbortMultipartUpload as S3 does once it has aborted the upload.
    func abortsEveryUpload() {
        always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) in AbortMultipartUploadOutput() }
    }

    /// Answers every AbortMultipartUpload with S3's `status` and `code`, by default a failure a later try may get past.
    func failsEveryAbort(_ status: Int = 503, code: String = "SlowDown") {
        always("AbortMultipartUpload") { (_: AbortMultipartUploadInput) -> AbortMultipartUploadOutput in
            throw TransferResponseFailure(statusCode: status, s3ErrorCode: code)
        }
    }

    /// The upload IDs of the AbortMultipartUpload calls, sorted, since aborts run side by side.
    var abortedUploadIds: [String] {
        inputs("AbortMultipartUpload", as: AbortMultipartUploadInput.self).compactMap(\.uploadId).sorted()
    }
}

extension RecordingTransferStore {
    /// The IDs of the transfers deleted, in order.
    var deletes: [String] {
        writes.compactMap { write in
            guard case .delete(let id) = write else {
                return nil
            }
            return id.stringValue
        }
    }
}

extension TransferCoordinator {
    /// Whether transfer `id` is one the coordinator runs, or has finished and not settled yet.
    func holds(_ id: TransferID) -> Bool {
        transfers[id] != nil
    }
}

extension ReattachHarness {
    /// The bucket's staging directory.
    var staging: StagingDirectory {
        StagingDirectory(scope: .test, baseDirectory: baseDirectory)
    }
}

/// A file `name`, holding a byte, in `staging`, which is created if needed.
@discardableResult
func stage(_ name: String, in staging: StagingDirectory) throws -> URL {
    try staging.create()
    let file = staging.url.appendingPathComponent(name, isDirectory: false)
    try Data([1]).write(to: file)
    return file
}

/// Whether anything is at `url`.
func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// The entries of `staging`, sorted.
func entries(of staging: StagingDirectory) -> [String] {
    staging.entries().sorted()
}

/// The error `operation`'s value throws, within `boundedValue`'s bound; fails the test if it returns.
func downloadFailure(
    of operation: S3Operation<S3DownloadResult>,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> S3Error {
    do {
        let result = try await boundedValue(of: operation, file: file, line: line)
        XCTFail("Expected the download to fail, not to download \(result.item.path)", file: file, line: line)
        throw FixtureError()
    } catch let error as S3Error {
        return error
    }
}
