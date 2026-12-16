//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class BucketResolutionTests: XCTestCase {

    /// The default bucket in us-east-1, with `buckets` entries in its region and in eu-west-1, and "app", which lists
    /// the default bucket again, as a file from ampx 1.1 does.
    private let configuration = AmplifyS3ClientConfiguration(
        region: "us-east-1",
        bucket: "my-app-bucket",
        buckets: [
            "app": S3BucketInfo(bucketName: "my-app-bucket", region: "us-east-1"),
            "photos": S3BucketInfo(bucketName: "my-photos", region: "us-east-1"),
            "archive": S3BucketInfo(bucketName: "my-archive", region: "eu-west-1")
        ]
    )
    private let missingNameSuggestion = "Pass a name from buckets, or S3Bucket.fromBucketInfo with the bucket's name and region."
    private let nameSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name."
    private let regionSuggestion = "Set its S3BucketInfo.region to the bucket's region, such as \"us-east-1\"."

    /// No bucket is the configuration's default bucket, in its region.
    ///
    /// - Given: a client whose default bucket is "my-app-bucket" in us-east-1, with three `buckets` entries
    /// - When:
    ///    - a `nil` bucket is resolved
    /// - Then:
    ///    - the target is "my-app-bucket" in us-east-1
    ///
    func testNoBucketIsTheDefaultBucket() throws {
        let context = try makeContext()
        XCTAssertEqual(try context.target(for: nil), BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"))
    }

    /// A `fromOutputs` name resolves to its `buckets` entry, in that entry's region.
    ///
    /// - Given: `buckets` entries "photos" in the default region, "archive" in eu-west-1, and "app", the default bucket
    /// - When:
    ///    - each name is resolved
    /// - Then:
    ///    - each target is its entry's bucket name and region, and "app" is the same target as `nil`
    ///
    func testAnOutputsNameResolvesToItsEntry() throws {
        let context = try makeContext()
        let cases: [(String, BucketTarget)] = [
            ("photos", BucketTarget(bucketName: "my-photos", region: "us-east-1")),
            ("archive", BucketTarget(bucketName: "my-archive", region: "eu-west-1")),
            ("app", BucketTarget(bucketName: "my-app-bucket", region: "us-east-1"))
        ]
        for (name, expected) in cases {
            XCTAssertEqual(try context.target(for: .fromOutputs(name: name)), expected, name)
        }
        XCTAssertEqual(try context.target(for: .fromOutputs(name: "app")), try context.target(for: nil))
    }

    /// A `fromOutputs` name that `buckets` does not have is invalid, and an entry's bucket name passed as one points at
    /// the entry.
    ///
    /// - Given: a client with "app", "photos" and "archive" in `buckets`, a client with no `buckets`, and five clients
    ///   whose 20 entries, "photos-00" to "photos-19", have the same bucket name, each added in reverse order
    /// - When:
    ///    - names that are not keys of `buckets` are resolved: another name, "photos" with other case or a trailing
    ///      space, an empty name, and "photos" on the client with no `buckets`; and the bucket names of "photos",
    ///      "archive" and "app", and the shared bucket name
    /// - Then:
    ///    - each is `.validation` with no error underneath; an entry's bucket name says whose it is and suggests that
    ///      entry's name, "photos-00" for the shared one on every client, and any other names the name
    ///
    func testAnOutputsNameNotInBucketsIsInvalid() throws {
        let context = try makeContext()
        for name in ["videos", "Photos", "photos ", ""] {
            assertInvalid(.fromOutputs(name: name), in: context, missingName(name), missingNameSuggestion)
        }
        let noBuckets = try AmplifyS3Client.test().core.context
        assertInvalid(.fromOutputs(name: "photos"), in: noBuckets, missingName("photos"), missingNameSuggestion)

        let bucketName = { (name: String, entry: String) in
            (
                "AmplifyS3ClientConfiguration.buckets has no entry named \"\(name)\"; it is the bucket name of the entry "
                    + "\"\(entry)\".",
                "Pass S3Bucket.fromOutputs(name: \"\(entry)\"): fromOutputs takes an entry's name, not its bucket name."
            )
        }
        for (name, entry) in [("my-photos", "photos"), ("my-archive", "archive"), ("my-app-bucket", "app")] {
            let (description, suggestion) = bucketName(name, entry)
            assertInvalid(.fromOutputs(name: name), in: context, description, suggestion)
        }
        // Five dictionaries, since each orders its keys its own way.
        for _ in 0 ..< 5 {
            var buckets: [String: S3BucketInfo] = [:]
            for index in (0 ..< 20).reversed() {
                buckets[String(format: "photos-%02d", index)] = S3BucketInfo(bucketName: "my-photos", region: "us-east-1")
            }
            let configuration = AmplifyS3ClientConfiguration(region: "us-east-1", bucket: "my-app-bucket", buckets: buckets)
            let shared = try AmplifyS3Client.test(configuration: configuration).core.context
            let (description, suggestion) = bucketName("my-photos", "photos-00")
            assertInvalid(.fromOutputs(name: "my-photos"), in: shared, description, suggestion)
        }
    }

    /// A `fromBucketInfo` bucket is used as given, in the default region or another.
    ///
    /// - Given: `fromBucketInfo` buckets that are not in `buckets`: one in the default region, one in eu-west-1 with
    ///   the bucket name of the "photos" entry, the default bucket's name in another region, "My.Legacy_Bucket", a
    ///   name only a us-east-1 bucket made before March 2018 can have, names of 3 and 255 characters, and an access
    ///   point alias; and the default bucket itself
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - each target is its own bucket name and region, byte for byte, and the default bucket's is the same target
    ///      as `nil`
    ///
    func testABucketInfoIsUsedAsGiven() throws {
        let context = try makeContext()
        let infos = [
            S3BucketInfo(bucketName: "my-other-bucket", region: "us-east-1"),
            S3BucketInfo(bucketName: "my-photos", region: "eu-west-1"),
            S3BucketInfo(bucketName: "my-app-bucket", region: "ap-south-1"),
            S3BucketInfo(bucketName: "My.Legacy_Bucket", region: "us-east-1"),
            S3BucketInfo(bucketName: "abc", region: "eu-west-1"),
            S3BucketInfo(bucketName: String(repeating: "a", count: 255), region: "us-east-1"),
            S3BucketInfo(bucketName: "my-access-point-hrzrlukc5m36ft7okagglf3gmwluquse1b-s3alias", region: "us-west-2")
        ]
        for info in infos {
            let target = try context.target(for: .fromBucketInfo(info))
            XCTAssertEqual(Array(target.bucketName.utf8), Array(info.bucketName.utf8), "\(info)")
            XCTAssertEqual(Array(target.region.utf8), Array(info.region.utf8), "\(info)")
        }
        let defaultBucket = S3BucketInfo(bucketName: "my-app-bucket", region: "us-east-1")
        XCTAssertEqual(try context.target(for: .fromBucketInfo(defaultBucket)), try context.target(for: nil))
    }

    /// A `fromBucketInfo` bucket is checked as a `buckets` entry is: its name must be 3 to 255 letters, digits,
    /// periods, hyphens and underscores, and its region lowercase letters, digits and hyphens.
    ///
    /// - Given: `fromBucketInfo` buckets with an empty or blank bucket name, one with whitespace in it, names with a
    ///   character no bucket name has (a slash, an access point ARN, an accented letter), names of 2 and 256
    ///   characters; an empty or blank region, one with whitespace in it, one with a host name's periods, one in
    ///   uppercase; both empty, and two with an invalid name and an invalid region
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - each is `.validation` saying what is wrong, naming the bucket once its name is valid, with no error
    ///      underneath; when both are invalid, the bucket name's problem is reported, as `ClientSettings` does
    ///
    func testAnInvalidBucketInfoIsRefused() throws {
        let context = try makeContext()
        let emptyName = "The bucket in S3Bucket.fromBucketInfo has an empty or blank bucket name."
        let spacedName = "The bucket in S3Bucket.fromBucketInfo has the bucket name \"my photos\", which contains whitespace."
        let emptyRegion = "The bucket \"my-photos\" in S3Bucket.fromBucketInfo has an empty or blank region."
        let nameCharacters = { (name: String) in
            "The bucket in S3Bucket.fromBucketInfo has the bucket name \"\(name)\", which contains a character other "
                + "than a letter, a digit, a period, a hyphen or an underscore."
        }
        let nameLength = { (name: String, length: Int) in
            "The bucket in S3Bucket.fromBucketInfo has the bucket name \"\(name)\", which is \(length) characters long; "
                + "it must be from 3 to 255 characters."
        }
        let regionCharacters = { (region: String) in
            "The bucket \"my-photos\" in S3Bucket.fromBucketInfo has the region \"\(region)\", which contains a "
                + "character other than a lowercase letter, a digit or a hyphen."
        }
        let nameCharacterSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
        let accessPointARN = "arn:aws:s3:us-west-2:111122223333:accesspoint/my-access-point"
        let tooLong = String(repeating: "a", count: 256)
        let cases: [(S3BucketInfo, String, String)] = [
            (S3BucketInfo(bucketName: "", region: "eu-west-1"), emptyName, nameSuggestion),
            (S3BucketInfo(bucketName: " \n", region: "eu-west-1"), emptyName, nameSuggestion),
            (S3BucketInfo(bucketName: "my photos", region: "eu-west-1"), spacedName, nameSuggestion),
            (
                S3BucketInfo(bucketName: "my-photos\n", region: "eu-west-1"),
                "The bucket in S3Bucket.fromBucketInfo has the bucket name \"my-photos\\n\", which contains whitespace.",
                nameSuggestion
            ),
            (S3BucketInfo(bucketName: "a/b", region: "eu-west-1"), nameCharacters("a/b"), nameCharacterSuggestion),
            (S3BucketInfo(bucketName: accessPointARN, region: "us-west-2"), nameCharacters(accessPointARN), nameCharacterSuggestion),
            (S3BucketInfo(bucketName: "caf\u{E9}", region: "eu-west-1"), nameCharacters("caf\\u{E9}"), nameCharacterSuggestion),
            (S3BucketInfo(bucketName: "ab", region: "eu-west-1"), nameLength("ab", 2), nameSuggestion),
            (S3BucketInfo(bucketName: tooLong, region: "eu-west-1"), nameLength(tooLong, 256), nameSuggestion),
            (S3BucketInfo(bucketName: "my-photos", region: ""), emptyRegion, regionSuggestion),
            (S3BucketInfo(bucketName: "my-photos", region: "\t"), emptyRegion, regionSuggestion),
            (
                S3BucketInfo(bucketName: "my-photos", region: " eu-west-1"),
                "The bucket \"my-photos\" in S3Bucket.fromBucketInfo has the region \" eu-west-1\", which contains "
                    + "whitespace.",
                regionSuggestion
            ),
            (
                S3BucketInfo(bucketName: "my-photos", region: "eu-west-1.example.com"),
                regionCharacters("eu-west-1.example.com"),
                regionSuggestion
            ),
            (S3BucketInfo(bucketName: "my-photos", region: "EU-WEST-1"), regionCharacters("EU-WEST-1"), regionSuggestion),
            (S3BucketInfo(bucketName: "", region: ""), emptyName, nameSuggestion),
            (S3BucketInfo(bucketName: "my photos", region: ""), spacedName, nameSuggestion),
            (S3BucketInfo(bucketName: "a/b", region: "EU-WEST-1"), nameCharacters("a/b"), nameCharacterSuggestion),
            (S3BucketInfo(bucketName: "ab", region: "EU-WEST-1"), nameLength("ab", 2), nameSuggestion)
        ]
        for (info, description, suggestion) in cases {
            assertInvalid(.fromBucketInfo(info), in: context, description, suggestion)
        }
    }

    /// A text quotes the value it names with escapes, so that it stays on one line and shows a character that can't
    /// be seen.
    ///
    /// - Given: `fromBucketInfo` bucket names with a line break, a tab, a line separator, a byte order mark, an escape
    ///   sequence, an accented letter, a quote or a backslash; regions with a tab, a carriage return or a circled
    ///   digit; and a `fromOutputs` name with a line break
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - each is `.validation` whose text quotes the value with `\n`, `\t`, `\r`, `\"`, `\\` or `\u{...}` for those
    ///      characters, and printable ASCII as it is
    ///
    func testATextQuotesItsValueWithEscapes() throws {
        let context = try makeContext()
        let nameWhitespace = { (name: String) in
            "The bucket in S3Bucket.fromBucketInfo has the bucket name \(name), which contains whitespace."
        }
        let nameCharacters = { (name: String) in
            "The bucket in S3Bucket.fromBucketInfo has the bucket name \(name), which contains a character other than a "
                + "letter, a digit, a period, a hyphen or an underscore."
        }
        let regionWhitespace = { (region: String) in
            "The bucket \"my-photos\" in S3Bucket.fromBucketInfo has the region \(region), which contains whitespace."
        }
        let regionCharacters = { (region: String) in
            "The bucket \"my-photos\" in S3Bucket.fromBucketInfo has the region \(region), which contains a character "
                + "other than a lowercase letter, a digit or a hyphen."
        }
        let characterSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
        let named = { (name: String) in S3BucketInfo(bucketName: name, region: "eu-west-1") }
        let inRegion = { (region: String) in S3BucketInfo(bucketName: "my-photos", region: region) }
        let cases: [(S3BucketInfo, String, String)] = [
            (named("my-photos\n"), nameWhitespace(#""my-photos\n""#), nameSuggestion),
            (named("my\tphotos"), nameWhitespace(#""my\tphotos""#), nameSuggestion),
            (named("my\u{2028}photos"), nameWhitespace(#""my\u{2028}photos""#), nameSuggestion),
            (named("\u{FEFF}my-photos"), nameCharacters(#""\u{FEFF}my-photos""#), characterSuggestion),
            (named("\u{1B}[31mmy-photos"), nameCharacters(#""\u{1B}[31mmy-photos""#), characterSuggestion),
            (named("caf\u{E9}"), nameCharacters(#""caf\u{E9}""#), characterSuggestion),
            (named("my\"photos"), nameCharacters(#""my\"photos""#), characterSuggestion),
            (named("my\\photos"), nameCharacters(#""my\\photos""#), characterSuggestion),
            (inRegion("eu-west-1\t"), regionWhitespace(#""eu-west-1\t""#), regionSuggestion),
            (inRegion("eu-west-1\r"), regionWhitespace(#""eu-west-1\r""#), regionSuggestion),
            (inRegion("eu-west-\u{2460}"), regionCharacters(#""eu-west-\u{2460}""#), regionSuggestion)
        ]
        for (info, description, suggestion) in cases {
            assertInvalid(.fromBucketInfo(info), in: context, description, suggestion)
        }
        let lineBreakName = #"No bucket named "photos\n" is in AmplifyS3ClientConfiguration.buckets."#
        assertInvalid(.fromOutputs(name: "photos\n"), in: context, lineBreakName, missingNameSuggestion)
    }

    /// For an operation with two buckets, a `fromBucketInfo` bucket's texts name the option it was passed as, so even
    /// an empty name's text says which of the two to fix.
    ///
    /// - Given: `fromBucketInfo` buckets with an empty or blank name, a name with whitespace, an invalid name with an
    ///   invalid region, and an empty region; a `fromOutputs` name that `buckets` doesn't have; `nil` and "archive"
    /// - When:
    ///    - each is resolved as "S3CopyOptions.sourceBucket" and as "S3CopyOptions.destinationBucket", the options of
    ///      copy, and with no option
    /// - Then:
    ///    - each `fromBucketInfo` bucket is `.validation` whose text names its option after "S3Bucket.fromBucketInfo",
    ///      so the two options' texts differ, and with no option has the text the other operations get
    ///    - the missing name's text names only the name, and `nil` and "archive" resolve as without an option
    ///
    func testABucketInfosTextsNameTheOptionItWasPassedAs() throws {
        let context = try makeContext()
        let named = { (name: String) in S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: name, region: "eu-west-1")) }
        let regionless = S3Bucket.fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: ""))
        let characterSuggestion = "Set its S3BucketInfo.bucketName to the bucket's name or an access point alias."
        for option in ["S3CopyOptions.sourceBucket", "S3CopyOptions.destinationBucket", nil] {
            let passedAs = option.map { ", passed as \($0)," } ?? ""
            let subject = "The bucket in S3Bucket.fromBucketInfo\(passedAs)"
            let cases: [(S3Bucket, String, String)] = [
                (named(""), "\(subject) has an empty or blank bucket name.", nameSuggestion),
                (named(" "), "\(subject) has an empty or blank bucket name.", nameSuggestion),
                (named("my photos"), "\(subject) has the bucket name \"my photos\", which contains whitespace.", nameSuggestion),
                (
                    .fromBucketInfo(S3BucketInfo(bucketName: "a/b", region: "EU-WEST-1")),
                    "\(subject) has the bucket name \"a/b\", which contains a character other than a letter, a digit, a "
                        + "period, a hyphen or an underscore.",
                    characterSuggestion
                ),
                (
                    regionless,
                    "The bucket \"my-photos\" in S3Bucket.fromBucketInfo\(passedAs) has an empty or blank region.",
                    regionSuggestion
                ),
                (.fromOutputs(name: "videos"), missingName("videos"), missingNameSuggestion)
            ]
            for (bucket, description, suggestion) in cases {
                assertInvalid(bucket, in: context, passedAs: option, description, suggestion)
            }
            XCTAssertEqual(try context.target(for: nil, passedAs: option), try context.target(for: nil))
            let archive = S3Bucket.fromOutputs(name: "archive")
            XCTAssertEqual(try context.target(for: archive, passedAs: option), try context.target(for: archive))
        }
        assertInvalid(
            named(""),
            in: context,
            passedAs: "S3CopyOptions.sourceBucket",
            "The bucket in S3Bucket.fromBucketInfo, passed as S3CopyOptions.sourceBucket, has an empty or blank bucket name.",
            nameSuggestion
        )
    }

    /// A `fromBucketInfo` bucket is refused exactly when a `buckets` entry with its name and region is, so the two
    /// copies of the rules can't drift apart unnoticed.
    ///
    /// - Given: bucket names and regions that are valid, or invalid in each way the rules check; and names and regions
    ///   with a line break, a tab, an accented letter, an invisible character, a line separator or a quote
    /// - When:
    ///    - each pair is resolved as a `fromBucketInfo` bucket, and checked as the `buckets` entry "photos"
    /// - Then:
    ///    - both accept it, or both are `.validation` with the same suggestion; for names and regions of printable
    ///      ASCII, the texts also match from " has " on, after each one's subject
    ///
    func testABucketInfoIsCheckedAsABucketsEntryIs() throws {
        let context = try makeContext()
        let names = [
            "my-photos", "My.Legacy_Bucket", "abc", String(repeating: "a", count: 255), "", "   ", "my photos", "a/b",
            "bucket?x", "arn:aws:s3:::my-photos", "ab", String(repeating: "a", count: 256)
        ]
        let regions = ["eu-west-1", "", "   ", "eu west 1", "eu-west-1.example.com", "EU-WEST-1", "eu_west_1"]
        let unusualNames = [" \n", "my-photos\n", "caf\u{E9}", "\u{FEFF}my-photos", "my\u{2028}photos", "my\"photos"]
        let unusualRegions = ["\t", "eu-west-1\t", "eu-west-\u{2460}"]
        var pairs = names.flatMap { name in regions.map { (name, $0, true) } }
        pairs += unusualNames.map { ($0, "eu-west-1", false) } + unusualRegions.map { ("my-photos", $0, false) }
        for (name, region, comparesTexts) in pairs {
            let info = S3BucketInfo(bucketName: name, region: region)
            let resolved = Result { try context.target(for: .fromBucketInfo(info)) }
            let configured = Result {
                try ClientSettings(
                    configuration: AmplifyS3ClientConfiguration(
                        region: "us-east-1",
                        bucket: "my-app-bucket",
                        buckets: ["photos": info]
                    ),
                    options: AmplifyS3ClientOptions()
                )
            }
            switch (resolved, configured) {
            case (.success, .success):
                continue
            case (.failure(let resolvedError as S3Error), .failure(let configuredError as S3Error)):
                XCTAssertEqual(resolvedError.caseName, "validation", "\(info)")
                XCTAssertEqual(configuredError.caseName, "validation", "\(info)")
                XCTAssertEqual(resolvedError.recoverySuggestion, configuredError.recoverySuggestion, "\(info)")
                if comparesTexts {
                    XCTAssertEqual(
                        predicate(of: resolvedError.errorDescription),
                        predicate(of: configuredError.errorDescription),
                        "\(info)"
                    )
                }
            default:
                XCTFail("\(info): fromBucketInfo gives \(resolved), a buckets entry \(configured)")
            }
        }
    }

    /// A configured bucket's target has its configured scope however it is named, so its transfers share that scope's
    /// coordinator; each scope carries the client's `cacheIdentifier`, and converts back to the target.
    ///
    /// - Given: two clients whose default bucket is "my-app-bucket" in us-east-1, with "app", "photos" and "archive"
    ///   in `buckets`: one with no `cacheIdentifier`, and one with "user-a"
    /// - When:
    ///    - on each client, `nil`, the three `buckets` names, and a `fromBucketInfo` with the "archive" entry's bucket
    ///      name and region are resolved; so are a `fromBucketInfo` bucket that isn't configured, and one with the
    ///      "photos" entry's bucket name in another region
    /// - Then:
    ///    - on each client, the first five targets' scopes are among its configured scopes and the last two's aren't,
    ///      every scope has the client's `cacheIdentifier`, and each scope converts back to its target
    ///    - "user-a"'s scope for each target is not the other client's, nor among that client's configured scopes
    ///
    func testATargetsScopeIsTheConfiguredScopeOfItsBucket() throws {
        let shared = try makeContext()
        let userA = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(cacheIdentifier: "user-a")
        ).core.context
        let configured: [S3Bucket?] = [
            nil,
            .fromOutputs(name: "app"),
            .fromOutputs(name: "photos"),
            .fromOutputs(name: "archive"),
            .fromBucketInfo(S3BucketInfo(bucketName: "my-archive", region: "eu-west-1"))
        ]
        let unconfigured: [S3Bucket?] = [
            .fromBucketInfo(S3BucketInfo(bucketName: "my-other-bucket", region: "us-east-1")),
            .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1"))
        ]
        let contexts: [(ServiceContext, String?)] = [(shared, nil), (userA, "user-a")]
        for (context, cacheIdentifier) in contexts {
            let scopes = context.settings.configuredScopes
            for (buckets, isConfigured) in [(configured, true), (unconfigured, false)] {
                for bucket in buckets {
                    let target = try context.target(for: bucket)
                    let scope = context.scope(of: target)
                    XCTAssertEqual(scopes.contains(scope), isConfigured, "\(scope)")
                    XCTAssertEqual(scope.cacheIdentifier, cacheIdentifier, "\(scope)")
                    XCTAssertEqual(scope.target, target, "\(scope)")
                }
            }
        }
        for bucket in configured + unconfigured {
            let scope = try userA.scope(of: shared.target(for: bucket))
            XCTAssertNotEqual(scope, try shared.scope(of: shared.target(for: bucket)), "\(scope)")
            XCTAssertFalse(shared.settings.configuredScopes.contains(scope), "\(scope)")
        }
    }

    /// The default region's client is `s3Client`, whichever bucket resolves to that region.
    ///
    /// - Given: a client whose default bucket is in us-east-1
    /// - When:
    ///    - the SDK client is looked up for `nil`, the "photos" entry, and a `fromBucketInfo` bucket, all in us-east-1
    /// - Then:
    ///    - each lookup returns the `s3Client` instance
    ///
    func testTheDefaultRegionUsesS3Client() throws {
        let client = try AmplifyS3Client.test(configuration: configuration)
        let context = client.core.context
        let buckets: [S3Bucket?] = [
            nil,
            .fromOutputs(name: "photos"),
            .fromBucketInfo(S3BucketInfo(bucketName: "my-other-bucket", region: "us-east-1"))
        ]
        for bucket in buckets {
            XCTAssertTrue(try context.client(for: context.target(for: bucket)) === client.s3Client)
        }
    }

    /// Another region gets one cached client, which its buckets share.
    ///
    /// - Given: a client whose default bucket is in us-east-1
    /// - When:
    ///    - the SDK client is looked up twice for a `fromBucketInfo` bucket in eu-west-1, and once for the "archive"
    ///      entry in eu-west-1
    /// - Then:
    ///    - the lookups return one instance, other than `s3Client`, configured for eu-west-1 without acceleration
    ///
    func testAnotherRegionGetsItsOwnCachedClient() throws {
        let client = try AmplifyS3Client.test(configuration: configuration)
        let context = client.core.context
        let photos = try context.target(for: .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")))
        let regional = context.client(for: photos)
        XCTAssertTrue(context.client(for: photos) === regional)
        XCTAssertTrue(try context.client(for: context.target(for: .fromOutputs(name: "archive"))) === regional)
        XCTAssertFalse(regional === client.s3Client)
        let regionalConfig = try XCTUnwrap(regional as? S3Client).config
        XCTAssertEqual(regionalConfig.region, "eu-west-1")
        XCTAssertNotEqual(regionalConfig.accelerate, true)
    }

    /// SDK clients are never accelerated: `useAccelerateEndpoint` applies only to presigned requests.
    ///
    /// - Given: a client created with `useAccelerateEndpoint` on, whose default bucket is in us-east-1
    /// - When:
    ///    - the SDK client is looked up for `nil`, and for the "archive" entry in eu-west-1
    /// - Then:
    ///    - `nil` gets the `s3Client` instance, and "archive" a client configured for eu-west-1 without acceleration
    ///
    func testSDKClientsIgnoreUseAccelerateEndpoint() throws {
        let client = try AmplifyS3Client.test(
            configuration: configuration,
            options: AmplifyS3ClientOptions(useAccelerateEndpoint: true)
        )
        let context = client.core.context
        XCTAssertTrue(try context.client(for: context.target(for: nil)) === client.s3Client)
        let archive = try context.client(for: context.target(for: .fromOutputs(name: "archive")))
        let archiveConfig = try XCTUnwrap(archive as? S3Client).config
        XCTAssertEqual(archiveConfig.region, "eu-west-1")
        XCTAssertNotEqual(archiveConfig.accelerate, true)
    }

    /// A request through a resolved client goes to the bucket in the target's region, signed for that region.
    ///
    /// - Given: a client whose HTTP engine records requests and answers each with 200
    /// - When:
    ///    - a HeadObject is sent through the resolved client for a `fromBucketInfo` bucket in eu-west-1, for the
    ///      "archive" entry in eu-west-1, and for `nil`
    /// - Then:
    ///    - the requests go to each bucket's host in eu-west-1, eu-west-1 and us-east-1, each signed for its region
    ///
    func testARequestGoesToTheTargetsRegion() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let context = try AmplifyS3Client.test(configuration: configuration, dependencies: .test(engine: engine)).core.context
        let buckets: [S3Bucket?] = [
            .fromBucketInfo(S3BucketInfo(bucketName: "my-photos", region: "eu-west-1")),
            .fromOutputs(name: "archive"),
            nil
        ]
        for bucket in buckets {
            let target = try context.target(for: bucket)
            _ = try await context.client(for: target).headObject(input: HeadObjectInput(bucket: target.bucketName, key: "a.txt"))
        }

        let requests = engine.requests
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-photos.s3.eu-west-1.amazonaws.com/a.txt",
            "https://my-archive.s3.eu-west-1.amazonaws.com/a.txt",
            "https://my-app-bucket.s3.us-east-1.amazonaws.com/a.txt"
        ])
        for (request, region) in zip(requests, ["eu-west-1", "eu-west-1", "us-east-1"]) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/\(region)/s3/aws4_request"), authorization)
        }
    }

    /// A default region other than us-east-1 is where `nil` goes, through `s3Client`.
    ///
    /// - Given: a client whose default bucket is "my-app-bucket" in eu-central-1, and whose HTTP engine records
    ///   requests and answers each with 200
    /// - When:
    ///    - a `nil` bucket is resolved, and a HeadObject is sent through its SDK client
    /// - Then:
    ///    - the target is "my-app-bucket" in eu-central-1, the SDK client is the `s3Client` instance, and the request
    ///      goes to the bucket's host in eu-central-1, signed for eu-central-1
    ///
    func testADefaultRegionOtherThanUSEast1IsUsed() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let client = try AmplifyS3Client.test(
            configuration: AmplifyS3ClientConfiguration(region: "eu-central-1", bucket: "my-app-bucket"),
            dependencies: .test(engine: engine)
        )
        let context = client.core.context
        let target = try context.target(for: nil)
        XCTAssertEqual(target, BucketTarget(bucketName: "my-app-bucket", region: "eu-central-1"))
        let regional = context.client(for: target)
        XCTAssertTrue(regional === client.s3Client)

        _ = try await regional.headObject(input: HeadObjectInput(bucket: target.bucketName, key: "a.txt"))
        let requests = engine.requests
        XCTAssertEqual(requests.map { $0.destination.url?.absoluteString }, [
            "https://my-app-bucket.s3.eu-central-1.amazonaws.com/a.txt"
        ])
        let authorization = requests.first?.headers.value(for: "Authorization") ?? ""
        XCTAssertTrue(authorization.contains("/eu-central-1/s3/aws4_request"), authorization)
    }

    // MARK: - Helpers

    /// The context of a test client with `configuration`.
    private func makeContext() throws -> ServiceContext {
        try AmplifyS3Client.test(configuration: configuration).core.context
    }

    /// A bucket check's text from " has " on, without the subject that says which bucket it is.
    private func predicate(of description: String) -> Substring {
        description.range(of: " has ").map { description[$0.lowerBound...] } ?? Substring(description)
    }

    /// The description of a `fromOutputs` name that `buckets` does not have.
    private func missingName(_ name: String) -> String {
        "No bucket named \"\(name)\" is in AmplifyS3ClientConfiguration.buckets."
    }

    /// Fails unless resolving `bucket`, passed as `option`, is `.validation` with `description` and `suggestion`, and
    /// no error underneath.
    private func assertInvalid(
        _ bucket: S3Bucket,
        in context: ServiceContext,
        passedAs option: String? = nil,
        _ description: String,
        _ suggestion: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try context.target(for: bucket, passedAs: option), file: file, line: line) { error in
            let expected = ExpectedS3Error(caseName: "validation", description: description, suggestion: suggestion)
            assertS3Error(error, expected, file: file, line: line)
            XCTAssertNil((error as? S3Error)?.underlyingError, file: file, line: line)
        }
    }
}
