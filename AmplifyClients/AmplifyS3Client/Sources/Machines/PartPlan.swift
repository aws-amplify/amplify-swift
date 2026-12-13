//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// How a multipart upload splits an object into parts: V2's sizing, from the configured part size.
///
/// - The part size starts at the configured one, kept within S3's 5 MiB to 5 GiB, and doubles while the object would
///   need 10,000 parts or more, up to 5 GiB. So only 5 GiB parts ever number exactly 10,000, the most S3 takes.
/// - Every part but the last has the part size, and the last has the rest. An empty object is one empty part.
/// - Sizes are `Int64` (D12), and no step overflows, whatever the size.
struct PartPlan: Sendable, Equatable {
    /// The smallest part S3 takes, but for the last one: 5 MiB.
    static let minimumPartSize = ClientSettings.minimumPartSize
    /// The largest part S3 takes: 5 GiB.
    static let maximumPartSize = ClientSettings.maximumPartSize
    /// The most parts S3 takes in one upload, numbered from 1.
    static let maximumPartCount = 10_000

    /// The object's size, in bytes.
    let size: Int64
    /// The size of every part but the last, in bytes.
    let partSize: Int64
    /// From 1 to `maximumPartCount`.
    let count: Int

    /// The plan for an object of `size` bytes, from `configuredPartSize`, or `nil` for a negative size or one that
    /// 10,000 parts of 5 GiB can't hold.
    init?(size: Int64, configuredPartSize: Int64) {
        guard size >= 0 else {
            return nil
        }
        let limit = Int64(Self.maximumPartCount)
        var partSize = min(max(configuredPartSize, Self.minimumPartSize), Self.maximumPartSize)
        while Self.count(of: size, partSize: partSize) >= limit, partSize < Self.maximumPartSize {
            partSize = min(partSize * 2, Self.maximumPartSize)
        }
        let count = Self.count(of: size, partSize: partSize)
        guard count <= limit else {
            return nil
        }
        self.size = size
        self.partSize = partSize
        self.count = Int(count)
    }

    /// Where part `number` starts in the object, and its length; `nil` for a number outside 1 through `count`.
    func bytes(ofPart number: Int) -> (offset: Int64, length: Int64)? {
        guard number >= 1, number <= count else {
            return nil
        }
        let offset = Int64(number - 1) * partSize
        return (offset, min(partSize, size - offset))
    }

    /// The parts `size` bytes need at `partSize` bytes each, in `Int64`, so a count past 32 bits can't trap.
    private static func count(of size: Int64, partSize: Int64) -> Int64 {
        size == 0 ? 1 : (size - 1) / partSize + 1
    }
}
