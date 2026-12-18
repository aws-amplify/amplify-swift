//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// MARK: - Events and actions

extension MultipartUploadMachine {
    /// What the machine is told. The cases a single-part upload also has mean what `TransferEvent`'s do, but
    /// `.completed`, which also brings a stopped task's end, whatever its result.
    enum Event: Sendable {
        /// The upload was submitted.
        case start
        /// Its handle paused, resumed or cancelled it.
        case command(TransferCommand)
        /// The upload's path resolved to `key`.
        case resolved(key: String)
        /// The path could not be resolved; the error is an `S3Error`.
        case resolveFailed(any Error)
        /// CreateMultipartUpload made the upload `uploadId`. `key` is the CreateRequest's, passed back rather than read
        /// from S3's answer: an abort of a Create result outside `creating` names it.
        case created(key: String, uploadId: String)
        /// CreateMultipartUpload failed.
        case createFailed(any Error)
        /// One of the coordinator's part slots is free for this upload.
        case slotGranted
        /// The bytes of `tag`'s part were copied to `file`, which the machine then owns.
        case partSliced(TaskTag, URL)
        /// The bytes of `tag`'s part could not be copied; the error is an `UploadSource.Failure`, an `S3Error`, or
        /// that of the read or the write.
        case sliceFailed(TaskTag, any Error)
        /// The UploadPart URL presigned for `tag`.
        case presigned(TaskTag, URL)
        /// No URL could be presigned for `tag`; the error is an `S3Error`, as `ClientCore.perform` maps it, and one
        /// that may pass counts in the part's budget.
        case presignFailed(TaskTag, any Error)
        /// The task for `tag` was made, suspended. Unless the machine resumes it now, the coordinator cancels it.
        case taskCreated(TaskTag)
        /// No task could be made for `tag`; the refusal counts in the part's budget.
        case taskFailed(TaskTag, any Error)
        /// A resumed task has sent `bytes` of its part so far.
        case progress(TaskTag, bytes: Int64, total: Int64?)
        /// A resumed task ended, with a response or without one, whether it ran to its end or the machine stopped it.
        case completed(TaskTag, Result<TaskResponse, any Error>)
        /// CompleteMultipartUpload made the object, with this ETag and version ID.
        case uploadCompleted(eTag: String?, versionID: String?)
        /// CompleteMultipartUpload failed; the error is as `ClientCore.perform` maps it.
        case completeFailed(any Error)
        /// `deadline` has passed.
        case due
        /// As the session first opens after a relaunch: the tasks of the upload's earlier launch.
        case linked(LinkedTasks)
        /// ListParts listed the parts S3 has of the upload.
        case partsListed([ListedPart])
        /// ListParts failed; with S3's `NoSuchUpload`, S3 has no such upload.
        case listPartsFailed(any Error)
        /// HeadObject read the object the upload would have made.
        case objectHeaded(HeadedObject)
        /// HeadObject failed.
        case headFailed(any Error)
        /// Startup cleanup ends the upload, found in the store, with `error`, as a cancel ends it; S3's answer to a
        /// ListParts, Complete or HeadObject in flight, or to a Complete that waits to be sent again, decides first.
        case fail(S3Error)
    }

    /// What the machine asks of the coordinator. The cases a single-part upload also has mean what `TransferAction`'s
    /// do.
    enum Action: Sendable {
        /// Resolves `path` with the identity ID provider of the client that submitted the upload; `.resolved` or
        /// `.resolveFailed` follows.
        case resolveKey(S3Path)
        /// Sends CreateMultipartUpload with the credentials of the client that submitted the upload; `.created` or
        /// `.createFailed` follows.
        case createUpload(CreateRequest)
        /// Copies a part's bytes to a staged file of its own on the coordinator's blocking-I/O queue; `.partSliced` or
        /// `.sliceFailed` follows. The file of a slice that comes back to a finished machine is the coordinator's to
        /// delete.
        case slicePart(TaskTag, PartSlice)
        /// Presigns an UploadPart for `tag`'s attempt; `.presigned` or `.presignFailed` follows.
        case presignPart(TaskTag, PartRequest)
        /// Makes a suspended task for `request`; `.taskCreated` or `.taskFailed` follows.
        case startTask(TaskTag, TransportRequest)
        /// Resumes a task that was just made.
        case resumeTask(TaskTag)
        /// Cancels a running task, whose completion still follows, whatever it is: a task that finished first brings
        /// its part's ETag, and an abort waits for the task to end (T6).
        case stopTask(TaskTag)
        /// Deletes a staged part file on the coordinator's blocking-I/O queue.
        case removeFile(URL)
        /// Sends CompleteMultipartUpload; `.uploadCompleted` or `.completeFailed` follows.
        case completeUpload(CompleteRequest)
        /// Aborts an upload: an obligation the coordinator keeps, at most one in flight, until S3 confirms it or has no
        /// such upload (T4). Nothing follows.
        case abortUpload(AbortRequest)
        /// Writes the transfer's record, unless it is not persisted; the coordinator sets its revision and its dates.
        case persist(TransferRecord)
        /// Writes the record of a part S3 has.
        case persistPart(PartRecord)
        /// Ends the upload. Its handle gets `outcome` once the transfer's writes so far are saved, or failed.
        case finish(TransferOutcome)
        /// Lists the parts S3 has of the upload, with the credentials of the client it runs with; `.partsListed` or
        /// `.listPartsFailed` follows.
        case listParts(ListPartsRequest)
        /// Reads the headers of the object the upload would have made; `.objectHeaded` or `.headFailed` follows.
        case headObject(HeadRequest)
    }
}

// MARK: - Requests

extension MultipartUploadMachine {
    /// The CreateMultipartUpload an upload starts with, the only request that carries the object's content type,
    /// metadata and server-side encryption (D19).
    struct CreateRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let contentType: String
        let metadata: [String: String]
        let serverSideEncryption: S3ServerSideEncryption?
    }

    /// A part's bytes, to copy to a staged file. Once it has read them, the copy fails with
    /// `UploadSource.Failure.changed` unless the source still has `attributes`, so an object never mixes the bytes of a
    /// file that changed during the upload.
    struct PartSlice: Sendable, Equatable {
        let source: URL
        let offset: Int64
        let length: Int64
        let attributes: UploadSource.Attributes
    }

    /// The UploadPart an attempt presigns, valid for `TransferCoordinator.presignedURLLifetime`. It carries none of the
    /// object's content type, metadata and server-side encryption.
    struct PartRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let accelerate: Bool
        let uploadId: String
        let partNumber: Int
    }

    /// The CompleteMultipartUpload that makes the object from its parts.
    struct CompleteRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let uploadId: String
        /// Every part, in number order, each with its number.
        let parts: [CompletedPart]
    }

    /// A part as CompleteMultipartUpload names it.
    struct CompletedPart: Sendable, Equatable {
        let number: Int
        let eTag: String
    }

    /// The AbortMultipartUpload that frees an upload's parts.
    struct AbortRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
        let uploadId: String
    }

    /// The HeadObject of the object an upload S3 no longer has would have made.
    struct HeadRequest: Sendable, Equatable {
        let key: String
        let target: BucketTarget
    }

    /// The object HeadObject read; each field `nil` when S3 didn't give it.
    struct HeadedObject: Sendable, Equatable {
        let eTag: String?
        let versionID: String?
        let size: Int64?
        let lastModified: Date?
    }

    /// The upload's CreateMultipartUpload, for `key`.
    func createRequest(for key: String) -> CreateRequest {
        CreateRequest(
            key: key,
            target: request.target,
            contentType: request.contentType,
            metadata: request.metadata,
            serverSideEncryption: request.serverSideEncryption
        )
    }
}
