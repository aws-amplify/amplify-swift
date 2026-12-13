//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Removes objects in batches of up to 1,000 keys, one DeleteObjects call each, and returns what S3 reported for
    /// each key.
    ///
    /// After `close()` it throws at once. Otherwise the bucket is checked first, then every path, in order, so an
    /// invalid one sends nothing, and the identity ID provider is asked once however many `fromIdentityID` paths there
    /// are. An empty `paths` sends nothing. The keys then go in order, the first 1,000 in one batch and the next 1,000
    /// in the next, each batch through the SDK client for the bucket's region, never with Transfer Acceleration, and
    /// with the CRC32 checksum S3 requires, which the SDK computes. Duplicate paths are sent as given. The task is
    /// checked for a cancel before each batch, but the client is not checked again: a call that started before
    /// `close()` sends every batch.
    ///
    /// S3 answers a key that does not exist as it answers one it removed. With versioning, as for `remove`, S3 adds a
    /// delete marker and keeps the object's versions; when versioning is suspended, it also deletes the version whose
    /// ID is null, if there is one. S3 reads the keys as XML, so a path with a character that XML 1.0 cannot carry,
    /// such as U+0001, is refused; `remove` sends the key in the URL, and can remove that object.
    ///
    /// - Parameters:
    ///   - paths: The objects' keys, or resolvers that build them from the identity ID.
    ///   - options: The bucket, when it is not `clientConfiguration.bucket`.
    /// - Returns: What S3 reported, batch by batch, each batch's entries in S3's order. `removedItems` has an item for
    ///   each key S3 reported as removed, with the key as `path` and, as `versionId`, the version ID of the delete
    ///   marker S3 added, as `remove` returns it; `nil` without versioning. `failures` has each key S3 did not remove,
    ///   with S3's error code, such as "AccessDenied" for a key the credentials may not remove, and S3's message.
    /// - Throws: `S3Error.validation` for a `fromOutputs` name that `buckets` does not have, a `fromBucketInfo` bucket
    ///   whose name or region is empty or contains whitespace, or a path that is empty, starts with "/", or has a
    ///   character that XML 1.0 cannot carry; `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a
    ///   client without an identity ID provider, or for a region, bucket or `configureClient` endpoint setting that
    ///   S3's endpoint rules refuse; `S3Error.credentials` if the credentials provider or the identity ID provider
    ///   fails. A batch that fails as a whole throws its mapped error: `S3Error.accessDenied` if S3 refuses the
    ///   request, `S3Error.notFound` if the bucket does not exist, `S3Error.unknown` if S3's response has an entry
    ///   without a key, and `S3Error.service` or `S3Error.unknown` for other failures. Earlier batches may already be
    ///   removed, and some of the failing batch's objects too; the batches after it are not sent. `CancellationError`
    ///   if the task is cancelled before a batch is sent, or before it fails, with the same caveat; a cancel while the
    ///   last batch is in flight returns the result.
    func removeMany(paths: [S3Path], options: S3RemoveManyOptions = S3RemoveManyOptions()) async throws -> S3RemoveManyResult {
        try core.checkOpen()
        let context = core.context
        let target = try context.target(for: options.bucket)
        // One resolver for every path, so the identity ID provider is asked once.
        var resolver = context.pathResolver()
        var keys: [String] = []
        keys.reserveCapacity(paths.count)
        for path in paths {
            let key = try await resolver.key(for: path)
            try Self.validateForXML(key)
            keys.append(key)
        }
        var removedItems: [S3Item] = []
        var failures: [S3RemoveManyResult.Failure] = []
        for start in stride(from: 0, to: keys.count, by: Self.maxKeysPerRequest) {
            try Task.checkCancellation()
            let batch = keys[start ..< min(start + Self.maxKeysPerRequest, keys.count)]
            let result = try await core.removeBatch(batch, in: target)
            removedItems += result.removedItems
            failures += result.failures
        }
        return S3RemoveManyResult(removedItems: removedItems, failures: failures)
    }
}

private extension AmplifyS3Client {
    /// The most keys one DeleteObjects call takes.
    static let maxKeysPerRequest = 1_000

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
            "A path has the character \(String(format: "U+%04X", scalar.value)), which XML 1.0 cannot carry, and "
                + "removeMany sends its paths to S3 as XML.",
            "Remove that object with remove(path:), which sends its key in the URL."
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
            try S3Item(path: Self.key(deleted.key, sent: sent), versionId: deleted.deleteMarkerVersionId)
        }
        let failures = try (output.errors ?? []).map { error in
            try S3RemoveManyResult.Failure(
                path: Self.key(error.key, sent: sent),
                code: error.code,
                message: error.message,
                versionId: error.versionId
            )
        }
        return S3RemoveManyResult(removedItems: removedItems, failures: failures)
    }

    /// The key as it was sent: S3 echoes keys in XML, whose parser turns a CR or a CRLF into an LF.
    private static func key(_ key: String?, sent: [String: String]) throws -> String {
        guard let key else {
            throw S3Error.unknown("S3's delete response has an entry without a key.", S3ErrorMapper.Text.retry)
        }
        return sent[key] ?? key
    }

    /// Each sent key by the form XML parsing gives it; a form that two different keys share is left out, since S3's
    /// answer can't tell them apart.
    private static func sentKeys(_ keys: ArraySlice<String>) -> [String: String] {
        var byForm: [String: String] = [:]
        var shared: Set<String> = []
        for key in keys {
            let form = key.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if let existing = byForm[form], existing != key {
                shared.insert(form)
            } else {
                byForm[form] = key
            }
        }
        for form in shared {
            byForm[form] = nil
        }
        return byForm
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
}
