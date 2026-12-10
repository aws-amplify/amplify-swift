//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The path of an object in a bucket. Not `Equatable`: it can hold a closure.
@_spi(AmplifyExperimental)
public struct S3Path: Sendable {
    enum Source: Sendable {
        case string(String)
        case identityID(@Sendable (String) -> String)
    }

    let source: Source

    /// A literal object key, used as given.
    public static func fromString(_ path: String) -> S3Path {
        S3Path(source: .string(path))
    }

    /// A key built from the current identity ID, which `identityIdProvider` returns.
    public static func fromIdentityID(_ resolver: @escaping @Sendable (String) -> String) -> S3Path {
        S3Path(source: .identityID(resolver))
    }
}
