//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
@preconcurrency import SQLite

/// How records are written to, and read from, the store's rows. The names it writes are part of the schema.
enum TransferRows {
    typealias Column = (name: String, value: Binding?)

    /// The record's row, `id` first.
    static func columns(of record: TransferRecord, home: URL) throws -> [Column] {
        var columns: [Column] = [
            ("id", record.id.stringValue),
            ("revision", record.revision),
            ("kind", record.kind.rawValue),
            ("status", record.state.storedName),
            ("delivered", record.delivered),
            ("object_key", blob(record.key)),
            ("created_at", record.createdAt.timeIntervalSinceReferenceDate),
            ("updated_at", record.updatedAt.timeIntervalSinceReferenceDate)
        ]
        columns.append(("content_type", record.contentType.map(blob)))
        columns.append(("metadata", try json(record.metadata)))
        columns.append(("sse_algorithm", record.serverSideEncryption?.algorithm))
        columns.append(("sse_kms_key_id", record.serverSideEncryption?.keyID.map(blob)))
        columns.append(("accelerate", record.useAccelerateEndpoint))
        columns.append(("source", try record.source.map { try StoredPath.text(for: $0, home: home) }))
        columns.append(("destination", try record.destination.map { try StoredPath.text(for: $0, home: home) }))
        columns.append(("size", record.size))
        columns.append(("source_modified_at", record.sourceModificationDate?.timeIntervalSinceReferenceDate))
        columns.append(("source_inode", record.sourceInode.map { Int64(bitPattern: $0) }))
        let range: (lower: Int64?, upper: Int64?) = switch record.bytesRange {
        case .closed(let closed)?: (closed.lowerBound, closed.upperBound)
        case .from(let offset)?: (offset, nil)
        case nil: (nil, nil)
        }
        columns.append(("range_lower", range.lower))
        columns.append(("range_upper", range.upper))
        columns.append(("upload_id", record.uploadId))
        columns.append(("part_size", record.partSize))
        columns.append(("etag", record.eTag))
        columns.append(("version_id", record.versionID))
        columns.append(("last_modified", record.lastModified?.timeIntervalSinceReferenceDate))
        columns.append(("resume_data", record.resumeData.map { Blob(bytes: [UInt8]($0)) }))
        columns.append(("last_error", try record.lastError.map(json)))
        return columns
    }

    static func record(from row: RowReader, home: URL) throws -> TransferRecord {
        guard let kind = TransferKind(rawValue: try row.required("kind", as: String.self)) else {
            throw UnreadableValue(column: "kind")
        }
        guard let state = S3TransferState(storedName: try row.required("status", as: String.self)) else {
            throw UnreadableValue(column: "status")
        }
        let revision = try row.required("revision", as: Int64.self)
        // A write follows every revision the store reads, and none can follow `Int64.max`.
        guard revision < Int64.max else {
            throw UnreadableValue(column: "revision")
        }
        var record = try TransferRecord(
            id: TransferID(row.required("id", as: String.self)),
            kind: kind,
            state: state,
            revision: revision,
            key: row.utf8("object_key"),
            createdAt: row.date("created_at"),
            updatedAt: row.date("updated_at")
        )
        record.delivered = try row.flag("delivered")
        record.contentType = try row.optionalUTF8("content_type")
        record.metadata = try decode([String: String].self, row.required("metadata", as: String.self), column: "metadata")
        record.serverSideEncryption = try row.value("sse_algorithm", as: String.self).map { algorithm in
            try S3ServerSideEncryption(algorithm: algorithm, keyID: row.optionalUTF8("sse_kms_key_id"))
        }
        record.useAccelerateEndpoint = try row.flag("accelerate")
        record.source = try row.value("source", as: String.self).map { try StoredPath.url(from: $0, home: home, column: "source") }
        record.destination = try row.value("destination", as: String.self).map {
            try StoredPath.url(from: $0, home: home, column: "destination")
        }
        record.size = try row.value("size", as: Int64.self)
        record.sourceModificationDate = try row.optionalDate("source_modified_at")
        record.sourceInode = try row.value("source_inode", as: Int64.self).map { UInt64(bitPattern: $0) }
        record.bytesRange = try range(row)
        record.uploadId = try row.value("upload_id", as: String.self)
        record.partSize = try row.value("part_size", as: Int64.self)
        record.eTag = try row.value("etag", as: String.self)
        record.versionID = try row.value("version_id", as: String.self)
        record.lastModified = try row.optionalDate("last_modified")
        record.resumeData = try row.value("resume_data", as: Blob.self).map { Data($0.bytes) }
        record.lastError = try row.value("last_error", as: String.self).map { try decode(StoredError.self, $0, column: "last_error") }
        return record
    }

    /// A row of `SELECT transfer_id, number, size, etag FROM parts`.
    ///
    /// - Throws: `UnreadableValue` naming the first column it can't read.
    static func part(from row: [Binding?]) throws -> PartRecord {
        guard row.count == 4 else {
            throw MissingColumn(column: "etag")
        }
        guard let transferID = row[0] as? String else {
            throw UnreadableValue(column: "transfer_id")
        }
        // `Int(exactly:)`: on 32-bit watchOS a damaged number would otherwise trap.
        guard let number = (row[1] as? Int64).flatMap(Int.init(exactly:)) else {
            throw UnreadableValue(column: "number")
        }
        guard let size = row[2] as? Int64 else {
            throw UnreadableValue(column: "size")
        }
        return PartRecord(transferID: TransferID(transferID), number: number, size: size, eTag: row[3] as? String)
    }

    static func blob(_ text: String) -> Blob {
        Blob(bytes: Array(text.utf8))
    }

    /// Both NULL without a range; `range_upper` NULL for a range from `range_lower` to the object's end.
    private static func range(_ row: RowReader) throws -> S3ByteRange? {
        let lower = try row.value("range_lower", as: Int64.self)
        let upper = try row.value("range_upper", as: Int64.self)
        switch (lower, upper) {
        case (nil, nil):
            return nil
        case (let lower?, nil):
            return .from(lower)
        case (let lower?, let upper?) where lower <= upper:
            return .closed(lower ... upper)
        default:
            throw UnreadableValue(column: "range_lower")
        }
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, _ text: String, column: String) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: Data(text.utf8))
        } catch {
            throw UnreadableValue(column: column)
        }
    }
}

/// One row's values, by column name.
struct RowReader {
    private let values: [String: Binding?]

    init(columns: [String], row: [Binding?]) {
        self.values = Dictionary(zip(columns, row), uniquingKeysWith: { first, _ in first })
    }

    /// `nil` for NULL.
    ///
    /// - Throws: `MissingColumn` if the row has no such column, and `UnreadableValue` for a value of another type.
    func value<Value>(_ column: String, as type: Value.Type) throws -> Value? {
        guard let stored = values[column] else {
            throw MissingColumn(column: column)
        }
        guard let stored else {
            return nil
        }
        guard let value = stored as? Value else {
            throw UnreadableValue(column: column)
        }
        return value
    }

    func required<Value>(_ column: String, as type: Value.Type) throws -> Value {
        guard let value = try value(column, as: type) else {
            throw UnreadableValue(column: column)
        }
        return value
    }

    func flag(_ column: String) throws -> Bool {
        try required(column, as: Int64.self) != 0
    }

    func utf8(_ column: String) throws -> String {
        String(decoding: try required(column, as: Blob.self).bytes, as: UTF8.self)
    }

    func optionalUTF8(_ column: String) throws -> String? {
        try value(column, as: Blob.self).map { String(decoding: $0.bytes, as: UTF8.self) }
    }

    func date(_ column: String) throws -> Date {
        Date(timeIntervalSinceReferenceDate: try required(column, as: Double.self))
    }

    func optionalDate(_ column: String) throws -> Date? {
        try value(column, as: Double.self).map(Date.init(timeIntervalSinceReferenceDate:))
    }
}

/// How the store writes a local file's URL: relative to the home directory when the file is in it, since an app's
/// container can move when the app is updated, and as an absolute path otherwise.
enum StoredPath {
    static var defaultHomeDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// `~/<path in home>`, or the absolute path.
    ///
    /// - Throws: `UnstorablePath` for a URL that is not a file URL with an absolute path, which `url(from:home:)` could
    ///   not read back.
    static func text(for url: URL, home: URL) throws -> String {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw UnstorablePath()
        }
        let components = canonical(url.pathComponents)
        let homeComponents = canonical(home.pathComponents)
        let rest = components.dropFirst(homeComponents.count)
        guard components.starts(with: homeComponents), !rest.isEmpty, !rest.contains(where: { $0 == "." || $0 == ".." }) else {
            return url.path
        }
        return "~/" + rest.joined(separator: "/")
    }

    /// The URL `text` names, a `~/` path under `home` as `home` spells it.
    ///
    /// - Throws: `UnreadableValue` naming `column` for a relative path.
    static func url(from text: String, home: URL, column: String) throws -> URL {
        if text.hasPrefix("~/") {
            return home.appendingPathComponent(String(text.dropFirst(2)), isDirectory: false)
        }
        guard text.hasPrefix("/") else {
            throw UnreadableValue(column: column)
        }
        return URL(fileURLWithPath: text, isDirectory: false)
    }

    /// `/var` links to `/private/var`, and Foundation gives out both spellings of an app's container.
    private static func canonical(_ components: [String]) -> [String] {
        components.starts(with: ["/", "private", "var"]) ? ["/"] + components.dropFirst(2) : components
    }
}

/// A local file's URL that `StoredPath` can't write so that it reads back: not a file URL, or a relative one.
struct UnstorablePath: Error, Equatable {}

extension S3TransferState {
    /// The text the store writes for the state; it never changes.
    var storedName: String {
        StoredState(self).rawValue
    }

    init?(storedName: String) {
        guard let stored = StoredState(rawValue: storedName) else {
            return nil
        }
        self = stored.state
    }
}

/// Each state by the text the store writes for it, which never changes. Both switches are exhaustive, so a new state
/// can't build without a text, and every text reads back as its state.
enum StoredState: String, CaseIterable {
    case waiting
    case inProgress
    case paused
    case completed
    case failed
    case cancelled

    init(_ state: S3TransferState) {
        switch state {
        case .waiting: self = .waiting
        case .inProgress: self = .inProgress
        case .paused: self = .paused
        case .completed: self = .completed
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }

    var state: S3TransferState {
        switch self {
        case .waiting: .waiting
        case .inProgress: .inProgress
        case .paused: .paused
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }
}
