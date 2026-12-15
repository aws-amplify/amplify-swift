//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

// Decoding of the `storage` section of a Gen2 `amplify_outputs.json`. Gen1 `amplifyconfiguration.json` is not accepted.
// Checked against schema versions 1 to 1.5. Like V2, it ignores `version`'s value: recheck if a later schema changes `buckets`.

extension AmplifyS3ClientConfiguration {

    /// Parses an `amplify_outputs` document. Separate from `init(from:bundle:)` so it can be tested without a bundle.
    init(outputsData data: Data, resourceName: String) throws {
        let reader = OutputsReader(resourceName: resourceName)
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw reader.error("is not a valid JSON object", underlying: error)
        }
        guard let json = object as? [String: Any] else {
            throw reader.error("is not a valid JSON object")
        }
        // A Gen1 file has top-level `UserAgent` and `Version` keys, and no Gen2 `version`.
        if json["version"] == nil, json["UserAgent"] != nil || json["Version"] != nil {
            throw Self.gen1ConfigurationUnsupported(resourceName)
        }
        guard let rawStorage = json["storage"], !(rawStorage is NSNull) else {
            throw S3Error.configuration(
                "\(resourceName).json has no \"storage\" section.",
                "Add storage to your backend and regenerate \(resourceName).json."
            )
        }
        guard let storage = rawStorage as? [String: Any] else {
            throw reader.error("has an invalid \"storage\" section")
        }
        // A file without `version` that nests storage under `plugins` is Gen1; a Gen2 file gets the missing-key error.
        if json["version"] == nil, storage["plugins"] is [String: Any], storage["aws_region"] == nil, storage["bucket_name"] == nil {
            throw Self.gen1ConfigurationUnsupported(resourceName)
        }
        let region = try reader.string("aws_region", in: storage, at: "storage")
        let bucket = try reader.string("bucket_name", in: storage, at: "storage")
        let buckets = try reader.buckets(storage["buckets"])
        self.init(region: region, bucket: bucket, buckets: buckets)
    }

    /// The refusal of a Gen1 `amplifyconfiguration.json`, which the client does not read.
    static func gen1ConfigurationUnsupported(_ resourceName: String) -> S3Error {
        let file = resourceName == "amplifyconfiguration"
            ? "amplifyconfiguration.json"
            : "\(resourceName).json (an amplifyconfiguration.json)"
        return .configuration(
            "\(file) is a Gen1 configuration, which AmplifyS3Client does not support.",
            "Use the Gen2 amplify_outputs.json from your Amplify backend, or build an AmplifyS3ClientConfiguration in code."
        )
    }
}

/// Reads required values so that each error names the failing key, in the file's spelling.
private struct OutputsReader {
    let resourceName: String

    /// A blank value is empty. One with whitespace is invalid unless `allowsWhitespace`, as no region or bucket name has any.
    func string(_ key: String, in object: [String: Any], at path: String, allowsWhitespace: Bool = false) throws -> String {
        let keyPath = "\(path).\(key)"
        guard let raw = object[key], !(raw is NSNull) else {
            throw error("is missing \"\(keyPath)\"")
        }
        guard let value = raw as? String else {
            throw error("has an invalid \"\(keyPath)\"")
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw error("has an empty \"\(keyPath)\"")
        }
        guard allowsWhitespace || value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw error("has an invalid \"\(keyPath)\"")
        }
        return value
    }

    /// Every entry of `storage.buckets`, keyed by name. Unknown keys, such as `paths`, are ignored.
    func buckets(_ raw: Any?) throws -> [String: S3BucketInfo] {
        guard let raw, !(raw is NSNull) else {
            return [:]
        }
        guard let entries = raw as? [Any] else {
            throw error("has an invalid \"storage.buckets\"")
        }
        var buckets: [String: S3BucketInfo] = [:]
        for (index, entry) in entries.enumerated() {
            let path = "storage.buckets[\(index)]"
            guard let object = entry as? [String: Any] else {
                throw error("has an invalid \"\(path)\"")
            }
            // `defineStorage` allows spaces in a friendly name.
            let name = try string("name", in: object, at: path, allowsWhitespace: true)
            let bucket = try S3BucketInfo(
                bucketName: string("bucket_name", in: object, at: path),
                region: string("aws_region", in: object, at: path)
            )
            // An identical repeat is harmless; a different bucket under one name makes `fromOutputs(name:)` ambiguous.
            if let existing = buckets[name] {
                guard existing == bucket else {
                    throw S3Error.configuration(
                        "\(resourceName).json has two buckets named \"\(name)\" in \"storage.buckets\".",
                        "Give each entry in storage.buckets its own name (check any backend.addOutput that adds buckets), " +
                            "or build an AmplifyS3ClientConfiguration in code."
                    )
                }
                continue
            }
            buckets[name] = bucket
        }
        return buckets
    }

    func error(_ problem: String, underlying: Error? = nil) -> S3Error {
        .configuration(
            "\(resourceName).json \(problem).",
            "Regenerate \(resourceName).json from your Amplify backend.",
            underlying
        )
    }
}
