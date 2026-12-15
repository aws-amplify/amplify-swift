//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The bucket and region a client targets by default, and the buckets `S3Bucket.fromOutputs(name:)` names.
@_spi(AmplifyExperimental)
public struct AmplifyS3ClientConfiguration: Sendable, Equatable {
    /// The default bucket's region, such as "us-east-1": lowercase letters, digits and hyphens.
    public var region: String
    /// The default bucket's name: 3 to 255 letters, digits, periods, hyphens and underscores, as a bucket name or an
    /// access point alias has; an access point ARN is refused.
    public var bucket: String
    /// The buckets `S3Bucket.fromOutputs(name:)` can name, keyed by their `amplify_outputs` friendly name. A file from
    /// `defineStorage` with `@aws-amplify/backend-storage` 1.1.0 or later lists the default bucket here too.
    public var buckets: [String: S3BucketInfo]

    public init(region: String, bucket: String, buckets: [String: S3BucketInfo] = [:]) {
        self.region = region
        self.bucket = bucket
        self.buckets = buckets
    }

    /// Reads the `storage` section of a Gen2 `amplify_outputs` JSON resource. A Gen1 `amplifyconfiguration.json` or
    /// `awsconfiguration.json` is refused with an error that says so.
    ///
    /// - Parameters:
    ///   - resource: The file name **without** its `.json` extension: `"amplify_outputs"` for `amplify_outputs.json`,
    ///     `"amplify_outputs.staging"` for `amplify_outputs.staging.json`, and `"test/amplify_outputs"` for the one in a
    ///     `test` folder of the bundle, which a folder reference or a SwiftPM `.copy` of the folder keeps and an Xcode
    ///     group doesn't.
    ///   - bundle: The bundle containing it.
    /// - Throws: `S3Error.configuration` naming the problem: a name that is empty, has whitespace at either end or ends
    ///   in `.json`, a missing or unreadable file, a document that is not a JSON object, a Gen1 configuration, a
    ///   missing `storage` section, a missing, empty or invalid key (a blank value is empty, and a region or bucket
    ///   name with whitespace is invalid), or two different buckets with one name.
    public init(from resource: String = "amplify_outputs", bundle: Bundle = .main) throws {
        let trimmed = resource.trimmingCharacters(in: .whitespacesAndNewlines)
        // `Bundle` takes an empty name as "any", and would return the first `.json` file in the bundle.
        guard !trimmed.isEmpty else {
            throw S3Error.configuration(
                "The resource name is empty.",
                "Pass the file name without .json, e.g. \"amplify_outputs\"."
            )
        }
        // Refused rather than trimmed, like a ".json" name, so a call never loads a file other than the one it named.
        guard resource == trimmed else {
            let path = trimmed as NSString
            let suggested = path.pathExtension.lowercased() == "json" ? path.deletingPathExtension : trimmed
            throw S3Error.configuration(
                "Resource name \(resource.debugDescription) must not start or end with whitespace.",
                "Pass the file name without the whitespace, e.g. \"\(suggested)\"."
            )
        }
        // A name ending in ".json" would look for "amplify_outputs.json.json"; any other dot is part of the name.
        let name = resource as NSString
        guard name.pathExtension.lowercased() != "json" else {
            throw S3Error.configuration(
                "Resource name \"\(resource)\" must not include the .json extension.",
                "Pass the file name without .json, e.g. \"\(name.deletingPathExtension)\"."
            )
        }
        guard let url = bundle.url(forResource: resource, withExtension: "json") else {
            // Named, since the main bundle of an app extension is the extension's, not the app's.
            let bundleName = bundle.bundleURL.lastPathComponent
            var suggestion = "Add \(resource).json to the target that builds \(bundleName), or pass the bundle that holds it."
            // A group in Xcode copies a file to the bundle's top level, where a name with a folder doesn't find it.
            let folder = name.deletingLastPathComponent
            if !folder.isEmpty {
                suggestion += " The bundle must keep the \(folder) folder: a folder reference or a SwiftPM .copy of the " +
                    "folder does, an Xcode group doesn't."
            }
            throw S3Error.configuration("\(resource).json was not found in \(bundleName).", suggestion)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw S3Error.configuration(
                "\(resource).json could not be read.",
                "Ensure the file is present and readable.",
                error
            )
        }
        try self.init(outputsData: data, resourceName: resource)
    }
}
