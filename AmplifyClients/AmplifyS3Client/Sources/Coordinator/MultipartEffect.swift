//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation
import SmithySerialization

/// A multipart upload's work that suspends: its SDK calls, and its parts' copies and presigns. It runs as every effect
/// does, off the actor, with one result.
enum MultipartEffect: Sendable {
    /// Sends transfer `id`'s CreateMultipartUpload with `context`, the client that submitted it.
    case create(TransferID, MultipartUploadMachine.CreateRequest, ServiceContext)
    /// Copies `tag`'s part to a file of its own in `staging`, on the blocking-I/O queue a step at a time, until its
    /// machine no longer wants it.
    case slice(TaskTag, MultipartUploadMachine.PartSlice, StagingDirectory)
    /// Presigns `tag`'s UploadPart with `context`.
    case presignPart(TaskTag, MultipartUploadMachine.PartRequest, ServiceContext)
    /// Sends transfer `id`'s CompleteMultipartUpload with `context`.
    case complete(TransferID, MultipartUploadMachine.CompleteRequest, ServiceContext)
    /// Sends AbortMultipartUpload with `context`, at most one per upload ID at a time (T4).
    case abort(MultipartUploadMachine.AbortRequest, ServiceContext)
    /// Lists, page by page, the parts S3 has of transfer `id`'s upload, found in the store, with `context`.
    case listParts(TransferID, MultipartUploadMachine.ListPartsRequest, ServiceContext)
    /// Sends transfer `id`'s HeadObject with `context`, for the object its upload would have made, once S3 answered its
    /// Complete, or the ListParts or a part of an upload found in the store, with `NoSuchUpload`.
    case head(TransferID, MultipartUploadMachine.HeadRequest, ServiceContext)

    /// The result of an effect refused because the coordinator is draining.
    func refused(with error: Error) -> EffectOutcome {
        switch self {
        case .create(let id, _, _):
            .multipart(.createFailed(id, error))
        case .slice(let tag, _, _):
            .multipart(.sliceFailed(tag, error))
        case .presignPart(let tag, _, _):
            .presignFailed(tag, error)
        case .complete(let id, _, _):
            .multipart(.completeFailed(id, error))
        case .abort(let request, _):
            .multipart(.abortFailed(uploadId: request.uploadId, error))
        case .listParts(let id, _, _):
            .multipart(.listPartsFailed(id, error))
        case .head(let id, _, _):
            .multipart(.headFailed(id, error))
        }
    }

    /// The fixed phrases the error mapper's texts and logs use, after "could not".
    static let createAction = "create the multipart upload"
    static let completeAction = "complete the multipart upload"
    static let abortAction = "abort the multipart upload"
    static let listPartsAction = "list the multipart upload's parts"
    static let headAction = "read the uploaded object's properties"

    /// The most pages ListParts is asked for, one per part at worst: a reply that never ends stops there.
    static let maximumListPartsPages = PartPlan.maximumPartCount

    static let missingUploadId = S3Error.unknown(
        "S3 created the multipart upload without returning its upload ID.",
        "Start the upload again."
    )

    /// A Complete's 200 that names no object: S3 answers 200 before it has completed the upload, so a body cut short,
    /// which the SDK reads as an output without an ETag, says nothing about it.
    struct CompletedWithoutETag: Error {}

    /// `output`, if it names the object with its ETag. Without one it is an unreadable response, which the Complete's
    /// budget sends again: if S3 did complete the upload, the next Complete's `NoSuchUpload` goes to HeadObject.
    static func completed(_ output: CompleteMultipartUploadOutput) throws -> CompleteMultipartUploadOutput {
        guard let eTag = output.eTag, !eTag.isEmpty else {
            throw ResponseDecodingError(wrapped: CompletedWithoutETag())
        }
        return output
    }
}

/// What a multipart upload's SDK call or part copy came back with; a part's URL comes back as any presign's does.
enum MultipartOutcome: Sendable {
    /// Transfer `id`'s upload is `uploadId`, made for `key`, the CreateRequest's.
    case created(TransferID, key: String, uploadId: String)
    case createFailed(TransferID, any Error)
    /// `tag`'s part was copied to `file`.
    case sliced(TaskTag, URL)
    /// `tag`'s part could not be copied; no file is left.
    case sliceFailed(TaskTag, any Error)
    /// Transfer `id`'s object, with its ETag and version ID.
    case completed(TransferID, eTag: String?, versionID: String?)
    case completeFailed(TransferID, any Error)
    /// S3 aborted upload `uploadId`, or has no such upload.
    case aborted(uploadId: String)
    /// The abort of upload `uploadId` failed.
    case abortFailed(uploadId: String, any Error)
    /// The parts S3 has of transfer `id`'s upload.
    case partsListed(TransferID, [MultipartUploadMachine.ListedPart])
    case listPartsFailed(TransferID, any Error)
    /// Transfer `id`'s HeadObject read `object`.
    case headed(TransferID, MultipartUploadMachine.HeadedObject)
    case headFailed(TransferID, any Error)

    /// The transfer the outcome is for, and the event its machine is given; `nil` for an abort's.
    var routed: (transfer: TransferID, event: TransferEvent)? {
        switch self {
        case .partsListed(let id, let parts):
            (id, .partsListed(parts))
        case .listPartsFailed(let id, let error):
            (id, .listPartsFailed(error))
        case .created(let id, let key, let uploadId):
            (id, .created(key: key, uploadId: uploadId))
        case .createFailed(let id, let error):
            (id, .createFailed(error))
        case .sliced(let tag, let file):
            (tag.transfer, .partSliced(tag, file))
        case .sliceFailed(let tag, let error):
            (tag.transfer, .sliceFailed(tag, error))
        case .completed(let id, let eTag, let versionID):
            (id, .uploadCompleted(eTag: eTag, versionID: versionID))
        case .completeFailed(let id, let error):
            (id, .completeFailed(error))
        case .headed(let id, let object):
            (id, .objectHeaded(object))
        case .headFailed(let id, let error):
            (id, .headFailed(error))
        case .aborted, .abortFailed:
            nil
        }
    }
}

extension TransferCoordinator {
    /// How S3 answered an abort.
    enum AbortAnswer {
        /// S3 aborted the upload, or has no such upload.
        case cleared
        /// S3 refused it with `AccessDenied`, as without `s3:AbortMultipartUpload`; a later try would be refused too.
        case refused
        /// Any other failure, which a later try may get past, as a network failure or credentials S3 didn't take.
        case failed

        /// The answer of an abort that threw `error`: `.refused` only for S3's `AccessDenied` code, since the other
        /// `S3Error.accessDenied`s, as expired credentials or a skewed clock, pass with new credentials or a set clock.
        init(failure error: Error) {
            self = (error as? S3Error)?.s3ErrorCode == "AccessDenied" ? .refused : .failed
        }
    }
}

// MARK: - SDK inputs

extension MultipartUploadMachine.CreateRequest {
    /// The upload's one request with the object's content type, metadata and server-side encryption (D19), each a
    /// header. None of them goes through S3 Transfer Acceleration.
    var input: CreateMultipartUploadInput {
        CreateMultipartUploadInput(
            bucket: target.bucketName,
            contentType: contentType,
            key: key,
            metadata: metadata.mapValues(Self.headerValue),
            serverSideEncryption: serverSideEncryption.flatMap { S3ClientTypes.ServerSideEncryption(rawValue: $0.algorithm) },
            ssekmsKeyId: serverSideEncryption?.keyID
        )
    }

    /// `value` as its `x-amz-meta-` header carries it: as given if it is printable ASCII, else as one RFC 2047 encoded
    /// word of its UTF-8, which S3 decodes before it stores the value. URLSession would send other text as Latin-1, or
    /// as nothing, and the signature, over its UTF-8, would not match. S3 counts the value at this encoded size against
    /// its 2 KB metadata limit.
    static func headerValue(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { !$0.isPrintableASCII }) else {
            return value
        }
        return "=?UTF-8?B?" + Data(value.utf8).base64EncodedString() + "?="
    }
}

extension MultipartUploadMachine.CompleteRequest {
    /// Every part by its number, with its ETag.
    var input: CompleteMultipartUploadInput {
        CompleteMultipartUploadInput(
            bucket: target.bucketName,
            key: key,
            multipartUpload: S3ClientTypes.CompletedMultipartUpload(
                parts: parts.map { S3ClientTypes.CompletedPart(eTag: $0.eTag, partNumber: $0.number) }
            ),
            uploadId: uploadId
        )
    }
}

extension MultipartUploadMachine.AbortRequest {
    var input: AbortMultipartUploadInput {
        AbortMultipartUploadInput(bucket: target.bucketName, key: key, uploadId: uploadId)
    }
}

extension MultipartUploadMachine.ListPartsRequest {
    /// The page after the part numbered `marker`; the first page for `nil`.
    func input(after marker: String?) -> ListPartsInput {
        ListPartsInput(bucket: target.bucketName, key: key, partNumberMarker: marker, uploadId: uploadId)
    }
}

extension MultipartUploadMachine.HeadRequest {
    var input: HeadObjectInput {
        HeadObjectInput(bucket: target.bucketName, key: key)
    }
}

extension MultipartUploadMachine.ListedPart {
    /// A part as ListParts lists it; `nil` for one without a number or an ETag, which the upload sends again.
    init?(_ part: S3ClientTypes.Part) {
        guard let number = part.partNumber, let eTag = part.eTag else {
            return nil
        }
        self.init(number: number, eTag: eTag, size: part.size.map(Int64.init))
    }
}
