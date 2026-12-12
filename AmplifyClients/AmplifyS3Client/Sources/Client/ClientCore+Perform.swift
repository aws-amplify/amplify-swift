//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

extension ClientCore {
    /// Runs one SDK call for an API, mapping what it throws to `S3Error`.
    ///
    /// - A task cancelled before the call starts, or by the time the client's credentials provider answers, throws
    ///   `CancellationError` before that attempt is sent; a later cancel is not seen until the call ends.
    /// - The SDK does not stop a request it has sent, so a call that succeeds after the task is cancelled returns its
    ///   result. One that fails after the cancellation, such as a retry cut short, throws `CancellationError`.
    /// - A failure of the credentials provider's last call is `.credentials`, with the provider's error underneath.
    /// - The provider resolves in the calling task, since the client signs directory buckets with SigV4 too; a
    ///   `configureClient` that turns S3 Express session auth back on loses that.
    ///
    /// - Parameter action: A fixed phrase that reads after "could not", such as "get the object's properties". It is
    ///   logged and shown in descriptions, so it never holds a key, path or identity ID.
    func perform<Output>(_ action: String, _ call: () async throws -> Output) async throws -> Output {
        try await Self.perform(action, call)
    }

    /// `perform(_:_:)` for a call made with no client to hand: a transfer's effects, which can outlive their client.
    static func perform<Output>(_ action: String, _ call: () async throws -> Output) async throws -> Output {
        try Task.checkCancellation()
        let recorder = CredentialsProviderRecorder()
        do {
            return try await CredentialsProviderRecorder.$current.withValue(recorder) {
                try await call()
            }
        } catch {
            if Task.isCancelled {
                Self.log("Could not \(action): cancelled, after \(Self.describe(error)).")
                throw CancellationError()
            }
            let mapped = recorder.lastFailure.map(S3ErrorMapper.credentials) ?? S3ErrorMapper.map(error, action: action)
            Self.log("Could not \(action): \(Self.describe(mapped)).")
            throw mapped
        }
    }

    /// The case and S3's response details, for logs; never a key or an identity ID.
    private static func describe(_ error: Error) -> String {
        guard let s3Error = error as? S3Error else {
            return String(describing: type(of: error))
        }
        guard let details = s3Error.responseDetails else {
            return s3Error.caseName
        }
        return "\(s3Error.caseName), HTTP \(details.statusCode) \(details.errorCode ?? "-"), request \(details.requestId ?? "-")"
    }

    private static func log(_ message: String) {
        AmplifyLogging.logger(for: "AmplifyS3Client").debug(message)
    }
}

extension S3Error {
    /// The case's name, for logs.
    var caseName: String {
        switch self {
        case .accessDenied: "accessDenied"
        case .credentials: "credentials"
        case .notFound: "notFound"
        case .service: "service"
        case .validation: "validation"
        case .localFile: "localFile"
        case .transfer: "transfer"
        case .cancelled: "cancelled"
        case .configuration: "configuration"
        case .unknown: "unknown"
        }
    }
}
