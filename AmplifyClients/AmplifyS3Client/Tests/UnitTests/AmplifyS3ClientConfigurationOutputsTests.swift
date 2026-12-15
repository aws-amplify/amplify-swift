//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import XCTest

final class AmplifyS3ClientConfigurationOutputsTests: XCTestCase {

    private let defaultStorage: [String: Any] = ["aws_region": "us-east-1", "bucket_name": "my-app-bucket"]
    private let photos: [String: Any] = ["name": "photos", "bucket_name": "my-photos", "aws_region": "eu-west-1"]
    private let regenerate = "Regenerate amplify_outputs.json from your Amplify backend."

    /// The default bucket is read from the `storage` section.
    ///
    /// - Given: a Gen2 file with only the default bucket
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - the configuration holds its region and bucket, and no named buckets
    ///
    func testParsesTheDefaultBucket() throws {
        let configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(defaultStorage), resourceName: "amplify_outputs")
        XCTAssertEqual(configuration, AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket"))
    }

    /// Named buckets are keyed by their friendly name.
    ///
    /// - Given: a Gen2 file whose `buckets` list the default bucket and a second one, each with `paths`, and a third
    ///   whose friendly name has a space, as `defineStorage` allows
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - `buckets` maps each name, as written, to its bucket and region, and `paths` is ignored
    ///
    func testParsesNamedBuckets() throws {
        var storage = defaultStorage
        storage["buckets"] = [
            ["name": "default", "bucket_name": "my-app-bucket", "aws_region": "us-east-1", "paths": ["public/*": ["guest": ["get"]]]],
            ["name": "photos", "bucket_name": "my-photos", "aws_region": "eu-west-1", "paths": ["photos/*": ["authenticated": ["get"]]]],
            ["name": "team files", "bucket_name": "my-team-files", "aws_region": "us-west-2"]
        ] as [[String: Any]]
        let configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs")
        XCTAssertEqual(configuration.buckets, [
            "default": S3BucketInfo(bucketName: "my-app-bucket", region: "us-east-1"),
            "photos": S3BucketInfo(bucketName: "my-photos", region: "eu-west-1"),
            "team files": S3BucketInfo(bucketName: "my-team-files", region: "us-west-2")
        ])
    }

    /// Absent, null or empty `buckets` give no named buckets.
    ///
    /// - Given: a file without `buckets`, one with `"buckets": null`, and one with `"buckets": []`
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - each loads with no named buckets, as V2's optional `buckets` does
    ///
    func testAbsentNullOrEmptyBucketsGiveNoNamedBuckets() throws {
        for buckets in [nil, NSNull(), [Any]()] as [Any?] {
            var storage = defaultStorage
            storage["buckets"] = buckets
            let configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs")
            XCTAssertEqual(configuration.buckets, [:])
        }
    }

    /// A missing required key is named.
    ///
    /// - Given: a file without, or with a null, `storage.aws_region` or `storage.bucket_name`
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - it throws `.configuration` naming the missing key, and suggesting to regenerate the file
    ///
    func testAMissingRequiredKeyIsNamed() throws {
        for key in ["aws_region", "bucket_name"] {
            var absent = defaultStorage
            absent[key] = nil
            var null = defaultStorage
            null[key] = NSNull()
            for storage in [absent, null] {
                assertConfigurationError(
                    try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs"),
                    "amplify_outputs.json is missing \"storage.\(key)\".",
                    suggestion: regenerate
                )
            }
        }
    }

    /// A required key that is not a string, is empty or blank, or has whitespace, is named.
    ///
    /// - Given: a file whose `storage.aws_region` or `storage.bucket_name` is a number, empty, blank, or has whitespace
    ///   at either end or inside it
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - it throws `.configuration` saying the key is empty, for an empty or blank value, or invalid, and suggesting
    ///      to regenerate the file, rather than loading a value `AmplifyS3Client` would refuse
    ///
    func testAnInvalidOrEmptyRequiredKeyIsNamed() throws {
        let cases: [(Any, String)] = [
            (42, "has an invalid"),
            ("", "has an empty"),
            (" ", "has an empty"),
            ("\n\t", "has an empty"),
            (" us-east-1", "has an invalid"),
            ("my-app-bucket\n", "has an invalid"),
            ("my app bucket", "has an invalid")
        ]
        for key in ["aws_region", "bucket_name"] {
            for (value, problem) in cases {
                var storage = defaultStorage
                storage[key] = value
                assertConfigurationError(
                    try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs"),
                    "amplify_outputs.json \(problem) \"storage.\(key)\".",
                    suggestion: regenerate
                )
            }
        }
    }

    /// Invalid named buckets are named by their position and key.
    ///
    /// - Given: `buckets` that is not a list, an entry that is not an object, entries whose `name`, `bucket_name` or
    ///   `aws_region` is missing, null, not a string, empty or blank, and entries whose `bucket_name` or `aws_region`
    ///   has whitespace
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - each throws `.configuration` naming the failing key and its index
    ///
    func testInvalidNamedBucketsAreNamed() throws {
        let cases: [(Any, String)] = [
            ("photos", "has an invalid \"storage.buckets\""),
            ([photos, "archive"] as [Any], "has an invalid \"storage.buckets[1]\""),
            ([photos(with: "name", nil)], "is missing \"storage.buckets[0].name\""),
            ([photos(with: "name", NSNull())], "is missing \"storage.buckets[0].name\""),
            ([photos(with: "name", 7)], "has an invalid \"storage.buckets[0].name\""),
            ([photos(with: "name", "")], "has an empty \"storage.buckets[0].name\""),
            ([photos(with: "name", " ")], "has an empty \"storage.buckets[0].name\""),
            ([photos, photos(with: "bucket_name", nil)], "is missing \"storage.buckets[1].bucket_name\""),
            ([photos(with: "bucket_name", NSNull())], "is missing \"storage.buckets[0].bucket_name\""),
            ([photos(with: "bucket_name", 3)], "has an invalid \"storage.buckets[0].bucket_name\""),
            ([photos(with: "bucket_name", "")], "has an empty \"storage.buckets[0].bucket_name\""),
            ([photos(with: "bucket_name", "\t")], "has an empty \"storage.buckets[0].bucket_name\""),
            ([photos(with: "bucket_name", "my-photos ")], "has an invalid \"storage.buckets[0].bucket_name\""),
            ([photos(with: "aws_region", nil)], "is missing \"storage.buckets[0].aws_region\""),
            ([photos(with: "aws_region", NSNull())], "is missing \"storage.buckets[0].aws_region\""),
            ([photos(with: "aws_region", 5)], "has an invalid \"storage.buckets[0].aws_region\""),
            ([photos(with: "aws_region", "")], "has an empty \"storage.buckets[0].aws_region\""),
            ([photos(with: "aws_region", "\n")], "has an empty \"storage.buckets[0].aws_region\""),
            ([photos(with: "aws_region", "eu west 1")], "has an invalid \"storage.buckets[0].aws_region\"")
        ]
        for (buckets, problem) in cases {
            var storage = defaultStorage
            storage["buckets"] = buckets
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs"),
                "amplify_outputs.json \(problem).",
                suggestion: regenerate
            )
        }
    }

    /// Two different buckets with one name are refused.
    ///
    /// - Given: `buckets` that list `photos` twice, with another bucket name or another region, as a `backend.addOutput`
    ///   can add
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - each throws `.configuration` naming the duplicate, since `S3Bucket.fromOutputs(name:)` would be ambiguous,
    ///      and suggesting distinct names rather than regenerating the file
    ///
    func testTwoDifferentBucketsWithOneNameAreRefused() throws {
        for duplicate in [photos(with: "bucket_name", "my-other-photos"), photos(with: "aws_region", "us-west-2")] {
            var storage = defaultStorage
            storage["buckets"] = [photos, duplicate]
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs"),
                "amplify_outputs.json has two buckets named \"photos\" in \"storage.buckets\".",
                suggestion: "Give each entry in storage.buckets its own name (check any backend.addOutput that adds buckets), " +
                    "or build an AmplifyS3ClientConfiguration in code."
            )
        }
    }

    /// A bucket listed twice, identically, is read once.
    ///
    /// - Given: `buckets` that list the same `photos` bucket twice
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - it loads with that one bucket
    ///
    func testABucketListedTwiceIdenticallyIsReadOnce() throws {
        var storage = defaultStorage
        storage["buckets"] = [photos, photos]
        let configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs")
        XCTAssertEqual(configuration.buckets, ["photos": S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")])
    }

    /// A file that is not a JSON object, or has no usable `storage` section, is refused.
    ///
    /// - Given: malformed JSON, a JSON list, a file without `storage`, one with `"storage": null`, and one whose
    ///   `storage` is a string
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - each throws `.configuration` saying what is wrong, and malformed JSON keeps the parser's error
    ///
    func testAFileWithoutAUsableStorageSectionIsRefused() throws {
        let missingComma = Data(#"{"version": "1.4", "storage": {"aws_region": "us-east-1" "bucket_name": "my-app-bucket"}}"#.utf8)
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(outputsData: missingComma, resourceName: "amplify_outputs"),
            "amplify_outputs.json is not a valid JSON object.",
            suggestion: regenerate,
            hasUnderlyingError: true
        )
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(outputsData: Data("[]".utf8), resourceName: "amplify_outputs"),
            "amplify_outputs.json is not a valid JSON object.",
            hasUnderlyingError: false
        )
        for storage in [nil, NSNull()] as [Any?] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(outputsData: outputs(storage), resourceName: "amplify_outputs"),
                "amplify_outputs.json has no \"storage\" section.",
                suggestion: "Add storage to your backend and regenerate amplify_outputs.json."
            )
        }
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(outputsData: outputs("my-app-bucket"), resourceName: "amplify_outputs"),
            "amplify_outputs.json has an invalid \"storage\" section."
        )
    }

    /// A Gen1 configuration is refused as Gen1, with or without a `storage` section, by the name it was loaded with.
    ///
    /// - Given: an `amplifyconfiguration.json` with storage under `storage.plugins`, one with only auth, a
    ///   `storage.plugins` section without the top-level Gen1 keys, and an AWS Mobile SDK `awsconfiguration.json`
    /// - When:
    ///    - each is parsed as `amplifyconfiguration`, as `awsconfiguration`, under another name, in a folder, and with
    ///      other case
    /// - Then:
    ///    - each throws `.configuration` saying the file, by its name, is a Gen1 configuration, not that a Gen2 key or
    ///      section is missing, and without calling an `awsconfiguration.json` an `amplifyconfiguration.json`
    ///
    func testAGen1ConfigurationIsRefusedAsGen1() throws {
        let gen1Keys: [String: Any] = ["UserAgent": "aws-amplify-cli/2.0", "Version": "1.0"]
        let storagePlugins = ["plugins": ["awsS3StoragePlugin": ["bucket": "my-app-bucket", "region": "us-east-1"]]]
        let authPlugins = ["plugins": ["awsCognitoAuthPlugin": ["UserAgent": "aws-amplify-cli/0.1.0", "Version": "0.1.0"]]]
        let awsConfiguration: [String: Any] = [
            "UserAgent": "aws-amplify/cli",
            "Version": "0.1.0",
            "S3TransferUtility": ["Default": ["Bucket": "my-app-bucket", "Region": "us-east-1"]]
        ]
        let files: [[String: Any]] = [
            gen1Keys.merging(["storage": storagePlugins]) { $1 },
            gen1Keys.merging(["auth": authPlugins]) { $1 },
            ["storage": storagePlugins],
            awsConfiguration
        ]
        let suggestion = "Use the Gen2 amplify_outputs.json from your Amplify backend, or build an AmplifyS3ClientConfiguration in code."
        for file in files {
            let data = try JSONSerialization.data(withJSONObject: file)
            for name in ["amplifyconfiguration", "awsconfiguration", "config", "gen1/amplifyconfiguration", "AmplifyConfiguration"] {
                assertConfigurationError(
                    try AmplifyS3ClientConfiguration(outputsData: data, resourceName: name),
                    "\(name).json is a Gen1 configuration, which AmplifyS3Client does not support.",
                    suggestion: suggestion
                )
            }
        }
    }

    /// A Gen2 file with Gen1-looking keys is read as Gen2.
    ///
    /// - Given: a Gen2 file that also has top-level `UserAgent` and `Version` keys, or a `storage.plugins` object,
    ///   complete or missing one Gen2 key, and Gen2 files whose `storage` holds only `plugins`, with and without the
    ///   top-level keys
    /// - When:
    ///    - each is parsed
    /// - Then:
    ///    - the complete ones load, and the others name their missing Gen2 key rather than refusing the file as Gen1,
    ///      since its top-level `version` makes it Gen2
    ///
    func testAGen2FileWithGen1LookingKeysIsReadAsGen2() throws {
        let gen1Keys: [String: Any] = ["UserAgent": "aws-amplify-cli/2.0", "Version": "1.0"]
        let plugins: [String: Any] = ["awsS3StoragePlugin": ["bucket": "my-app-bucket"]]
        var withPlugins = defaultStorage
        withPlugins["plugins"] = plugins
        let fixtures: [(storage: [String: Any], extra: [String: Any])] = [
            (defaultStorage, gen1Keys),
            (withPlugins, [:])
        ]
        for (storage, extra) in fixtures {
            let configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(storage, extra: extra), resourceName: "amplify_outputs")
            XCTAssertEqual(configuration.bucket, "my-app-bucket")

            for missing in ["aws_region", "bucket_name"] {
                var partial = storage
                partial[missing] = nil
                assertConfigurationError(
                    try AmplifyS3ClientConfiguration(outputsData: outputs(partial, extra: extra), resourceName: "amplify_outputs"),
                    "amplify_outputs.json is missing \"storage.\(missing)\"."
                )
            }
        }
        for extra in [[:], gen1Keys] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(outputsData: outputs(["plugins": plugins], extra: extra), resourceName: "amplify_outputs"),
                "amplify_outputs.json is missing \"storage.aws_region\".",
                suggestion: regenerate
            )
        }
    }

    /// Keys outside the schema are ignored.
    ///
    /// - Given: a file with other sections, and extra keys in `storage` and in a bucket
    /// - When:
    ///    - it is parsed
    /// - Then:
    ///    - the storage settings are read and the extra keys are ignored
    ///
    func testUnknownKeysAreIgnored() throws {
        var storage = defaultStorage
        storage["future_setting"] = true
        storage["buckets"] = [photos(with: "future", 1)]
        let data = try outputs(storage, extra: ["auth": ["aws_region": "us-east-1"], "custom": ["key": "value"]])
        let configuration = try AmplifyS3ClientConfiguration(outputsData: data, resourceName: "amplify_outputs")
        XCTAssertEqual(configuration.region, "us-east-1")
        XCTAssertEqual(configuration.buckets, ["photos": S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")])
    }

    /// The configuration is read from a bundle resource.
    ///
    /// - Given: a bundle holding `amplify_outputs.json`, `amplify_outputs.staging.json`, `amplify outputs.json` and
    ///   `test/amplify_outputs.json`
    /// - When:
    ///    - each is loaded by its name without `.json`
    /// - Then:
    ///    - each file's storage settings are read, including the one with a space inside its name
    ///
    func testLoadsFromABundle() throws {
        var staging = defaultStorage
        staging["bucket_name"] = "my-staging-bucket"
        var spaced = defaultStorage
        spaced["bucket_name"] = "my-spaced-bucket"
        var test = defaultStorage
        test["bucket_name"] = "my-test-bucket"
        let bundle = try makeBundle(with: [
            "amplify_outputs.json": outputs(defaultStorage),
            "amplify_outputs.staging.json": outputs(staging),
            "amplify outputs.json": outputs(spaced),
            "test/amplify_outputs.json": outputs(test)
        ], directories: ["test"])
        XCTAssertEqual(try AmplifyS3ClientConfiguration(bundle: bundle).bucket, "my-app-bucket")
        XCTAssertEqual(try AmplifyS3ClientConfiguration(from: "amplify_outputs.staging", bundle: bundle).bucket, "my-staging-bucket")
        XCTAssertEqual(try AmplifyS3ClientConfiguration(from: "amplify outputs", bundle: bundle).bucket, "my-spaced-bucket")
        XCTAssertEqual(try AmplifyS3ClientConfiguration(from: "test/amplify_outputs", bundle: bundle).bucket, "my-test-bucket")
    }

    /// Errors name the file that was loaded.
    ///
    /// - Given: `amplify_outputs.staging.json` without `storage.bucket_name` in a bundle, and staging documents without
    ///   `storage`, or with two different buckets named `photos`
    /// - When:
    ///    - the first is loaded as `"amplify_outputs.staging"`, and the others are parsed under that name
    /// - Then:
    ///    - each error, and its suggestion, names `amplify_outputs.staging.json`, not `amplify_outputs.json`
    ///
    func testErrorsNameTheFileThatWasLoaded() throws {
        var noBucket = defaultStorage
        noBucket["bucket_name"] = nil
        let bundle = try makeBundle(with: ["amplify_outputs.staging.json": outputs(noBucket)])
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(from: "amplify_outputs.staging", bundle: bundle),
            "amplify_outputs.staging.json is missing \"storage.bucket_name\".",
            suggestion: "Regenerate amplify_outputs.staging.json from your Amplify backend."
        )
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(outputsData: outputs(nil), resourceName: "amplify_outputs.staging"),
            "amplify_outputs.staging.json has no \"storage\" section.",
            suggestion: "Add storage to your backend and regenerate amplify_outputs.staging.json."
        )
        var duplicate = defaultStorage
        duplicate["buckets"] = [photos, photos(with: "bucket_name", "my-other-photos")]
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(outputsData: outputs(duplicate), resourceName: "amplify_outputs.staging"),
            "amplify_outputs.staging.json has two buckets named \"photos\" in \"storage.buckets\"."
        )
    }

    /// Resource names that cannot name a file are refused, and a missing file is reported.
    ///
    /// - Given: a bundle holding `amplify_outputs.json`, and an empty name, a blank name, names with whitespace at
    ///   either end, names ending in `.json`, and a name with no file in the bundle
    /// - When:
    ///    - each is loaded
    /// - Then:
    ///    - each throws `.configuration` saying what is wrong, and the suggestion names the file the caller meant
    ///    - a name with whitespace at either end is refused rather than trimmed and loaded, `.json` or not: its
    ///      description shows a tab or newline escaped, and its suggestion has neither the whitespace nor `.json`
    ///    - the missing file's error names the bundle that was searched
    ///
    func testResourceNameRules() throws {
        let bundle = try makeBundle(with: ["amplify_outputs.json": outputs(defaultStorage)])
        for name in ["", "  "] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(from: name, bundle: bundle),
                "The resource name is empty.",
                suggestion: "Pass the file name without .json, e.g. \"amplify_outputs\"."
            )
        }
        // `shown` is the name as the description prints it, with its escapes.
        for (name, shown, suggested) in [
            (" amplify_outputs", "\" amplify_outputs\"", "amplify_outputs"),
            ("amplify_outputs ", "\"amplify_outputs \"", "amplify_outputs"),
            ("amplify_outputs\n", "\"amplify_outputs\\n\"", "amplify_outputs"),
            ("\tamplify_outputs.staging", "\"\\tamplify_outputs.staging\"", "amplify_outputs.staging"),
            (" amplify_outputs.json", "\" amplify_outputs.json\"", "amplify_outputs"),
            (" test/amplify_outputs.JSON ", "\" test/amplify_outputs.JSON \"", "test/amplify_outputs")
        ] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(from: name, bundle: bundle),
                "Resource name \(shown) must not start or end with whitespace.",
                suggestion: "Pass the file name without the whitespace, e.g. \"\(suggested)\"."
            )
        }
        for (name, withoutExtension) in [
            ("amplify_outputs.json", "amplify_outputs"),
            ("amplify_outputs.JSON", "amplify_outputs"),
            ("amplify_outputs.staging.json", "amplify_outputs.staging"),
            ("test/amplify_outputs.json", "test/amplify_outputs")
        ] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(from: name, bundle: bundle),
                "Resource name \"\(name)\" must not include the .json extension.",
                suggestion: "Pass the file name without .json, e.g. \"\(withoutExtension)\"."
            )
        }
        let bundleName = bundle.bundleURL.lastPathComponent
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(from: "amplify_outputs.production", bundle: bundle),
            "amplify_outputs.production.json was not found in \(bundleName).",
            suggestion: "Add amplify_outputs.production.json to the target that builds \(bundleName), or pass the bundle that holds it."
        )
    }

    /// A missing file is reported with the bundle that was searched.
    ///
    /// - Given: a bundle named `MyShare.appex`, as an app extension's main bundle is, without `amplify_outputs.json`
    /// - When:
    ///    - the configuration is loaded from it
    /// - Then:
    ///    - it throws `.configuration` naming `MyShare.appex`, and suggesting to add the file to the target that builds
    ///      it or to pass the bundle that holds the file, rather than to add it to the app target
    ///
    func testAMissingFileNamesTheBundleThatWasSearched() throws {
        let bundle = try makeBundle(named: "MyShare.appex", with: [:])
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(bundle: bundle),
            "amplify_outputs.json was not found in MyShare.appex.",
            suggestion: "Add amplify_outputs.json to the target that builds MyShare.appex, or pass the bundle that holds it."
        )
    }

    /// A name with a folder finds the file only in that folder of the bundle, and its not-found error says so.
    ///
    /// - Given: a bundle named `MyApp.app` that holds `amplify_outputs.json` at its top level, where an Xcode group
    ///   copies a `test/amplify_outputs.json`
    /// - When:
    ///    - the configuration is loaded as `"test/amplify_outputs"` and as `"config/env/amplify_outputs"`
    /// - Then:
    ///    - each throws `.configuration` saying the file was not found, rather than loading the top-level file, and the
    ///      suggestion says the bundle must keep the folder, as a folder reference or a SwiftPM `.copy` of the folder
    ///      does and a group doesn't
    ///
    func testANameWithAFolderNeedsTheFolderInTheBundle() throws {
        let bundle = try makeBundle(named: "MyApp.app", with: ["amplify_outputs.json": outputs(defaultStorage)])
        for folder in ["test", "config/env"] {
            assertConfigurationError(
                try AmplifyS3ClientConfiguration(from: "\(folder)/amplify_outputs", bundle: bundle),
                "\(folder)/amplify_outputs.json was not found in MyApp.app.",
                suggestion: "Add \(folder)/amplify_outputs.json to the target that builds MyApp.app, or pass the bundle that " +
                    "holds it. The bundle must keep the \(folder) folder: a folder reference or a SwiftPM .copy of the " +
                    "folder does, an Xcode group doesn't."
            )
        }
    }

    /// A file that cannot be read is refused with its read error.
    ///
    /// - Given: a bundle where `amplify_outputs.json` is a directory
    /// - When:
    ///    - the configuration is loaded
    /// - Then:
    ///    - it throws `.configuration` saying the file could not be read, with the read error underneath
    ///
    func testAnUnreadableFileIsRefused() throws {
        let bundle = try makeBundle(with: [:], directories: ["amplify_outputs.json"])
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(bundle: bundle),
            "amplify_outputs.json could not be read.",
            suggestion: "Ensure the file is present and readable.",
            hasUnderlyingError: true
        )
    }

    /// The no-argument initializer loads `amplify_outputs.json` from the main bundle.
    ///
    /// - Given: a main bundle without `amplify_outputs.json`, which isn't the bundle the client's code is in
    /// - When:
    ///    - the configuration is created with no arguments
    /// - Then:
    ///    - it throws that the file was not found in the main bundle, by that bundle's name, so a default of another
    ///      bundle, such as the client's own, fails
    ///
    func testTheNoArgumentInitializerLoadsAmplifyOutputsFromTheMainBundle() {
        let main = Bundle.main.bundleURL.lastPathComponent
        XCTAssertNotEqual(main, Bundle(for: AmplifyS3Client.self).bundleURL.lastPathComponent)
        assertConfigurationError(
            try AmplifyS3ClientConfiguration(),
            "amplify_outputs.json was not found in \(main).",
            suggestion: "Add amplify_outputs.json to the target that builds \(main), or pass the bundle that holds it."
        )
    }

    /// A loaded configuration stays editable.
    ///
    /// - Given: a configuration read from a file
    /// - When:
    ///    - its region, bucket and buckets are changed
    /// - Then:
    ///    - it holds the new values
    ///
    func testALoadedConfigurationCanBeEdited() throws {
        var configuration = try AmplifyS3ClientConfiguration(outputsData: outputs(defaultStorage), resourceName: "amplify_outputs")
        configuration.region = "us-west-2"
        configuration.bucket = "my-other-bucket"
        configuration.buckets["archive"] = S3BucketInfo(bucketName: "my-archive", region: "us-west-2")
        XCTAssertEqual(
            configuration,
            AmplifyS3ClientConfiguration(
                region: "us-west-2",
                bucket: "my-other-bucket",
                buckets: ["archive": S3BucketInfo(bucketName: "my-archive", region: "us-west-2")]
            )
        )
    }

    // MARK: - Helpers

    private func outputs(_ storage: Any?, extra: [String: Any] = [:]) throws -> Data {
        var json: [String: Any] = ["version": "1.4"]
        json["storage"] = storage
        json.merge(extra) { $1 }
        return try JSONSerialization.data(withJSONObject: json)
    }

    /// The `photos` bucket entry with `key` set to `value`, or removed when `value` is nil.
    private func photos(with key: String, _ value: Any?) -> [String: Any] {
        var entry = photos
        entry[key] = value
        return entry
    }

    /// A bundle directory holding `files`, named `name` if given.
    private func makeBundle(named name: String? = nil, with files: [String: Data], directories: [String] = []) throws -> Bundle {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = name.map { base.appendingPathComponent($0) } ?? base
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        for name in directories {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        for (name, data) in files {
            try data.write(to: root.appendingPathComponent(name))
        }
        return try XCTUnwrap(Bundle(url: root))
    }

    private func assertConfigurationError(
        _ expression: @autoclosure () throws -> AmplifyS3ClientConfiguration,
        _ description: String,
        suggestion: String? = nil,
        hasUnderlyingError: Bool? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard case .configuration(let actualDescription, let actualSuggestion, let underlying) = error as? S3Error else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
            XCTAssertEqual(actualDescription, description, file: file, line: line)
            if let suggestion {
                XCTAssertEqual(actualSuggestion, suggestion, file: file, line: line)
            }
            if let hasUnderlyingError {
                XCTAssertEqual(underlying != nil, hasUnderlyingError, file: file, line: line)
            }
        }
    }
}
