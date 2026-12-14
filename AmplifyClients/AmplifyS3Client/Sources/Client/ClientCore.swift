//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The state behind one `AmplifyS3Client`.
final class ClientCore: Sendable {
    let context: ServiceContext
    let lifecycle: ClientLifecycle

    init(context: ServiceContext, lifecycle: ClientLifecycle) {
        self.context = context
        self.lifecycle = lifecycle
    }

    /// The first step of every request API, before it checks anything else.
    ///
    /// - Throws: `ClientLifecycle.closedClient` once the client is closed. A call that got past it runs to its end.
    func checkOpen() throws {
        try lifecycle.checkOpen()
    }

    /// Runs `body` with `scope`'s coordinator, leasing it on this client's first use of the scope; `nil` once the
    /// client is closed. See `ClientLifecycle.withCoordinator`. The transfer APIs submit through it.
    func withCoordinator<Value>(for scope: TransferScope, _ body: (TransferCoordinator) -> Value) -> Value? {
        lifecycle.withCoordinator(for: scope, body)
    }

    /// A lease of `scope`'s coordinator for one call, which releases it when it returns; `nil` once the client is
    /// closed. See `ClientLifecycle.leaseForCall`. `listTransfers` holds one while it waits.
    func leaseForCall(_ scope: TransferScope) -> CoordinatorLease? {
        lifecycle.leaseForCall(scope)
    }

    /// Submits transfer `id`, which `machine` drives, to `target`'s coordinator, and returns its operation at once;
    /// `nil`, with nothing submitted, once the client is closed. The transfer runs with this client's credentials, also
    /// after `close()`; its records are written only if it `isPersisted`.
    func submit<Value: TransferResultValue>(
        _ machine: any TransferMachine,
        id: TransferID,
        to target: BucketTarget,
        isPersisted: Bool
    ) -> S3Operation<Value>? {
        withCoordinator(for: TransferScope(bucket: target.bucketName, region: target.region)) { coordinator in
            let handle = TransferHandle<Value>(id: id, initial: machine.progress, control: coordinator.control)
            let operation = S3Operation(handle: handle)
            let request = TransferRequest(
                id: id,
                machine: machine,
                handle: handle,
                operation: operation,
                context: context,
                isPersisted: isPersisted
            )
            coordinator.inbox.yield(.submit(request))
            return operation
        }
    }
}

/// What one client's operations and transfers work with: its settings, SDK clients and identity ID provider.
final class ServiceContext: Sendable {
    let settings: ClientSettings
    let clients: ServiceClientCache
    let identityIdProvider: AmplifyS3ClientIdentityIdProvider?
    private let closed = ClosedFlag()

    init(settings: ClientSettings, clients: ServiceClientCache, identityIdProvider: AmplifyS3ClientIdentityIdProvider?) {
        self.settings = settings
        self.clients = clients
        self.identityIdProvider = identityIdProvider
    }

    /// Whether its client was closed or released. A transfer found in the store never takes such a context; one the
    /// client started keeps it (D16).
    var isClosed: Bool {
        closed.isSet
    }

    /// Marks it closed, for good; `ClientLifecycle.close()` does, under its lock, and so does the lifecycle's `deinit`.
    func markClosed() {
        closed.set()
    }
}

/// A flag that is set once and stays set.
///
/// - Note: `@unchecked Sendable`: `value` is only touched while holding `lock`.
private final class ClosedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
