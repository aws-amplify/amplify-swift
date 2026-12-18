//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation

/// A `handleBackgroundEvents` call through the internal entry, in a task of its own, by default as on a platform whose
/// transfers run on a background session. A test reads its result without awaiting it, so a call that never returns
/// fails the test instead of hanging it, and its task isn't escalated. A call the test lets go of is cancelled.
final class BackgroundEventsCall: Sendable {
    private let returned: Locked<S3BackgroundEventsResult?>
    private let task: Task<Void, Never>

    /// A call of `identifier`, whose scope `lookup` finds, by default the store lookup the public API uses, in a task
    /// of `priority`.
    init(
        identifier: String,
        with dependencies: ClientDependencies,
        usesBackgroundSession: Bool = true,
        priority: TaskPriority? = nil,
        lookup: @escaping @Sendable (String, ClientDependencies) async -> TransferScope? = TransferStoreLookup.backgroundEventsScope
    ) {
        let returned = Locked<S3BackgroundEventsResult?>(nil)
        self.returned = returned
        self.task = Task(priority: priority) {
            let result = await AmplifyS3Client.handleBackgroundEvents(
                identifier: identifier,
                dependencies: dependencies,
                lookup: lookup,
                usesBackgroundSession: usesBackgroundSession
            )
            returned.update { $0 = result }
        }
    }

    /// A call of `scope`'s session, with a lookup that knows `scopes`, as the store lookup finds a bucket by the hash
    /// its identifier carries.
    convenience init(
        of scope: TransferScope = .test,
        with dependencies: ClientDependencies,
        knowing scopes: [TransferScope] = [.test],
        priority: TaskPriority? = nil
    ) {
        self.init(identifier: scope.sessionIdentifier, with: dependencies, priority: priority) { identifier, _ in
            scopes.first { $0.sessionIdentifier == identifier }
        }
    }

    /// Cancels the call if it still runs: a test that stopped early leaves no call waiting for the rest of the run.
    deinit {
        task.cancel()
    }

    /// What it returned; `nil` while it runs.
    var result: S3BackgroundEventsResult? {
        returned.value
    }

    /// Cancels the task the call runs in.
    func cancel() {
        task.cancel()
    }

    /// What it returns, once it does, within 10 s; `nil` if it doesn't by then.
    func value() async -> S3BackgroundEventsResult? {
        _ = await waitUntil { returned.value != nil }
        return returned.value
    }
}

extension CoordinatorRegistry {
    /// `scope`'s coordinator once `count` calls wait for the end of its session's background events, within 10 s; `nil`
    /// if that doesn't happen by then.
    func coordinator(of scope: TransferScope = .test, onceWaiting count: Int) async -> TransferCoordinator? {
        let waiting = await waitFor {
            await self.state(of: scope)?.coordinator.backgroundEventsWaiterCount == count
        }
        return waiting ? state(of: scope)?.coordinator : nil
    }
}

extension FakeTransport {
    /// Reports `event` from `scope`'s newest session, as its delegate would.
    func emit(_ event: SessionEvent, from scope: TransferScope) {
        sessions.last { $0.identifier == scope.sessionIdentifier }?.emit(event)
    }
}

/// A manual clock that records the priority of each task that sleeps on it.
final class PriorityRecordingClock: TransferClock, Sendable {
    let manual = ManualTransferClock()
    private let recorded = Locked<[TaskPriority]>([])

    func now() -> UInt64 {
        manual.now()
    }

    func continuousNow() -> UInt64 {
        manual.continuousNow()
    }

    func date() -> Date {
        manual.date()
    }

    func sleep(until deadline: UInt64) async throws {
        recorded.update { $0.append(Task.currentPriority) }
        try await manual.sleep(until: deadline)
    }

    /// The priorities of the tasks that slept, in the order they slept.
    var priorities: [TaskPriority] {
        recorded.value
    }
}
