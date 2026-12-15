//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The bytes of an object that a download asks for, by offset from 0, as HTTP's `Range` header asks for them.
///
/// S3 sends only the bytes the object has. A range that runs past the object's end gets fewer. One that starts past
/// the object's last byte, as any range of an empty object does, fails with S3's 416 `InvalidRange`, as
/// `S3Error.service`. A range that starts below 0 fails the download with `S3Error.validation` before anything is sent.
@_spi(AmplifyExperimental)
public enum S3ByteRange: Sendable, Hashable {
    /// These bytes, both ends included: `.closed(0 ... 1_023)` is the first KiB, `Range: bytes=0-1023`.
    case closed(ClosedRange<Int64>)
    /// The bytes from this offset to the object's end, whatever its size: `.from(1_024)` is all but the first KiB,
    /// `Range: bytes=1024-`. `.from(0)` asks for the whole object as a range, so for an empty object it fails, where
    /// no range doesn't.
    case from(Int64)
}
