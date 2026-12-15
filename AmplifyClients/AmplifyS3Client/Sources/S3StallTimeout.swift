//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// How long an upload may make no progress before it fails with `S3Error.transfer`: the client's
/// `AmplifyS3ClientOptions.progressStallTimeout`, which an upload's `S3UploadFileOptions` or `S3UploadDataOptions` can
/// override. Downloads have none.
@_spi(AmplifyExperimental)
public enum S3StallTimeout: Sendable, Hashable {
    /// No stall timeout. It is `disabled`, not `none`, so that `.none` still means `nil` for an `S3StallTimeout?`.
    case disabled
    /// Fails an upload that makes no progress for this many seconds. It must be finite and greater than 0: the client's
    /// `init` throws `S3Error.validation` for its own, and an upload with one fails with that error.
    case seconds(TimeInterval)
}
