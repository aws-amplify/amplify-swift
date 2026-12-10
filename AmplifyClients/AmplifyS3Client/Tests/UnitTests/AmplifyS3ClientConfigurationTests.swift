//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class AmplifyS3ClientConfigurationTests: XCTestCase {

    /// A configuration built in code.
    ///
    /// - Given: a region, a bucket and an additional bucket
    /// - When:
    ///    - the configuration is built
    /// - Then:
    ///    - it holds them, and `buckets` defaults to empty
    ///
    func testProgrammaticInit() {
        let photos = S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")
        let configuration = AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket", buckets: ["photos": photos])
        XCTAssertEqual(configuration.region, "us-east-1")
        XCTAssertEqual(configuration.bucket, "my-app-bucket")
        XCTAssertEqual(configuration.buckets, ["photos": photos])
        XCTAssertEqual(AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket").buckets, [:])
    }

    /// The configuration stays editable after it is built.
    ///
    /// - Given: a configuration
    /// - When:
    ///    - its region, bucket and buckets are changed
    /// - Then:
    ///    - it holds the new values, and equality follows them
    ///
    func testPropertiesAreMutable() {
        let original = AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket")
        var configuration = original
        XCTAssertEqual(configuration, original)

        configuration.region = "us-west-2"
        configuration.bucket = "other-bucket"
        configuration.buckets["archive"] = S3BucketInfo(bucketName: "my-archive", region: "us-west-2")

        XCTAssertEqual(configuration.region, "us-west-2")
        XCTAssertEqual(configuration.bucket, "other-bucket")
        XCTAssertEqual(configuration.buckets.count, 1)
        XCTAssertNotEqual(configuration, original)
    }
}
