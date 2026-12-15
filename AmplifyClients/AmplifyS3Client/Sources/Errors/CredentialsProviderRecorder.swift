//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
import Smithy
import SmithyIdentity

/// Whether the credentials resolver's last call failed, during one API call in `ClientCore.perform`.
///
/// - Note: `@unchecked Sendable`: `failure` is only touched while holding `lock`.
final class CredentialsProviderRecorder: @unchecked Sendable {
    /// The recorder of the API call running in this task, if any.
    @TaskLocal static var current: CredentialsProviderRecorder?

    private let lock = NSLock()
    private var failure: Error?

    /// What the resolver threw in its last call; `nil` if that call succeeded or none was made.
    var lastFailure: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    func recordSuccess() {
        lock.lock()
        failure = nil
        lock.unlock()
    }

    func recordFailure(_ error: Error) {
        lock.lock()
        failure = error
        lock.unlock()
    }
}

/// The SDK configuration's credentials resolver, whichever it ends with: the one built from the app's credentials
/// provider, or one that `configureClient` set. It passes the identity properties through, and returns the identity
/// and throws the resolver's errors unchanged, so the public `s3Client` sees them as they are, and the SDK classifies
/// them for retry as it would unwrapped (it retries a lost connection, a timeout and a TLS failure).
///
/// Inside `ClientCore.perform` it also records each call's outcome, and stops a task that is cancelled by the time the
/// resolver answers. The resolver runs in the calling task, since the client signs directory buckets with SigV4 too; a
/// `configureClient` that turns S3 Express session auth back on loses that.
struct RecordingCredentialIdentityResolver: AWSCredentialIdentityResolver {
    let resolver: any AWSCredentialIdentityResolver

    // The protocol's requirement itself: its extension's default resolves through CRT, which would call back here.
    func getIdentity(identityProperties: Attributes?) async throws -> AWSCredentialIdentity {
        let recorder = CredentialsProviderRecorder.current
        let identity: AWSCredentialIdentity
        do {
            identity = try await resolver.getIdentity(identityProperties: identityProperties)
        } catch {
            recorder?.recordFailure(error)
            throw error
        }
        recorder?.recordSuccess()
        if recorder != nil {
            try Task.checkCancellation()
        }
        return identity
    }
}
