//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import CryptoKit
import Foundation

// MARK: - Confirming a Complete with HeadObject

/// S3 answers a Complete with `NoSuchUpload` once it has no such upload, which it has also when it completed the upload
/// and its first answer was lost. So the machine asks HeadObject whether the object is there: an object the upload made
/// completes it, and anything else fails it with the `NoSuchUpload`, or cancels it if a cancel came meanwhile. No abort
/// is sent either way, since S3 has no upload to abort. After a relaunch, ListParts' `NoSuchUpload` leads here too, and
/// so does a part's PUT's (`+Reattach`).
extension MultipartUploadMachine {
    /// How much earlier than the upload's start, by the device's clock, S3 may date the object the upload made: the
    /// clock skew S3 allows a signed request.
    static let clockSkewAllowance: TimeInterval = 15 * 60

    /// The ETag S3 gives the object that a multipart upload of `parts` makes: the MD5 of the parts' 16-byte digests in
    /// part order, in lowercase hex, then "-" and the parts' count. `nil` for no parts, or a part whose ETag, quotes
    /// trimmed, isn't 32 hex digits.
    static func multipartETag(of parts: [CompletedPart]) -> String? {
        guard !parts.isEmpty else {
            return nil
        }
        var digests: [UInt8] = []
        digests.reserveCapacity(parts.count * 16)
        for part in parts {
            guard let digest = digest(ofETag: part.eTag) else {
                return nil
            }
            digests += digest
        }
        let hex = Insecure.MD5.hash(data: digests).map { String(format: "%02x", $0) }.joined()
        return "\(hex)-\(parts.count)"
    }

    /// Whether the upload made `object`: S3 has every part, the object's ETag is the one those parts make, it has the
    /// file's size, and S3 dated it no earlier than the upload started, give or take `clockSkewAllowance`. So another
    /// upload of the key, an earlier one of as many parts included, isn't taken for it.
    func made(_ object: HeadedObject) -> Bool {
        guard parts.allUploaded, let expected = Self.multipartETag(of: parts.uploadedParts),
              object.eTag.map(Self.unquoted)?.lowercased() == expected, object.size == attributes.size,
              let lastModified = object.lastModified, let startedAt else {
            return false
        }
        return lastModified >= startedAt.addingTimeInterval(-Self.clockSkewAllowance)
    }

    /// S3 has no such upload, as its `NoSuchUpload`, `error`, to a Complete or ListParts, or to a part of an upload
    /// found in the store, says: the parts' tasks are stopped, since S3 has nothing to take their parts, and HeadObject
    /// is asked whether the upload completed; `error` is what the upload ends with otherwise. While completing, no part
    /// runs.
    mutating func confirmGone(_ error: Error, paused: Bool, cancelRequested: Bool, _ context: TransferMachineContext) -> [Action] {
        guard let key else {
            return []
        }
        ending = UploadMachine.map(error)
        phase = .confirming(paused: paused, cancelRequested: cancelRequested)
        return stopParts(context) + [.headObject(HeadRequest(key: key, target: request.target))]
    }

    /// S3 has no such upload, so none is aborted: an object the upload made completes it, with that object's ETag and
    /// version ID, paused or not; otherwise it fails with S3's `NoSuchUpload`, or is cancelled if a cancel came
    /// meanwhile.
    mutating func objectHeaded(_ object: HeadedObject) -> [Action] {
        guard case .confirming(_, let cancelRequested) = phase, let key else {
            return []
        }
        uploadId = nil
        guard made(object) else {
            return finish(.failure(cancelRequested ? Self.cancelled : ending ?? Self.cancelled))
        }
        transferred = max(transferred, attributes.size)
        let item = S3Item(
            path: key,
            size: attributes.size,
            eTag: object.eTag,
            contentType: request.contentType,
            metadata: request.metadata,
            versionID: object.versionID
        )
        self.item = item
        return finish(.success(.upload(S3UploadResult(item: item))))
    }

    /// HeadObject failed, so whether the upload completed isn't known: it fails with S3's `NoSuchUpload`, or is
    /// cancelled if a cancel came meanwhile. S3 has no upload to abort.
    mutating func headFailed(_ error: Error) -> [Action] {
        guard case .confirming(_, let cancelRequested) = phase else {
            return []
        }
        uploadId = nil
        return finish(.failure(cancelRequested ? Self.cancelled : ending ?? UploadMachine.map(error)))
    }
}

private extension MultipartUploadMachine {
    /// The 16 bytes of a part's ETag, the hex of an MD5, quotes trimmed; `nil` for any other ETag.
    static func digest(ofETag eTag: String) -> [UInt8]? {
        let hex = Array(unquoted(eTag).utf8)
        guard hex.count == 32 else {
            return nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for index in stride(from: 0, to: 32, by: 2) {
            guard let high = hexValue(of: hex[index]), let low = hexValue(of: hex[index + 1]) else {
                return nil
            }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    static func hexValue(of digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"):
            digit - UInt8(ascii: "0")
        case UInt8(ascii: "a") ... UInt8(ascii: "f"):
            digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A") ... UInt8(ascii: "F"):
            digit - UInt8(ascii: "A") + 10
        default:
            nil
        }
    }

    static func unquoted(_ eTag: String) -> String {
        eTag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}
