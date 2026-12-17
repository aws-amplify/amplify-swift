//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// What a coordinator is built with: the parts of a client's dependencies that transfers use.
struct CoordinatorEnvironment: Sendable {
    let transport: any TransferTransport
    let clock: any TransferClock
    let retryPolicy: RetryPolicy
    /// Builds a scope's transfer store, which opens nothing until its first call.
    let makeStore: @Sendable (TransferScope) -> any TransferStore
    /// A scope's staging directory, in the stores' base directory; nothing creates it until a file is staged.
    let stagingDirectory: @Sendable (TransferScope) -> StagingDirectory
    /// The process's main bundle; in an app extension, no session opens.
    let bundle: BundleFacts
    /// How a download's move reads and sets protection classes, on the coordinator's blocking-I/O queue.
    var fileProtection = DownloadDestination.ProtectionClasses.system
}

extension CoordinatorEnvironment {
    init(_ dependencies: ClientDependencies) {
        let baseDirectory = dependencies.baseDirectory
        let makeStore = dependencies.makeStore
        self.init(
            transport: dependencies.transport,
            clock: dependencies.clock,
            retryPolicy: RetryPolicy(random: dependencies.random),
            makeStore: { makeStore($0, baseDirectory ?? TransferStoreLocation.defaultBaseDirectory) },
            stagingDirectory: {
                StagingDirectory(scope: $0, baseDirectory: baseDirectory ?? TransferStoreLocation.defaultBaseDirectory)
            },
            bundle: dependencies.bundle,
            fileProtection: dependencies.fileProtection
        )
    }
}

/// The control a coordinator's handles send their commands and releases through. It holds only the inbox, so a handle
/// never keeps its coordinator alive: a queued command holds its handle, not the coordinator. Yielding never blocks, so
/// a handle may send under its lock.
struct CoordinatorControl: TransferControl {
    let inbox: AsyncStream<CoordinatorInput>.Continuation

    func send(_ command: TransferCommand, for id: TransferID, from handle: any AnyObject & Sendable) {
        inbox.yield(.command(id, command, sender: handle))
    }

    func handleReleased(_ id: TransferID) {
        inbox.yield(.handleReleased(id))
    }
}
