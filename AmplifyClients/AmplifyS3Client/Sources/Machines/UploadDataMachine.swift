//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// `uploadData`'s upload of in-memory bytes, as a pure and total `TransferMachine`: it resolves the key, stages the
/// bytes to a file the client owns, then uploads that file to that key as `uploadFile` does.
///
/// - The key is resolved first, as V2 resolves it, so the identity ID provider is asked once, before any byte is
///   written, and a key that is not valid writes nothing. The bytes are then written, on the coordinator's blocking-I/O
///   queue, a step at a time, to `<transferID>.data` in the scope's staging directory. Then an `UploadMachine` of that
///   file, of kind `.uploadData`, gets every event: it checks the file and routes it by its size and server-side
///   encryption to one PUT or a multipart upload, and its records name the staged file as their source, so a relaunch
///   can go on from it.
/// - Its progress counts out of the bytes' count from the start, before the file is written.
/// - A pause or a resume while the key resolves or the bytes are written carries over to the upload. A cancel ends it
///   at once, and the write stops before its next step. A key that can't be resolved ends it before the write, and a
///   write that fails ends it with `S3Error.localFile`.
/// - Nothing is saved before the staged file is inspected, as for `uploadFile`, and the bytes are held until the key is
///   known. The coordinator deletes the staged file once it has delivered the result (`ownedFile`); a paused upload
///   keeps it, and so does one whose terminal record a drain dropped.
struct UploadDataMachine: TransferMachine {
    enum Phase: Equatable {
        /// Not submitted yet.
        case idle
        /// Waiting for the key; `paused` once paused meanwhile.
        case resolving(paused: Bool)
        /// Waiting for the bytes to be written; `paused` once paused meanwhile.
        case staging(paused: Bool)
        /// Handed to `upload`, which gets every event from then on.
        case uploading
        /// Ended before the upload of the staged file began.
        case finished(S3TransferState)
    }

    let id: TransferID
    let path: S3Path
    /// The bytes' count: the upload's total.
    let size: Int64
    let request: UploadMachine.Request
    let multipartUploadThreshold: Int64
    let multipartUploadPartSize: Int64
    let watchdog: StallWatchdog?
    var phase = Phase.idle
    /// The bytes, until the key is known and the write takes them.
    var data: Data?
    /// The key, once resolved: the upload of the staged file sends to it.
    var key: String?
    /// The upload of the staged file, once it is written.
    var upload: UploadMachine?

    init(
        id: TransferID = .new(),
        path: S3Path,
        data: Data,
        request: UploadMachine.Request,
        multipartUploadThreshold: Int64,
        multipartUploadPartSize: Int64,
        watchdog: StallWatchdog? = nil
    ) {
        self.id = id
        self.path = path
        self.size = Int64(data.count)
        self.data = data
        self.request = request
        self.multipartUploadThreshold = multipartUploadThreshold
        self.multipartUploadPartSize = multipartUploadPartSize
        self.watchdog = watchdog
    }

    /// The upload's, out of the bytes' count until the upload has checked the file, which holds as many.
    var progress: S3TransferProgress {
        guard let upload else {
            return S3TransferProgress(transferredBytes: 0, totalBytes: size, state: state)
        }
        let progress = upload.progress
        return S3TransferProgress(
            transferredBytes: progress.transferredBytes,
            totalBytes: progress.totalBytes ?? size,
            state: progress.state
        )
    }

    var deadline: UInt64? {
        upload?.deadline
    }

    var retryDeadline: UInt64? {
        upload?.retryDeadline
    }

    var partSlots: Int {
        upload?.partSlots ?? 0
    }

    var wantsPartSlot: Bool {
        upload?.wantsPartSlot ?? false
    }

    func wantsCopy(for tag: TaskTag) -> Bool {
        upload?.wantsCopy(for: tag) ?? false
    }

    func awaitsStop(of tag: TaskTag) -> Bool {
        upload?.awaitsStop(of: tag) ?? false
    }

    /// While the bytes are written, paused or not.
    var wantsStaging: Bool {
        if case .staging = phase {
            return true
        }
        return false
    }

    /// The staged file, once written.
    var ownedFile: URL? {
        upload?.ownedFile
    }

    private var state: S3TransferState {
        switch phase {
        case .resolving(paused: true), .staging(paused: true):
            .paused
        case .finished(let state):
            state
        case .idle, .resolving, .staging, .uploading:
            // No bytes move: the key resolves, or they are being written.
            .waiting
        }
    }

    mutating func transition(_ event: TransferEvent, context: TransferMachineContext) -> [TransferAction] {
        if phase == .uploading {
            // In place, so the upload isn't copied for each event.
            return upload?.transition(event, context: context) ?? []
        }
        if case .finished = phase {
            return []
        }
        switch event {
        case .start:
            return start()
        case .command(let command):
            return apply(command)
        case .resolved(let key):
            return resolved(key)
        case .resolveFailed(let error):
            return resolveFailed(error)
        case .dataStaged(let file):
            return staged(file, context: context)
        case .stageFailed(let error):
            return stageFailed(error)
        case .fileInspected, .inspectFailed, .presigned, .presignFailed, .taskCreated, .taskFailed, .progress, .completed,
             .taskPaused, .fileRead, .readFailed, .fileMoved, .moveFailed, .created, .createFailed, .slotGranted,
             .partSliced, .sliceFailed, .uploadCompleted, .completeFailed, .objectHeaded, .headFailed, .due, .linked,
             .partsListed, .listPartsFailed, .fail:
            // Only the upload of the staged file has these; one loaded from the store is that upload's alone.
            return []
        }
    }

    /// `S3Error.localFile` for what the write of the bytes threw, with the error underneath and a text that names no
    /// path; an `S3Error` passes through.
    static func stagingFailure(_ error: Error) -> S3Error {
        if let error = error as? S3Error {
            return error
        }
        return .localFile(
            "The data to upload could not be written to the transfer's staging directory.",
            UploadSource.stagingSuggestion(for: error),
            error
        )
    }
}

extension TransferKind {
    /// The fixed phrase an upload's error texts and logs use after "could not": `uploadData`'s names the data, which
    /// the app never had as a file.
    var uploadAction: String {
        self == .uploadData ? "upload the data" : UploadMachine.action
    }
}

private extension UploadDataMachine {
    mutating func start() -> [TransferAction] {
        guard phase == .idle else {
            return []
        }
        phase = .resolving(paused: false)
        return [.resolveKey(path)]
    }

    mutating func apply(_ command: TransferCommand) -> [TransferAction] {
        switch (command, phase) {
        case (.pause, .resolving):
            phase = .resolving(paused: true)
            return []
        case (.resume, .resolving):
            phase = .resolving(paused: false)
            return []
        case (.pause, .staging):
            phase = .staging(paused: true)
            return []
        case (.resume, .staging):
            phase = .staging(paused: false)
            return []
        case (.cancel, _):
            // The write stops before its next step and deletes its file; one whose last step ran comes back to a
            // finished transfer, which the coordinator deletes.
            return finish(.failure(UploadMachine.cancelled))
        case (.pause, _), (.resume, _):
            return []
        }
    }

    /// Writes the bytes once the key is known, paused if the upload was.
    mutating func resolved(_ key: String) -> [TransferAction] {
        guard case .resolving(let paused) = phase, let data else {
            return []
        }
        self.key = key
        phase = .staging(paused: paused)
        // The write holds the bytes from here; the machine lasts as long as the upload.
        self.data = nil
        return [.stageData(data)]
    }

    /// Ends the upload before anything is written, so with no record to save first (T3).
    mutating func resolveFailed(_ error: Error) -> [TransferAction] {
        guard case .resolving = phase else {
            return []
        }
        return finish(.failure(UploadMachine.map(error, of: .uploadData)))
    }

    /// Hands the upload to an `UploadMachine` of the staged file, which starts as `uploadFile`'s does, with its checks,
    /// and is paused if the upload was.
    mutating func staged(_ file: URL, context: TransferMachineContext) -> [TransferAction] {
        guard case .staging(let paused) = phase, let key else {
            return []
        }
        var upload = UploadMachine(
            id: id,
            // The resolved key, so the provider isn't asked again: its resolve only checks the string.
            path: .fromString(key),
            local: file,
            request: request,
            kind: .uploadData,
            multipartUploadThreshold: multipartUploadThreshold,
            multipartUploadPartSize: multipartUploadPartSize,
            watchdog: watchdog
        )
        var actions = upload.transition(.start, context: context)
        if paused {
            actions += upload.transition(.command(.pause), context: context)
        }
        self.upload = upload
        phase = .uploading
        return actions
    }

    mutating func stageFailed(_ error: Error) -> [TransferAction] {
        guard case .staging = phase else {
            return []
        }
        return finish(.failure(Self.stagingFailure(error)))
    }

    /// Ends the upload before its staged file's upload began, so with no record to save first (T3), and drops the bytes
    /// if the write hadn't taken them.
    mutating func finish(_ outcome: TransferOutcome) -> [TransferAction] {
        data = nil
        phase = switch outcome {
        case .success: .finished(.completed)
        case .failure(.cancelled): .finished(.cancelled)
        case .failure: .finished(.failed)
        }
        return [.finish(outcome)]
    }
}
