//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The API a transfer came from. The store writes the raw values, so a case is never renamed.
enum TransferKind: String, Sendable, CaseIterable {
    case uploadFile
    case uploadData
    case downloadFile
}

/// What the transfer store keeps of one transfer: its request, how far S3 has it, and its outcome. Each field says
/// which kinds use it; the others leave it empty.
struct TransferRecord: Sendable, Equatable {
    let id: TransferID
    var kind: TransferKind
    var state: S3TransferState
    /// The transfer's write count: each write of it, its parts' included, takes the next one, and the store ignores a
    /// write that is not newer than the newest it holds.
    var revision: Int64
    /// The resolved object key.
    var key: String
    var createdAt: Date
    /// When the record was last written.
    var updatedAt: Date
    /// Whether a handle has received the terminal result.
    var delivered = false
    /// Uploads: the `Content-Type` to send. Downloads: the object's, once it arrives.
    var contentType: String?
    /// Uploads: the metadata to send. Downloads: the object's, once it arrives.
    var metadata: [String: String] = [:]
    /// Uploads: the server-side encryption to ask for.
    var serverSideEncryption: S3ServerSideEncryption?
    /// Every kind: whether the transfer goes through S3 Transfer Acceleration's endpoint.
    var useAccelerateEndpoint = false
    /// Uploads: the file to read; for `uploadData`, the client's staged copy. Downloads: the finished download, once
    /// staged.
    var source: URL?
    /// Downloads: the file to write.
    var destination: URL?
    /// Uploads: the source's size when the transfer was created. Downloads: the object's, once known.
    var size: Int64?
    /// Uploads: the source's modification date when the transfer was created, to tell when it changes.
    var sourceModificationDate: Date?
    /// Uploads: the source's inode number when the transfer was created, to tell when another file takes its place.
    var sourceInode: UInt64?
    /// Downloads: the bytes asked for.
    var bytesRange: S3ByteRange?
    /// Multipart uploads: S3's upload ID, once created. A failed or cancelled upload keeps it until its abort clears.
    var uploadId: String?
    /// Multipart uploads: the part size; `nil` for a single-part upload.
    var partSize: Int64?
    /// Uploads: the uploaded object's. Downloads: the object's, which a resumed download must match.
    var eTag: String?
    /// Uploads: the uploaded object's. Downloads: the object's. Only in a bucket with versioning on.
    var versionID: String?
    /// Downloads: the object's `Last-Modified`.
    var lastModified: Date?
    /// Downloads: URLSession's resume data, while paused.
    var resumeData: Data?
    /// The error a failed transfer ended with.
    var lastError: StoredError?
}

extension TransferRecord {
    var isTerminal: Bool {
        state == .completed || state == .failed || state == .cancelled
    }

    /// Whether a failed or cancelled multipart upload is still to be aborted.
    var hasPendingAbort: Bool {
        (state == .failed || state == .cancelled) && uploadId != nil
    }

    /// Whether nothing is left to do or report: terminal, delivered, and with no abort to run. `load` skips it.
    var isSettled: Bool {
        isTerminal && delivered && !hasPendingAbort
    }
}

/// One part of a multipart upload.
struct PartRecord: Sendable, Equatable {
    let transferID: TransferID
    /// From 1.
    let number: Int
    let size: Int64
    /// S3's ETag for the part, once uploaded.
    var eTag: String?
}

/// A record `TransferStore.load` returns, with its parts in part-number order.
struct StoredTransfer: Sendable, Equatable {
    let record: TransferRecord
    let parts: [PartRecord]
}

/// An `S3Error` as the store keeps it: its case, its texts, and S3's status and code. The error underneath is not
/// kept; the rebuilt one carries S3's status and code in a `TransferResponseFailure`.
struct StoredError: Sendable, Equatable, Codable {
    let caseName: String
    let errorDescription: String
    let recoverySuggestion: String
    let statusCode: Int?
    let s3ErrorCode: String?

    init(_ error: S3Error) {
        self.caseName = error.caseName
        self.errorDescription = error.errorDescription
        self.recoverySuggestion = error.recoverySuggestion
        self.statusCode = error.statusCode
        self.s3ErrorCode = error.s3ErrorCode
    }

    /// The error again; an unknown case is `.unknown`.
    var error: S3Error {
        let underlying = statusCode.map { TransferResponseFailure(statusCode: $0, s3ErrorCode: s3ErrorCode) }
        let make = Self.cases[caseName] ?? S3Error.unknown
        return make(errorDescription, recoverySuggestion, underlying)
    }

    private static let cases: [String: @Sendable (String, String, Error?) -> S3Error] = [
        "accessDenied": S3Error.accessDenied,
        "credentials": S3Error.credentials,
        "notFound": S3Error.notFound,
        "service": S3Error.service,
        "validation": S3Error.validation,
        "localFile": S3Error.localFile,
        "transfer": S3Error.transfer,
        "cancelled": S3Error.cancelled,
        "configuration": S3Error.configuration,
        "unknown": S3Error.unknown
    ]

    // The store writes these keys, so they never change.
    private enum CodingKeys: String, CodingKey {
        case caseName = "case"
        case errorDescription = "description"
        case recoverySuggestion = "suggestion"
        case statusCode = "status"
        case s3ErrorCode = "code"
    }
}
