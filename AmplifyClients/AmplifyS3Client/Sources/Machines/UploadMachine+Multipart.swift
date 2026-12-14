//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - The multipart route

extension UploadMachine {
    /// Whether the inspected file goes up as a multipart upload: one larger than the threshold, and any upload with
    /// server-side encryption, which a query-signed PUT can't carry (D19).
    func isMultipart(_ attributes: UploadSource.Attributes) -> Bool {
        attributes.size > multipartUploadThreshold || request.serverSideEncryption != nil
    }

    /// Hands the upload to a multipart upload of the inspected file, which gets every event from then on, and starts
    /// it, paused if the upload was. An upload with server-side encryption at or below the threshold is one part of up
    /// to 5 GiB, which holds any such file: D19's one-part route. Metadata, a content type or a KMS key ID that the
    /// Create's headers can't carry fail it first.
    mutating func routeToMultipart(
        _ attributes: UploadSource.Attributes,
        paused: Bool,
        context: TransferMachineContext
    ) -> [TransferAction] {
        if let invalid = request.headerFailure {
            return finish(.failure(invalid))
        }
        let partSize = attributes.size > multipartUploadThreshold ? multipartUploadPartSize : PartPlan.maximumPartSize
        var machine = MultipartUploadMachine(
            id: id,
            path: path,
            local: local,
            attributes: attributes,
            request: request,
            kind: kind,
            partSize: partSize,
            watchdog: watchdog
        )
        var actions = machine.transition(.start, context: context)
        if paused {
            actions += machine.transition(.command(.pause), context: context)
        }
        multipart = machine
        phase = .multipart
        return actions.map(\.transferAction)
    }

    /// Gives `event` to the multipart upload, unless only a single-part upload or a download has it.
    mutating func multipartTransition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        guard let event = event.multipartEvent else {
            return []
        }
        // In place, so the parts aren't copied for each event.
        return (multipart?.transition(event, context: context) ?? []).map(\.transferAction)
    }

    /// Whether `tag`'s part is still being copied for that attempt: a pause, a stop or a cancel drops the copy.
    func wantsCopy(for tag: TaskTag) -> Bool {
        multipart?.parts[tag.part]?.state == .slicing(tag)
    }

    /// Whether `tag`'s part still waits for the end of that stopped task, which is taken as ended after 30 s (T6).
    func awaitsStop(of tag: TaskTag) -> Bool {
        guard case .stopping(let stopped, _, _)? = multipart?.parts[tag.part]?.state else {
            return false
        }
        return stopped == tag
    }
}

// MARK: - The Create's headers

extension UploadMachine.Request {
    /// S3's limit on user metadata, in bytes: the UTF-8 of the names, without `x-amz-meta-`, and of the values as sent.
    /// S3 counts an RFC 2047-encoded value before it decodes it.
    static let maximumMetadataBytes = 2_048

    /// `S3Error.validation` for what CreateMultipartUpload can't send: a metadata name with a character an HTTP
    /// header's name can't hold, or a content type or a KMS key ID with one that isn't printable ASCII, since
    /// URLSession would send other bytes than the signature covers; an empty KMS key ID; two metadata names equal but
    /// for case, of which the SDK sends only one; or metadata over S3's 2 KB as the Create sends it. A metadata value
    /// is RFC 2047-encoded instead (`MultipartEffect`).
    var headerFailure: S3Error? {
        var lowercased: Set<String> = []
        // Sorted, so the same metadata always reports the same name.
        for name in metadata.keys.sorted() {
            if let scalar = name.unicodeScalars.first(where: { !$0.isHeaderNameCharacter }) {
                return .validation(
                    "A metadata name has the character \(Self.codePoint(scalar)), which an HTTP header's name can't "
                        + "hold, and a multipart upload sends its metadata as headers.",
                    "Use metadata names of ASCII letters, digits and hyphens, such as \"camera-model\"."
                )
            }
            if !lowercased.insert(name.lowercased()).inserted {
                return .validation(
                    "Two metadata names differ only in case, and a multipart upload sends its metadata as headers, "
                        + "whose names ignore case, so it would send only one of them.",
                    "Use metadata names that differ in more than case: S3 stores them in lowercase."
                )
            }
        }
        if let scalar = contentType.unicodeScalars.first(where: { !$0.isPrintableASCII }) {
            return .validation(
                "The content type has the character \(Self.codePoint(scalar)), which a multipart upload can't send: "
                    + "CreateMultipartUpload sends the content type as a signed header, which carries printable ASCII only.",
                "Pass a media type of ASCII characters, such as \"image/jpeg\"."
            )
        }
        if let keyID = serverSideEncryption?.keyID {
            if keyID.isEmpty {
                return .validation(
                    "The KMS key ID is empty.",
                    "Pass the key's ID, ARN, alias name or alias ARN, or use SSE-KMS with the AWS managed key."
                )
            }
            if let scalar = keyID.unicodeScalars.first(where: { !$0.isPrintableASCII }) {
                return .validation(
                    "The KMS key ID has the character \(Self.codePoint(scalar)), which a multipart upload can't send: "
                        + "CreateMultipartUpload sends the key ID as a signed header, which carries printable ASCII only.",
                    "Pass the key's ID, ARN, alias name or alias ARN as AWS KMS shows it."
                )
            }
        }
        let bytes = metadata.reduce(0) { $0 + $1.key.utf8.count + MultipartUploadMachine.CreateRequest.headerValue($1.value).utf8.count }
        if bytes > Self.maximumMetadataBytes {
            // The size only: the text never holds the metadata.
            return .validation(
                "The metadata is \(bytes) bytes as a multipart upload sends it; S3 takes at most 2048 bytes of "
                    + "metadata names and values.",
                "Shorten the metadata. A multipart upload sends a value that isn't printable ASCII RFC 2047-encoded, "
                    + "as about 4/3 of its UTF-8 bytes plus 12, so ASCII values take the fewest."
            )
        }
        return nil
    }

    private static func codePoint(_ scalar: Unicode.Scalar) -> String {
        String(format: "U+%04X", scalar.value)
    }
}

extension Unicode.Scalar {
    /// Whether URLSession sends it as the signer signs it: a printable ASCII character, from a space to `~`.
    var isPrintableASCII: Bool {
        (0x20 ... 0x7e).contains(value)
    }

    /// Whether an HTTP header's name may hold it: an ASCII letter or digit, or one of the 15 symbols of an HTTP token,
    /// such as `-`, `_` and `.`.
    var isHeaderNameCharacter: Bool {
        switch self {
        case "a" ... "z", "A" ... "Z", "0" ... "9":
            true
        default:
            "!#$%&'*+-.^_`|~".unicodeScalars.contains(self)
        }
    }
}

// MARK: - Events and actions

extension TransferEvent {
    /// The event as a multipart upload's machine takes it; `nil` for one only a single-part upload or a download has.
    var multipartEvent: MultipartUploadMachine.Event? {
        switch self {
        case .start:
            .start
        case .command(let command):
            .command(command)
        case .resolved(let key):
            .resolved(key: key)
        case .resolveFailed(let error):
            .resolveFailed(error)
        case .created(let key, let uploadId):
            .created(key: key, uploadId: uploadId)
        case .createFailed(let error):
            .createFailed(error)
        case .slotGranted:
            .slotGranted
        case .partSliced(let tag, let file):
            .partSliced(tag, file)
        case .sliceFailed(let tag, let error):
            .sliceFailed(tag, error)
        case .presigned(let tag, let url):
            .presigned(tag, url)
        case .presignFailed(let tag, let error):
            .presignFailed(tag, error)
        case .taskCreated(let tag):
            .taskCreated(tag)
        case .taskFailed(let tag, let error):
            .taskFailed(tag, error)
        case .progress(let tag, let bytes, let total):
            .progress(tag, bytes: bytes, total: total)
        case .completed(let tag, let result):
            .completed(tag, result)
        case .uploadCompleted(let eTag, let versionID):
            .uploadCompleted(eTag: eTag, versionID: versionID)
        case .completeFailed(let error):
            .completeFailed(error)
        case .due:
            .due
        case .linked(let tasks):
            .linked(tasks)
        case .partsListed(let parts):
            .partsListed(parts)
        case .listPartsFailed(let error):
            .listPartsFailed(error)
        case .objectHeaded(let object):
            .objectHeaded(object)
        case .headFailed(let error):
            .headFailed(error)
        case .fail(let error):
            .fail(error)
        case .fileInspected, .inspectFailed, .dataStaged, .stageFailed, .taskPaused, .fileRead, .readFailed, .fileMoved,
             .moveFailed:
            nil
        }
    }
}

extension MultipartUploadMachine.Action {
    /// The action as the coordinator carries it out.
    var transferAction: TransferAction {
        switch self {
        case .resolveKey(let path):
            .resolveKey(path)
        case .createUpload(let request):
            .createUpload(request)
        case .slicePart(let tag, let slice):
            .slicePart(tag, slice)
        case .presignPart(let tag, let request):
            .presignPart(tag, request)
        case .startTask(let tag, let request):
            .startTask(tag, request)
        case .resumeTask(let tag):
            .resumeTask(tag)
        case .stopTask(let tag):
            .stopTask(tag)
        case .removeFile(let file):
            .removeFile(file)
        case .completeUpload(let request):
            .completeUpload(request)
        case .abortUpload(let request):
            .abortUpload(request)
        case .persist(let record):
            .persist(record)
        case .persistPart(let part):
            .persistPart(part)
        case .finish(let outcome):
            .finish(outcome)
        case .listParts(let request):
            .listParts(request)
        case .headObject(let request):
            .headObject(request)
        }
    }
}
