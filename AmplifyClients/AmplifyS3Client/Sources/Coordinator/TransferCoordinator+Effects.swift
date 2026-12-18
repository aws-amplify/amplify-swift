//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The effects: each runs in a task of its own, off the actor, and yields its one result into the inbox.
extension TransferCoordinator {
    /// Launches the effect `make` builds with the context of the client that submitted transfer `id`.
    func launch(for id: TransferID, _ make: (ServiceContext) -> TransferEffect) {
        guard let context = transfers[id]?.context else {
            return
        }
        launch(make(context))
    }

    /// Runs `effect` in a task of its own, tracked until its result is applied. A draining coordinator runs none: the
    /// transfer hears it was refused, as it would have from the effect.
    func launch(_ effect: TransferEffect) {
        lastEffectID += 1
        let id = EffectID(rawValue: lastEffectID)
        guard phase == .live else {
            abandon(effect)
            inbox.yield(.effect(EffectResult(id: id, outcome: effect.refused(with: Self.stoppedTransfers))))
            return
        }
        effects[id] = Task {
            await Self.perform(effect, id: id, on: self)
        }
    }

    /// Lets go of what a refused effect would have taken: the task it was to pause, or the file it was to read or move.
    private func abandon(_ effect: TransferEffect) {
        switch effect {
        case .pauseTask(_, let task):
            task?.cancel()
        case .readFile(_, let file), .moveFile(_, let file, _):
            blockingIO.remove(file)
        case .inspectFile, .resolveKey, .presign, .startTask, .multipart:
            // A refused part copy made no file.
            break
        }
    }

    /// Runs `effect` off the actor and yields its one result. Being static, it reaches the coordinator only through its
    /// nonisolated members and its async methods.
    private nonisolated static func perform(_ effect: TransferEffect, id: EffectID, on coordinator: TransferCoordinator) async {
        let outcome: EffectOutcome = switch effect {
        case .inspectFile(let transfer, let file):
            await inspect(file, of: transfer, on: coordinator.blockingIO)
        case .resolveKey(let transfer, let path, let context):
            await resolve(path, of: transfer, with: context)
        case .presign(let tag, let request, let context):
            await presign(request, for: tag, with: context)
        case .startTask(let tag, let request):
            await startTask(request, for: tag, on: coordinator)
        case .pauseTask(let tag, let task):
            await pause(task, for: tag)
        case .readFile(let tag, let file):
            await read(file, for: tag, on: coordinator.blockingIO)
        case .moveFile(let tag, let file, let destination):
            await move(file, to: destination, for: tag, on: coordinator.blockingIO)
        case .multipart(let effect):
            await perform(effect, on: coordinator)
        }
        coordinator.inbox.yield(.effect(EffectResult(id: id, outcome: outcome)))
    }

    private nonisolated static func inspect(_ file: URL, of transfer: TransferID, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileInspected(transfer, blockingIO.inspect(file))
        } catch {
            return .inspectFailed(transfer, error)
        }
    }

    /// Resolves `path` as the request APIs do: the identity ID provider, user code, runs here and never in `apply`.
    private nonisolated static func resolve(_ path: S3Path, of transfer: TransferID, with context: ServiceContext) async -> EffectOutcome {
        do {
            var paths = context.pathResolver()
            return try await .resolved(transfer, key: paths.key(for: path))
        } catch {
            return .resolveFailed(transfer, error)
        }
    }

    private nonisolated static func presign(_ request: PresignRequest, for tag: TaskTag, with context: ServiceContext) async -> EffectOutcome {
        do {
            let url = try await ClientCore.perform("presign the transfer request") {
                try await context.presigner.url(
                    request.method,
                    key: request.key,
                    in: request.target,
                    seconds: presignedURLLifetime,
                    accelerate: request.accelerate,
                    responseContentEncoding: request.responseContentEncoding,
                    metadata: request.metadata
                )
            }
            return .presigned(tag, url)
        } catch {
            return .presignFailed(tag, error)
        }
    }

    private nonisolated static func startTask(_ request: TransportRequest, for tag: TaskTag, on coordinator: TransferCoordinator) async -> EffectOutcome {
        do {
            let session = try await coordinator.ensureSession()
            return try await .taskCreated(tag, session.makeTask(for: request, tag: tag))
        } catch {
            return .taskFailed(tag, error)
        }
    }

    /// Cancels `task` for its resume data, then reads the `ETag` its response had, if one came.
    private nonisolated static func pause(_ task: (any TransferTask)?, for tag: TaskTag) async -> EffectOutcome {
        let resumeData = await task?.cancelProducingResumeData()
        return .taskPaused(tag, resumeData: resumeData, eTag: task?.responseETag)
    }

    private nonisolated static func read(_ file: URL, for tag: TaskTag, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileRead(tag, blockingIO.readAndRemove(file))
        } catch {
            return .readFailed(tag, error)
        }
    }

    private nonisolated static func move(_ file: URL, to destination: URL, for tag: TaskTag, on blockingIO: BlockingIO) async -> EffectOutcome {
        do {
            return try await .fileMoved(tag, size: blockingIO.moveOrRemove(file, to: destination, for: tag.transfer))
        } catch {
            return .moveFailed(tag, error)
        }
    }
}
