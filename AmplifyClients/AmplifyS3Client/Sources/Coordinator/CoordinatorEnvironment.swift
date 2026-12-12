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
}

extension CoordinatorEnvironment {
    init(_ dependencies: ClientDependencies) {
        let baseDirectory = dependencies.baseDirectory
        let makeStore = dependencies.makeStore
        self.init(
            transport: dependencies.transport,
            clock: dependencies.clock,
            retryPolicy: RetryPolicy(random: dependencies.random),
            makeStore: { makeStore($0, baseDirectory ?? TransferStoreLocation.defaultBaseDirectory) }
        )
    }
}

/// The control a coordinator's handles send their commands and releases through. It holds only the inbox, so a handle
/// never keeps its coordinator alive, and yielding never blocks, so a handle may send under its lock.
struct CoordinatorControl: TransferControl {
    let inbox: AsyncStream<CoordinatorInput>.Continuation

    func send(_ command: TransferCommand, for id: TransferID) {
        inbox.yield(.command(id, command))
    }

    func handleReleased(_ id: TransferID) {
        inbox.yield(.handleReleased(id))
    }
}
