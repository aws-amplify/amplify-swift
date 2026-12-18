//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Removes objects in batches of up to 1,000 keys, one DeleteObjects call each, and returns what S3 reported for
    /// each key.
    ///
    /// After `close()` it throws at once. Otherwise the bucket is checked first, then every path, in order, so an
    /// invalid one sends nothing, and the identity ID provider is asked once however many `fromIdentityID` paths there
    /// are. An invalid path's error starts with its index, such as "paths[2]: ", never its key. An empty `paths` sends
    /// nothing. The keys then go in order, at most 1,000 to a batch, each batch through the SDK client for the bucket's
    /// region, never with Transfer Acceleration, and with the CRC32 checksum S3 requires, which the SDK computes.
    /// Duplicate paths are sent as given. The task is checked for a cancel before each batch, but the client is not
    /// checked again: a call that started before `close()` sends every batch.
    ///
    /// S3 answers a key that does not exist as it answers one it removed. With versioning, as for `remove`, S3 adds a
    /// delete marker and keeps the object's versions; when versioning is suspended, it also deletes the version whose
    /// ID is null, if there is one. With versioning enabled, S3 adds a marker for every key of each request it
    /// receives, so a batch that the SDK retries after a lost response, or a key passed again, can get more than one,
    /// and an item's `versionID` is the last one's.
    ///
    /// S3 reads the keys as XML, so a path with a character that XML 1.0 cannot carry, such as U+0001, is refused. In a
    /// directory bucket, whose name ends in "--x-s3", or through its access point, whose name ends in "--xa-s3", so is
    /// a path that is all whitespace or has a control character other than a tab, line feed or carriage return, since
    /// S3 refuses a DeleteObjects request with one and removes none of its keys. `remove` sends the key in the URL, and
    /// can remove such an object. S3's answer echoes the keys in XML too, where a CR or a CRLF reads as an LF, so a key
    /// that would read the same as a different key in its batch, such as "a\r\nb" after "a\nb", starts the next batch,
    /// and each key comes back as it was sent.
    ///
    /// Once S3 has answered a batch, the call returns rather than throws, so that no removal S3 reported is lost: a
    /// cancel before a later batch, or a later batch that fails as a whole, ends it with that batch's keys and every
    /// later batch's in `unsentPaths`. Removing a key again is safe, so pass them to `removeMany` again to finish.
    ///
    /// - Parameters:
    ///   - paths: The objects' keys, or resolvers that build them from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: What S3 reported, batch by batch, each batch's entries in S3's order. `removedItems` has an item for
    ///   each key S3 reported as removed, with the key as `path` and, as `versionID`, the version ID of the delete
    ///   marker S3 added, as `remove` returns it; `nil` without versioning. `failures` has each key S3 did not remove,
    ///   with S3's error code, such as "AccessDenied" for a key the credentials may not remove, and S3's message.
    ///   `unsentPaths` has the keys S3 reported nothing for when the call stopped early, and is empty otherwise.
    /// - Throws: Before anything is sent: `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, a
    ///   `fromBucketInfo` bucket whose name or region is not valid, or a path that is empty, starts with "/", is longer
    ///   than 1,024 bytes in UTF-8, or has a character that XML 1.0 cannot carry, and in a directory bucket one that is
    ///   all whitespace or has a control character other than a tab, line feed or carriage return;
    ///   `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a client without an identity ID
    ///   provider, or for a region, bucket or `configureClient` endpoint setting that S3's endpoint rules refuse;
    ///   `S3Error.credentials` if the identity ID provider fails; `CancellationError` if the task is cancelled. For the
    ///   first batch, while S3 has answered none: its mapped error if it fails as a whole, `S3Error.credentials` if the
    ///   credentials provider fails, `S3Error.accessDenied` if S3 refuses the request, `S3Error.notFound` if the bucket
    ///   does not exist, `S3Error.unknown` if S3's response has an entry without a key, and `S3Error.service` or
    ///   `S3Error.unknown` for other failures, after which some of its objects may already be removed;
    ///   `CancellationError` if the task is cancelled before it is sent or before it fails. A later batch's failure
    ///   doesn't throw: see `unsentPaths`.
    func removeMany(paths: [S3Path], options: S3RemoveManyOptions = S3RemoveManyOptions()) async throws -> S3RemoveManyResult {
        try core.checkOpen()
        let context = core.context
        let target = try context.target(for: options.bucket)
        // One resolver for every path, so the identity ID provider is asked once.
        var resolver = context.pathResolver()
        let isDirectoryBucket = Self.isDirectoryBucket(target.bucketName)
        var keys: [String] = []
        keys.reserveCapacity(paths.count)
        for (index, path) in paths.enumerated() {
            do {
                let key = try await resolver.key(for: path)
                try Self.validateForXML(key)
                if isDirectoryBucket {
                    try Self.validateForDirectoryBucket(key)
                }
                keys.append(key)
            } catch S3Error.validation(let description, let suggestion, let underlying) {
                // Which path it is, by its index: the texts never hold a key.
                throw S3Error.validation("paths[\(index)]: \(description)", suggestion, underlying)
            }
        }
        var removedItems: [S3Item] = []
        var failures: [S3RemoveManyResult.Failure] = []
        var start = 0
        while start < keys.count {
            let batch = keys[start ..< Self.batchEnd(of: keys, from: start)]
            do {
                try Task.checkCancellation()
                let result = try await core.removeBatch(batch, in: target)
                removedItems += result.removedItems
                failures += result.failures
            } catch where start > 0 {
                // S3 answered every batch before this one: report what it said, and the keys it didn't answer for.
                Self.logStop(unanswered: keys.count - start, of: keys.count, error)
                return S3RemoveManyResult(removedItems: removedItems, failures: failures, unsentPaths: Array(keys[start...]))
            }
            start = batch.endIndex
        }
        return S3RemoveManyResult(removedItems: removedItems, failures: failures)
    }
}

private extension AmplifyS3Client {
    /// The most keys one DeleteObjects call takes.
    static let maxKeysPerRequest = 1_000

    /// Where the batch that starts at `start` ends: after 1,000 keys, or before a key whose echo would parse the same
    /// as a different key's in the batch, so that each echo maps back to the one key that was sent.
    static func batchEnd(of keys: [String], from start: Int) -> Int {
        let limit = min(start + maxKeysPerRequest, keys.count)
        var byForm: [[UInt8]: String] = [:]
        var end = start
        while end < limit {
            let key = keys[end]
            let form = key.echoForm
            if let other = byForm[form], !other.utf8.elementsEqual(key.utf8) {
                break
            }
            byForm[form] = key
            end += 1
        }
        return end
    }

    /// One debug line for a call that stopped early; it names no key.
    static func logStop(unanswered: Int, of total: Int, _ error: Error) {
        let reason = error is CancellationError ? "cancelled" : (error as? S3Error)?.caseName ?? "\(type(of: error))"
        AmplifyLogging.logger(for: "AmplifyS3Client").debug(
            "Stopped removing the objects with \(unanswered) of \(total) keys not answered: \(reason)."
        )
    }

    /// The SDK writes the keys into XML, where it drops U+0001-U+001F other than tab, line feed and carriage return, and
    /// cuts the key at U+0000, so S3 would remove another key; with U+FFFE or U+FFFF, the body holds bytes that are not
    /// UTF-8, so it is not well-formed XML.
    ///
    /// - Throws: `S3Error.validation` for a key with such a character.
    static func validateForXML(_ key: String) throws {
        guard let scalar = key.unicodeScalars.first(where: { !$0.isXMLCharacter }) else {
            return
        }
        throw S3Error.validation(
            "The path has the character \(String(format: "U+%04X", scalar.value)), which XML 1.0 cannot carry, and "
                + "removeMany sends its paths to S3 as XML.",
            "Remove that object with remove(path:), which sends its key in the URL."
        )
    }

    /// Whether `name` is a directory bucket's, or a directory bucket access point's, by the suffixes S3 keeps for them.
    static func isDirectoryBucket(_ name: String) -> Bool {
        name.hasSuffix("--x-s3") || name.hasSuffix("--xa-s3")
    }

    /// DeleteObjects in a directory bucket refuses a key that is all whitespace, or that has a control character other
    /// than a tab, line feed or carriage return, and with it every key of the request.
    ///
    /// - Throws: `S3Error.validation` for such a key.
    static func validateForDirectoryBucket(_ key: String) throws {
        let problem: String
        if key.allSatisfy(\.isWhitespace) {
            problem = "is all whitespace"
        } else if let scalar = key.unicodeScalars.first(where: \.isRefusedInDirectoryBuckets) {
            problem = "has the control character \(String(format: "U+%04X", scalar.value))"
        } else {
            return
        }
        throw S3Error.validation(
            "The path \(problem), and in a directory bucket S3 refuses a DeleteObjects request with such a key, "
                + "removing none of its keys.",
            "Remove that object with remove(path:)."
        )
    }
}

extension ClientCore {
    /// One DeleteObjects call for `keys`, through the SDK client for `target`'s region. It is never accelerated: it
    /// moves no data.
    ///
    /// - Throws: What `perform` throws, and `S3Error.unknown` for an entry without a key.
    func removeBatch(_ keys: ArraySlice<String>, in target: BucketTarget) async throws -> S3RemoveManyResult {
        let input = DeleteObjectsInput(
            bucket: target.bucketName,
            // Not quiet, so S3 lists the keys it removed as well as those it did not.
            delete: S3ClientTypes.Delete(objects: keys.map { S3ClientTypes.ObjectIdentifier(key: $0) }, quiet: false)
        )
        let output = try await perform("remove the objects") {
            try await context.client(for: target).deleteObjects(input: input)
        }
        let sent = Self.sentKeys(keys)
        let removedItems = try (output.deleted ?? []).map { deleted in
            // S3 sets `VersionId` only for a version the request names, and none is named.
            try S3Item(path: Self.key(deleted.key, sent: sent), versionID: deleted.deleteMarkerVersionId)
        }
        let failures = try (output.errors ?? []).map { error in
            try S3RemoveManyResult.Failure(
                path: Self.key(error.key, sent: sent),
                code: error.code,
                message: error.message,
                versionID: error.versionId
            )
        }
        return S3RemoveManyResult(removedItems: removedItems, failures: failures)
    }

    /// The key as it was sent: S3 echoes keys in XML, whose parser turns a CR or a CRLF into an LF.
    private static func key(_ key: String?, sent: [[UInt8]: String]) throws -> String {
        guard let key else {
            throw S3Error.unknown("S3's delete response has an entry without a key.", S3ErrorMapper.Text.retry)
        }
        return sent[Array(key.utf8)] ?? key
    }

    /// Each sent key by its echo's form, as S3 keys are bytes and String's == ignores Unicode normalization; a batch
    /// never holds two different keys with one form.
    private static func sentKeys(_ keys: ArraySlice<String>) -> [[UInt8]: String] {
        Dictionary(keys.map { ($0.echoForm, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

private extension String {
    /// The UTF-8 of the key as XML parsing gives S3's echo of it: a CR or a CRLF becomes an LF.
    var echoForm: [UInt8] {
        // Literal, by code unit as libxml2 goes: otherwise a CR followed by a combining mark is not matched.
        Array(replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\r", with: "\n", options: .literal).utf8)
    }
}

private extension Unicode.Scalar {
    /// Whether XML 1.0 can carry the character: tab, line feed, carriage return, and U+0020 up, except U+FFFE and
    /// U+FFFF. A scalar is never a surrogate.
    var isXMLCharacter: Bool {
        switch value {
        case 0x9, 0xa, 0xd, 0x20 ... 0xfffd, 0x10000 ... 0x10ffff:
            true
        default:
            false
        }
    }

    /// Whether DeleteObjects in a directory bucket refuses a key with the character: a control character other than a
    /// tab, line feed or carriage return.
    var isRefusedInDirectoryBuckets: Bool {
        properties.generalCategory == .control && ![0x9, 0xa, 0xd].contains(value)
    }
}
