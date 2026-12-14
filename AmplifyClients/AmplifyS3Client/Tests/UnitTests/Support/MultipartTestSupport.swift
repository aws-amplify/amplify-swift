//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

/// The multipart upload the machine's tests make: `/tmp/video.mov` to `public/video.mov` in `my-app-bucket`, as upload
/// `mpu-1`.
enum MultipartFixture {
    static let id = TransferID("upload-1")
    static let key = "public/video.mov"
    static let uploadId = "mpu-1"
    static let local = URL(fileURLWithPath: "/tmp/video.mov")
    static let target = BucketTarget(bucketName: "my-app-bucket", region: "us-east-1")
    static let mebibyte: Int64 = 1_024 * 1_024
    static let partSize = 5 * mebibyte

    /// A machine for a file of `parts` parts of 5 MiB, the last `lastPart` bytes long if given, modified 7 s after the
    /// reference date.
    static func machine(
        parts: Int = 6,
        lastPart: Int64? = nil,
        contentType: String = "video/quicktime",
        metadata: [String: String] = [:],
        accelerate: Bool = false,
        encryption: S3ServerSideEncryption? = nil,
        watchdog: StallWatchdog? = nil
    ) -> MultipartUploadMachine {
        let size = Int64(parts - 1) * partSize + (lastPart ?? partSize)
        return machine(
            size: size,
            contentType: contentType,
            metadata: metadata,
            accelerate: accelerate,
            encryption: encryption,
            watchdog: watchdog
        )
    }

    /// A machine for a file of `size` bytes.
    static func machine(
        size: Int64,
        partSize: Int64 = partSize,
        contentType: String = "video/quicktime",
        metadata: [String: String] = [:],
        accelerate: Bool = false,
        encryption: S3ServerSideEncryption? = nil,
        watchdog: StallWatchdog? = nil
    ) -> MultipartUploadMachine {
        MultipartUploadMachine(
            id: id,
            path: .fromString(key),
            local: local,
            attributes: attributes(size: size, modified: 7),
            request: UploadMachine.Request(
                target: target,
                contentType: contentType,
                metadata: metadata,
                accelerate: accelerate,
                serverSideEncryption: encryption
            ),
            partSize: partSize,
            watchdog: watchdog
        )
    }

    /// The tag of part `part`'s `attempt`.
    static func tag(_ part: Int, _ attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: id, part: part, attempt: attempt)
    }

    /// The staged file the copy for part `part`'s `attempt` makes.
    static func file(_ part: Int, _ attempt: Int = 1) -> URL {
        URL(fileURLWithPath: "/tmp/staging/part-\(part).\(attempt)")
    }

    /// An UploadPart URL for part `part`.
    static func url(_ part: Int) -> URL {
        URL(string: "https://my-app-bucket.s3.us-east-1.amazonaws.com/public/video.mov?partNumber=\(part)&uploadId=mpu-1")!
    }

    /// Part `part`'s 2xx, with the ETag `"etag-<part>"`.
    static func uploaded(_ part: Int) -> Result<TaskResponse, any Error> {
        .success(TaskResponse(statusCode: 200, headers: ["ETag": "\"etag-\(part)\""]))
    }

    /// The context at `time` seconds on the clock, with a jitter of one half.
    static func at(_ time: TimeInterval) -> TransferMachineContext {
        TransferMachineContext(
            now: seconds(time),
            date: Date(timeIntervalSinceReferenceDate: 0),
            retryPolicy: RetryPolicy(random: { 0.5 })
        )
    }
}

extension MultipartUploadMachine {
    /// Gives each of `events` at `time` seconds, and returns the last one's actions.
    @discardableResult
    mutating func give(_ events: [Event], at time: TimeInterval = 0) -> [Action] {
        var actions: [Action] = []
        for event in events {
            actions = transition(event, context: MultipartFixture.at(time))
        }
        return actions
    }

    /// Resolves the key and creates the upload of an idle machine, which is then uploading.
    @discardableResult
    mutating func create(at time: TimeInterval = 0) -> [Action] {
        give([.start, .resolved(key: MultipartFixture.key)], at: time)
        return give([.created(key: MultipartFixture.key, uploadId: MultipartFixture.uploadId)], at: time)
    }

    /// Takes part `part`'s current attempt through its copy, URL and task to running; the part must be next to start.
    mutating func run(_ part: Int, attempt: Int = 1, at time: TimeInterval = 0) {
        give([
            .slotGranted,
            .partSliced(MultipartFixture.tag(part, attempt), MultipartFixture.file(part, attempt)),
            .presigned(MultipartFixture.tag(part, attempt), MultipartFixture.url(part)),
            .taskCreated(MultipartFixture.tag(part, attempt))
        ], at: time)
    }

    /// Runs every part to S3 in turn, so the upload is completing.
    mutating func uploadEveryPart(at time: TimeInterval = 0) {
        for part in 1 ... parts.count {
            run(part, at: time)
            give([.completed(MultipartFixture.tag(part), MultipartFixture.uploaded(part))], at: time)
        }
    }
}

extension MultipartUploadMachine.Phase {
    /// "idle", "resolving", "resolving paused", "creating", "creating paused", "uploading", "paused", "completing",
    /// "completing cancelled", "aborting for the Create", "aborting", the finished state's stored name, or after a
    /// relaunch "reattaching", "reconciling" or "confirming", each with " paused" when paused, and "confirming
    /// cancelled".
    var name: String {
        switch self {
        case .idle:
            "idle"
        case .resolving(let paused):
            paused ? "resolving paused" : "resolving"
        case .creating(let paused):
            paused ? "creating paused" : "creating"
        case .uploading:
            "uploading"
        case .paused:
            "paused"
        case .completing(let cancelRequested):
            cancelRequested ? "completing cancelled" : "completing"
        case .aborting(let awaitingCreate):
            awaitingCreate ? "aborting for the Create" : "aborting"
        case .finished(let state):
            state.storedName
        case .reattaching(let paused):
            paused ? "reattaching paused" : "reattaching"
        case .reconciling(let paused):
            paused ? "reconciling paused" : "reconciling"
        case .confirming(let paused, let cancelRequested):
            cancelRequested ? "confirming cancelled" : paused ? "confirming paused" : "confirming"
        }
    }
}

/// Each action as "resolve key", "create", "slice 2.1" (part 2's attempt 1), "presign 2.1", "start task 2.1",
/// "resume task 2.1", "stop task 2.1", "remove part-2.1", "complete 1,2,3", "abort mpu-1", "persist <state>",
/// "persist part 2", "finish completed", "finish <S3Error case>", "list parts" or "head object".
func describe(_ actions: [MultipartUploadMachine.Action]) -> [String] {
    actions.map { action in
        switch action {
        case .resolveKey:
            "resolve key"
        case .createUpload:
            "create"
        case .slicePart(let tag, _):
            "slice \(tag.part).\(tag.attempt)"
        case .presignPart(let tag, _):
            "presign \(tag.part).\(tag.attempt)"
        case .startTask(let tag, _):
            "start task \(tag.part).\(tag.attempt)"
        case .resumeTask(let tag):
            "resume task \(tag.part).\(tag.attempt)"
        case .stopTask(let tag):
            "stop task \(tag.part).\(tag.attempt)"
        case .removeFile(let file):
            "remove \(file.lastPathComponent)"
        case .completeUpload(let request):
            "complete \(request.parts.map { String($0.number) }.joined(separator: ","))"
        case .abortUpload(let request):
            "abort \(request.uploadId)"
        case .persist(let record):
            "persist \(record.state.storedName)"
        case .persistPart(let part):
            "persist part \(part.number)"
        case .finish(.success):
            "finish completed"
        case .finish(.failure(let error)):
            "finish \(error.caseName)"
        case .listParts:
            "list parts"
        case .headObject:
            "head object"
        }
    }
}

/// The records `actions` asks to persist.
func records(_ actions: [MultipartUploadMachine.Action]) -> [TransferRecord] {
    actions.compactMap { action in
        guard case .persist(let record) = action else {
            return nil
        }
        return record
    }
}

/// The aborts `actions` ask for.
func aborts(_ actions: [MultipartUploadMachine.Action]) -> [MultipartUploadMachine.AbortRequest] {
    actions.compactMap { action in
        guard case .abortUpload(let request) = action else {
            return nil
        }
        return request
    }
}

/// The error `actions` finish the upload with; `nil` if they don't fail it.
func finishedError(_ actions: [MultipartUploadMachine.Action]) -> S3Error? {
    for case .finish(.failure(let error)) in actions {
        return error
    }
    return nil
}
