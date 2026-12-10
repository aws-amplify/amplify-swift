//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// A transfer that `listTransfers` found, with a handle onto it.
@_spi(AmplifyExperimental)
public struct S3Transfer: Sendable {
    /// The transfer's direction, with its handle.
    public enum Kind: Sendable {
        case upload(S3Operation<S3UploadResult>)
        case download(S3Operation<S3DownloadResult>)
    }

    public let kind: Kind
    /// The resolved object key.
    public let path: String
    public let bucket: S3BucketInfo
    /// The local file; `nil` for `uploadData`.
    public let localURL: URL?
    public let createdAt: Date

    /// The handle's `transferId`.
    public var transferId: String {
        switch kind {
        case .upload(let operation):
            return operation.transferId
        case .download(let operation):
            return operation.transferId
        }
    }

    init(kind: Kind, path: String, bucket: S3BucketInfo, localURL: URL?, createdAt: Date) {
        self.kind = kind
        self.path = path
        self.bucket = bucket
        self.localURL = localURL
        self.createdAt = createdAt
    }
}
