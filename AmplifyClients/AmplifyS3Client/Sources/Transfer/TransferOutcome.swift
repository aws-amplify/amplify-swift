//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A transfer's result, whatever its kind.
enum TransferValue: Sendable {
    case upload(S3UploadResult)
    case download(S3DownloadResult)
    case downloadData(S3DownloadDataResult)
}

/// What a transfer ends with.
typealias TransferOutcome = Result<TransferValue, S3Error>

/// A transfer's handle as the coordinator drives it, whatever its result type. The coordinator holds it weakly.
protocol TransferHandleRef: AnyObject, Sendable {
    var id: TransferID { get }

    func update(_ snapshot: S3TransferProgress)

    /// Stores `outcome` as the transfer's result unless one is stored; see `TransferHandle.finish`.
    @discardableResult
    func deliver(_ outcome: TransferOutcome, final: S3TransferProgress) -> Bool
}

/// A result type a `TransferHandle` can hold.
protocol TransferResultValue: Sendable {
    /// The result `value` holds, or `nil` if it is another kind's.
    init?(_ value: TransferValue)
}

extension TransferHandle: TransferHandleRef where Value: TransferResultValue {
    @discardableResult
    func deliver(_ outcome: TransferOutcome, final: S3TransferProgress) -> Bool {
        finish(outcome.flatMap { Value($0).map { .success($0) } ?? .failure(.mismatchedResult) }, final: final)
    }
}

extension S3UploadResult: TransferResultValue {
    init?(_ value: TransferValue) {
        guard case .upload(let result) = value else {
            return nil
        }
        self = result
    }
}

extension S3DownloadResult: TransferResultValue {
    init?(_ value: TransferValue) {
        guard case .download(let result) = value else {
            return nil
        }
        self = result
    }
}

extension S3DownloadDataResult: TransferResultValue {
    init?(_ value: TransferValue) {
        guard case .downloadData(let result) = value else {
            return nil
        }
        self = result
    }
}

private extension S3Error {
    static let mismatchedResult = S3Error.unknown(
        "The transfer ended with another kind of result than its operation's.",
        "This is a bug in AmplifyS3Client: report it, then start the transfer again."
    )
}
