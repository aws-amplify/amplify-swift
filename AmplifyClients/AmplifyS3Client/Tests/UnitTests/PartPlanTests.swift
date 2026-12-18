//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

/// Part sizing: V2's `StorageUploadPartSizeTests`, `StorageUploadPartTests` and `BytesTests` ported, but for the two
/// that pin V2's object size limits and for `testStorageUploadPartsComputedProperties`, which counts an upload's bytes
/// and parts and is in `MultipartUploadMachineTests`; then the limits S3 has.
final class PartPlanTests: XCTestCase {
    private let mebibyte: Int64 = 1_024 * 1_024
    private let gibibyte: Int64 = 1_024 * 1_024 * 1_024

    // MARK: - Ported from V2

    /// The part size is kept from 5 MiB to 5 GiB: the client refuses a configured size outside, and the sizing keeps
    /// any inside as it is.
    ///
    /// - Given: the default options, and part sizes 5 bytes inside and outside each bound, and at each bound
    /// - When:
    ///    - each is validated as a client's `multipartUploadPartSize`, and sizes a 1-byte file
    /// - Then:
    ///    - the default is 5 MiB; 5 bytes under 5 MiB and over 5 GiB are refused with `.validation`, and the sizing
    ///      raises or lowers them to the bound; the rest are accepted, and kept as they are
    ///
    func testThePartSizeIsFrom5MiBTo5GiB() throws {
        let minimum = PartPlan.minimumPartSize
        let maximum = PartPlan.maximumPartSize
        XCTAssertEqual(AmplifyS3ClientOptions().multipartUploadPartSize, minimum)

        for (size, bound) in [(minimum - 5, minimum), (maximum + 5, maximum)] {
            XCTAssertThrowsError(try settings(partSize: size), "\(size)") { error in
                assertS3Error(error, ExpectedS3Error(
                    caseName: "validation",
                    description: "multipartUploadPartSize is \(size) bytes; it must be from 5 MiB to 5 GiB.",
                    suggestion: "Pass a part size from 5242880 to 5368709120 bytes; the default is 5 MiB."
                ))
            }
            XCTAssertEqual(PartPlan(size: 1, configuredPartSize: size)?.partSize, bound, "\(size)")
        }
        for size in [minimum + 5, maximum - 5, minimum, maximum] {
            XCTAssertEqual(try settings(partSize: size).multipartUploadPartSize, size)
            XCTAssertEqual(PartPlan(size: 1, configuredPartSize: size)?.partSize, size, "\(size)")
        }
    }

    /// A file smaller than the part size is one part, of the configured size.
    ///
    /// - Given: a file of 2.5 MiB, half the 5 MiB part size
    /// - When:
    ///    - it is sized
    /// - Then:
    ///    - the part size is 5 MiB, and its one part has every byte
    ///
    func testASmallFileIsOnePart() throws {
        let plan = try XCTUnwrap(PartPlan(size: 5 * mebibyte / 2, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 5 * mebibyte)
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan.bytes(ofPart: 1)?.offset, 0)
        XCTAssertEqual(plan.bytes(ofPart: 1)?.length, 2_621_440)
    }

    /// A file that would need 10,000 parts or more doubles the part size until it needs fewer.
    ///
    /// - Given: a file of 5 MiB × 10,000 × 10, 488.28 GiB
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - the part size doubles to 80 MiB, for 6,250 full parts
    ///
    func testALargeFileDoublesThePartSize() throws {
        let plan = try XCTUnwrap(PartPlan(size: 5 * mebibyte * 10_000 * 10, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 80 * mebibyte)
        XCTAssertEqual(plan.count, 6_250)
        XCTAssertEqual(plan.bytes(ofPart: 6_250)?.length, 80 * mebibyte)
    }

    /// A file that fits in fewer than 10,000 parts keeps the configured part size, as with V2's "super crazy big file",
    /// which is the 5 TiB object's part size at 10,000 parts.
    ///
    /// - Given: a file of 5 TiB / 10,000 bytes, 549,755,813
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - it has 105 parts of 5 MiB, the last of 4,496,293 bytes
    ///
    func testAFileUnder10000PartsKeepsThePartSize() throws {
        let plan = try XCTUnwrap(PartPlan(size: 5 * 1_024 * gibibyte / 10_000, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 5 * mebibyte)
        XCTAssertEqual(plan.count, 105)
        XCTAssertEqual(plan.bytes(ofPart: 105)?.length, 4_496_293)
    }

    /// A 50 GiB file, which needs 10,240 parts of 5 MiB, has parts of 10 MiB.
    ///
    /// - Given: a file of 50 GiB
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - it has 5,120 parts of 10 MiB
    ///
    func testA50GiBFileHas10MiBParts() throws {
        let plan = try XCTUnwrap(PartPlan(size: 50 * gibibyte, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 10 * mebibyte)
        XCTAssertEqual(plan.count, 5_120)
    }

    /// Every part but the last has the part size, one after the other, and the last has the rest.
    ///
    /// - Given: a file of 20 parts of 5 MiB and 512 bytes
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - it has 21 parts: the first 20 of 5 MiB, each where the one before it ends, and the 21st of 512 bytes; there
    ///      is no part 0 or 22
    ///
    func testEveryPartButTheLastHasThePartSize() throws {
        let plan = try XCTUnwrap(PartPlan(size: 5 * mebibyte * 20 + 512, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.count, 21)
        for number in 1 ... 20 {
            XCTAssertEqual(plan.bytes(ofPart: number)?.offset, Int64(number - 1) * 5 * mebibyte, "\(number)")
            XCTAssertEqual(plan.bytes(ofPart: number)?.length, 5 * mebibyte, "\(number)")
        }
        XCTAssertEqual(plan.bytes(ofPart: 21)?.offset, 20 * 5 * mebibyte)
        XCTAssertEqual(plan.bytes(ofPart: 21)?.length, 512)
        XCTAssertNil(plan.bytes(ofPart: 0))
        XCTAssertNil(plan.bytes(ofPart: 22))
    }

    /// The size limits are binary units: 5 MiB is 5 × 1,024 × 1,024 bytes, 5 GiB is 1,024 times that, and the default
    /// threshold and part size are 5 MiB.
    ///
    /// - Given: the sizing's limits and the default options
    /// - When:
    ///    - they are read
    /// - Then:
    ///    - the smallest part is 5,242,880 bytes, the largest 5,368,709,120, at most 10,000 of them, and both defaults
    ///      are 5,242,880 bytes
    ///
    func testTheLimitsAreInBinaryUnits() {
        XCTAssertEqual(PartPlan.minimumPartSize, 5 * 1_024 * 1_024)
        XCTAssertEqual(PartPlan.minimumPartSize, 5_242_880)
        XCTAssertEqual(PartPlan.maximumPartSize, 1_024 * PartPlan.minimumPartSize)
        XCTAssertEqual(PartPlan.maximumPartSize, 5_368_709_120)
        XCTAssertEqual(PartPlan.maximumPartCount, 10_000)
        XCTAssertEqual(AmplifyS3ClientOptions().multipartUploadThreshold, 5_242_880)
        XCTAssertEqual(AmplifyS3ClientOptions().multipartUploadPartSize, 5_242_880)
    }

    /// The largest file a multipart upload holds, 10,000 parts of 5 GiB, fits in `Int64`, the byte counts' type on
    /// every platform (D12); V2 checked its 5 TiB limit against `Int`, which has 32 bits on watchOS's `arm64_32`.
    ///
    /// - Given: a file of 10,000 × 5 GiB, 53,687,091,200,000 bytes
    /// - When:
    ///    - it is sized
    /// - Then:
    ///    - it is under `Int64.max`, and its plan has 10,000 parts of 5 GiB, the last starting at 53,681,722,490,880
    ///
    func testTheLargestFileFitsInInt64() throws {
        let largest = Int64(PartPlan.maximumPartCount) * PartPlan.maximumPartSize
        XCTAssertEqual(largest, 53_687_091_200_000)
        XCTAssertLessThan(largest, Int64.max)

        let plan = try XCTUnwrap(PartPlan(size: largest, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 5 * gibibyte)
        XCTAssertEqual(plan.count, 10_000)
        XCTAssertEqual(plan.bytes(ofPart: 10_000)?.offset, 53_681_722_490_880)
        XCTAssertEqual(plan.bytes(ofPart: 10_000)?.length, 5 * gibibyte)
    }

    // MARK: - In place of V2's two that pin its object size limits

    /// An empty file is one empty part: S3 stores empty objects, and the last part has no minimum size. V2's
    /// `testUploadPartSizeForEmptyFile` pinned a minimum object size of 1 byte, and isn't ported.
    ///
    /// - Given: a file of 0 bytes
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - it has one part of 0 bytes, at 0, and a part size of 5 MiB
    ///
    func testAnEmptyFileIsOneEmptyPart() throws {
        let plan = try XCTUnwrap(PartPlan(size: 0, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan.partSize, 5 * mebibyte)
        XCTAssertEqual(plan.bytes(ofPart: 1)?.offset, 0)
        XCTAssertEqual(plan.bytes(ofPart: 1)?.length, 0)
    }

    /// A file over 5 TiB is sized like any other: S3 stores objects of up to 50 TB, and only 10,000 parts of 5 GiB
    /// bound an upload. V2's `testUploadPartSizeForTooLargeFile` pinned a 5 TiB maximum, and isn't ported.
    ///
    /// - Given: a file of 5 TiB and 512 bytes
    /// - When:
    ///    - it is sized from 5 MiB
    /// - Then:
    ///    - it has 8,193 parts of 640 MiB, the last of 512 bytes
    ///
    func testAFileOver5TiBIsSized() throws {
        let plan = try XCTUnwrap(PartPlan(size: 5 * 1_024 * gibibyte + 512, configuredPartSize: 5 * mebibyte))

        XCTAssertEqual(plan.partSize, 640 * mebibyte)
        XCTAssertEqual(plan.count, 8_193)
        XCTAssertEqual(plan.bytes(ofPart: 8_193)?.length, 512)
    }

    // MARK: - The boundaries

    /// Below 5 GiB parts an upload never has 10,000: the most is 9,999, and one byte more doubles the part size.
    ///
    /// - Given: files of 9,999 parts of 5 MiB, one byte more, and 10,000 parts of 5 MiB
    /// - When:
    ///    - each is sized from 5 MiB
    /// - Then:
    ///    - the first has 9,999 parts of 5 MiB; the second 5,000 of 10 MiB, the last of 5 MiB and 1 byte; the third
    ///      5,000 full parts of 10 MiB
    ///
    func testTenThousandPartsDoubleThePartSize() throws {
        let most = try XCTUnwrap(PartPlan(size: 9_999 * 5 * mebibyte, configuredPartSize: 5 * mebibyte))
        XCTAssertEqual(most.partSize, 5 * mebibyte)
        XCTAssertEqual(most.count, 9_999)

        let over = try XCTUnwrap(PartPlan(size: 9_999 * 5 * mebibyte + 1, configuredPartSize: 5 * mebibyte))
        XCTAssertEqual(over.partSize, 10 * mebibyte)
        XCTAssertEqual(over.count, 5_000)
        XCTAssertEqual(over.bytes(ofPart: 5_000)?.length, 5 * mebibyte + 1)

        let exact = try XCTUnwrap(PartPlan(size: 10_000 * 5 * mebibyte, configuredPartSize: 5 * mebibyte))
        XCTAssertEqual(exact.partSize, 10 * mebibyte)
        XCTAssertEqual(exact.count, 5_000)
        XCTAssertEqual(exact.bytes(ofPart: 5_000)?.length, 10 * mebibyte)
    }

    /// At 5 GiB the part size can't double, so exactly 10,000 parts are taken, with a last part as short as 1 byte, and
    /// one byte more has no plan.
    ///
    /// - Given: files of 9,999 parts of 5 GiB and 1 byte, 10,000 parts of 5 GiB, and one byte more
    /// - When:
    ///    - each is sized from 5 MiB, and the second also from 5 GiB
    /// - Then:
    ///    - the first two have 10,000 parts of 5 GiB, the first's last of 1 byte; the third has no plan
    ///
    func testExactly10000PartsTakeTheLargestPartSize() throws {
        let short = try XCTUnwrap(PartPlan(size: 9_999 * 5 * gibibyte + 1, configuredPartSize: 5 * mebibyte))
        XCTAssertEqual(short.partSize, 5 * gibibyte)
        XCTAssertEqual(short.count, 10_000)
        XCTAssertEqual(short.bytes(ofPart: 10_000)?.length, 1)

        for configured in [5 * mebibyte, 5 * gibibyte] {
            let full = try XCTUnwrap(PartPlan(size: 10_000 * 5 * gibibyte, configuredPartSize: configured))
            XCTAssertEqual(full.partSize, 5 * gibibyte, "\(configured)")
            XCTAssertEqual(full.count, 10_000, "\(configured)")
        }
        XCTAssertNil(PartPlan(size: 10_000 * 5 * gibibyte + 1, configuredPartSize: 5 * mebibyte))
    }

    /// A configured part size that isn't 5 MiB times a power of two doubles from where it is, and stops at 5 GiB.
    ///
    /// - Given: a part size of 6 MiB, a file of 1 GiB, and one of 10,000 parts of 3 GiB
    /// - When:
    ///    - each is sized
    /// - Then:
    ///    - the first keeps 6 MiB parts, 171 of them; the second doubles to 3 GiB, which would make 10,000 parts, and
    ///      then stops at 5 GiB, for 6,000 parts
    ///
    func testThePartSizeDoublesFromTheConfiguredSizeUpTo5GiB() throws {
        let small = try XCTUnwrap(PartPlan(size: gibibyte, configuredPartSize: 6 * mebibyte))
        XCTAssertEqual(small.partSize, 6 * mebibyte)
        XCTAssertEqual(small.count, 171)

        let large = try XCTUnwrap(PartPlan(size: 10_000 * 3 * gibibyte, configuredPartSize: 6 * mebibyte))
        XCTAssertEqual(large.partSize, 5 * gibibyte)
        XCTAssertEqual(large.count, 6_000)
    }

    /// Sizes near `Int64`'s limits never trap: one too large or negative has no plan, and a configured part size
    /// outside 5 MiB to 5 GiB is taken as the nearer bound.
    ///
    /// - Given: files of `Int64.max`, one byte less, -1 and `Int64.min` bytes; and part sizes of `Int64.max`, 0, -1 and
    ///   `Int64.min`
    /// - When:
    ///    - each file is sized from 5 MiB, and a 1-byte file from each part size
    /// - Then:
    ///    - no file has a plan; the part sizes become 5 GiB, then 5 MiB three times
    ///
    func testSizesNearInt64sLimitsDontTrap() {
        for size in [Int64.max, Int64.max - 1, -1, Int64.min] {
            XCTAssertNil(PartPlan(size: size, configuredPartSize: 5 * mebibyte), "\(size)")
        }
        let configured: [(Int64, Int64)] = [(.max, 5 * gibibyte), (0, 5 * mebibyte), (-1, 5 * mebibyte), (.min, 5 * mebibyte)]
        for (partSize, expected) in configured {
            XCTAssertEqual(PartPlan(size: 1, configuredPartSize: partSize)?.partSize, expected, "\(partSize)")
        }
    }

    /// A part number outside the plan has no bytes, however far outside.
    ///
    /// - Given: a plan of 3 parts
    /// - When:
    ///    - parts 0, 4, `Int.max` and `Int.min` are asked for
    /// - Then:
    ///    - none has bytes
    ///
    func testAPartOutsideThePlanHasNoBytes() throws {
        let plan = try XCTUnwrap(PartPlan(size: 15 * mebibyte, configuredPartSize: 5 * mebibyte))
        XCTAssertEqual(plan.count, 3)

        for number in [0, 4, Int.max, Int.min] {
            XCTAssertNil(plan.bytes(ofPart: number), "\(number)")
        }
    }

    // MARK: - Helpers

    private func settings(partSize: Int64) throws -> ClientSettings {
        try ClientSettings(
            configuration: AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket"),
            options: AmplifyS3ClientOptions(multipartUploadPartSize: partSize)
        )
    }
}
