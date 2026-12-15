//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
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
/// resolver answers. An identity with an empty access key ID or secret access key counts as a failure, since the SDK's
/// signer refuses it. The resolver runs in the calling task, since the client signs directory buckets with SigV4 too; a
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
        guard let recorder else {
            return identity
        }
        // The signer refuses an empty key before anything is sent, so the call fails as the credentials' fault.
        if let failure = Self.emptyKeyFailure(identity) {
            recorder.recordFailure(failure)
        } else {
            recorder.recordSuccess()
        }
        try Task.checkCancellation()
        return identity
    }

    /// A `CredentialsError` naming the identity's empty key, if its access key ID or secret access key is empty.
    private static func emptyKeyFailure(_ identity: AWSCredentialIdentity) -> CredentialsError? {
        let key: String
        if identity.accessKey.isEmpty {
            key = "access key ID"
        } else if identity.secret.isEmpty {
            key = "secret access key"
        } else {
            return nil
        }
        return .notConfigured(
            "The credentials provider returned an empty \(key).",
            "Check the credentials provider passed to AmplifyS3Client, or the resolver set in configureClient; it "
                + "must return an access key ID and a secret access key."
        )
    }
}
