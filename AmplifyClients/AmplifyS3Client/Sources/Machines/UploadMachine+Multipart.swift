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
    /// to 5 GiB, which holds any such file: D19's one-part route. Metadata names or a content type that the Create's
    /// headers can't carry fail it first.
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

    /// Whether `tag`'s part is still being copied for that attempt: a pause keeps the copy, and a stop or a cancel
    /// drops it.
    func wantsCopy(for tag: TaskTag) -> Bool {
        multipart?.parts[tag.part]?.state == .slicing(tag)
    }
}

// MARK: - The Create's headers

extension UploadMachine.Request {
    /// `S3Error.validation` for what CreateMultipartUpload can't send as a header, since URLSession would send other
    /// bytes than the signature covers: a metadata name with a character an HTTP header's name can't hold, or a content
    /// type with one that isn't printable ASCII. A metadata value is RFC 2047-encoded instead (`MultipartEffect`).
    var headerFailure: S3Error? {
        // Sorted, so the same metadata always reports the same name.
        for name in metadata.keys.sorted() {
            if let scalar = name.unicodeScalars.first(where: { !$0.isHeaderNameCharacter }) {
                return .validation(
                    "A metadata name has the character \(Self.codePoint(scalar)), which an HTTP header's name can't "
                        + "hold, and a multipart upload sends its metadata as headers.",
                    "Use metadata names of ASCII letters, digits and hyphens, such as \"camera-model\"."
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
        case .uploadCompleted(let eTag, let versionId):
            .uploadCompleted(eTag: eTag, versionId: versionId)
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
