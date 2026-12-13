//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Copies an object on the server side, keeping its content type and metadata.
    ///
    /// It makes one CopyObject call, through the SDK client for the destination bucket's region, never with Transfer
    /// Acceleration, which S3 does not offer for a copy between regions. S3 reads the source itself, so no data passes
    /// through the device, and the source bucket's region is not used: a copy between regions is one request too. After
    /// `close()` it throws at once; otherwise the buckets are checked first, the source's and then the destination's,
    /// then the paths in the same order, and then whether they name the same object, so an invalid one sends nothing,
    /// and the identity ID provider is asked once for both `fromIdentityID` paths. An invalid path's error starts with
    /// the argument it was passed as, "source: " or "destination: ", never its key.
    ///
    /// S3 copies the source's current version, if it is 5 GiB (5,368,709,120 bytes) or less, and refuses a larger one:
    /// `copy` makes one CopyObject request and does not copy in parts, so a larger source needs UploadPartCopy through
    /// `s3Client`. Like an upload, the copy replaces an object at the destination key, but `copy` refuses a copy onto
    /// the source itself, the same bucket name and key byte for byte, without sending it, since S3 copies an object
    /// onto itself only to change its metadata, storage class or encryption, which `copy` does not do. A bucket given
    /// as an access point ARN is refused with `S3Error.validation`, as in every API; to copy through an access point,
    /// name it by its alias.
    ///
    /// The copy keeps the source's content type and metadata, but not its storage class or encryption: S3 encrypts it
    /// as the destination bucket's default encryption says. `copy` sends no encryption header, so a destination bucket
    /// whose policy requires one refuses every copy with `S3Error.accessDenied`. In a general purpose bucket, S3 stores
    /// the copy in S3 Standard with a private access control list, and copies the source's tags and annotations too.
    /// Copying them needs s3:GetObjectTagging and s3:GetObjectAnnotation on the source, and s3:PutObjectTagging and
    /// s3:PutObjectAnnotation on the copy, which Amplify's storage access rules do not grant, and S3 bills each
    /// annotation it copies as a PUT request. A directory bucket stores the copy in the bucket's storage class and
    /// holds no annotations, and S3 refuses to copy a tagged source into one.
    ///
    /// For a copy without the source's tags or annotations, or with an encryption of its own, call CopyObject through
    /// `s3Client`, with `taggingDirective: .replace`, `annotationDirective: .exclude` or the encryption fields.
    ///
    /// - Parameters:
    ///   - source: The key of the object to copy, or a resolver that builds it from the identity ID.
    ///   - destination: The key of the copy, or a resolver that builds it from the identity ID.
    ///   - options: The source's and the destination's buckets, when they are not `clientConfiguration.bucket`.
    /// - Returns: The copy, with its key as `path`, and the last-modified date, ETag and version ID S3 returns for it.
    ///   `eTag` is as S3 sends it, quotes included, and always set; a copy is stored in one part, so the copy of a
    ///   multipart upload has another ETag than its source. `versionID` is the copy's version ID, not the source's,
    ///   when the destination bucket has versioning on, "null" when its versioning is suspended, and `nil` without
    ///   versioning. S3 returns nothing else about the copy, so `size` and `contentType` are `nil` and `metadata` is
    ///   empty; `getProperties` reads them.
    /// - Throws: `S3Error.notFound` if the source object or either bucket does not exist; `S3Error.accessDenied` if the
    ///   credentials may not read the source or write the destination, or, for a tagged or annotated source, read its
    ///   tags or annotations or write them on the copy, or when the destination bucket's policy requires an encryption
    ///   header, and also for a missing source when they may not list its bucket; `S3Error.service` for an archived
    ///   source, one larger than 5 GiB, or a tagged source copied to a directory bucket; `S3Error.validation` for a
    ///   source and destination with the same bucket name and key, a key that is empty, starts with "/" or is longer
    ///   than 1,024 bytes in UTF-8, a `fromOutputs` name that `buckets` does not have, or a `fromBucketInfo` bucket
    ///   whose name or region is not valid; `S3Error.configuration` after `close()`, for a `fromIdentityID` path on a
    ///   client without an identity ID provider, or for a destination region, bucket or `configureClient` endpoint
    ///   setting that S3's endpoint rules refuse, such as a region that is not a valid DNS name; `S3Error.credentials`
    ///   if the credentials provider or the identity ID provider fails; `S3Error.unknown` if S3 answers without the
    ///   copy's ETag, as an empty 200 would: the copy may not have been made, so keep the source; `S3Error.service` or
    ///   `S3Error.unknown` for other failures; `CancellationError` if the task is cancelled before the request is sent,
    ///   or before it fails. A request that succeeds after a cancel returns the item, since S3 made the copy.
    @discardableResult
    func copy(source: S3Path, destination: S3Path, options: S3CopyOptions = S3CopyOptions()) async throws -> S3Item {
        try core.checkOpen()
        let context = core.context
        let sourceTarget = try context.target(for: options.sourceBucket, passedAs: "S3CopyOptions.sourceBucket")
        let destinationTarget = try context.target(
            for: options.destinationBucket,
            passedAs: "S3CopyOptions.destinationBucket"
        )
        // One resolver for both paths, so the identity ID provider is asked once.
        var paths = context.pathResolver()
        let sourceKey = try await Self.key(for: source, passedAs: "source", with: &paths)
        let destinationKey = try await Self.key(for: destination, passedAs: "destination", with: &paths)
        // Bytes, not String ==, which equates NFC and NFD keys that S3 keeps apart.
        if sourceTarget.bucketName.utf8.elementsEqual(destinationTarget.bucketName.utf8),
           sourceKey.utf8.elementsEqual(destinationKey.utf8) {
            throw S3Error.validation(
                "The source and the destination are the same object.",
                "Copy to another key or bucket. S3 copies an object onto itself only to change its metadata, storage class "
                    + "or encryption, which copy does not do."
            )
        }
        let input = CopyObjectInput(
            bucket: destinationTarget.bucketName,
            copySource: Self.copySource(bucket: sourceTarget.bucketName, key: sourceKey),
            key: destinationKey,
            metadataDirective: .copy
        )
        do {
            // Read inside perform, so an answer without the copy's ETag is logged, and after a cancel is the cancel.
            return try await core.perform("copy the object") {
                let output = try await context.client(for: destinationTarget).copyObject(input: input)
                // Every copy has an ETag; the SDK reads an empty body, or a non-Error root, as a result without one.
                guard let result = output.copyObjectResult, let eTag = result.eTag, !eTag.isEmpty else {
                    throw S3Error.unknown(
                        "S3's copy response has no ETag, so the copy may not have been made.",
                        S3ErrorMapper.Text.retry
                    )
                }
                return S3Item(
                    path: destinationKey,
                    lastModified: result.lastModified,
                    eTag: eTag,
                    versionID: output.versionId
                )
            }
        } catch let error as S3Error {
            throw Self.copyError(error)
        }
    }
}

private extension AmplifyS3Client {
    /// `error` with copy's own texts where the mapper's speak of one object: a missing key can only be the source, a
    /// missing bucket either bucket, and a denial is about reading the source or writing the destination. A source over
    /// CopyObject's limit gets a text of its own; S3's message is matched for it, never shown.
    static func copyError(_ error: S3Error) -> S3Error {
        guard let details = error.responseDetails else {
            return error
        }
        switch (error, details.errorCode) {
        case (.service(_, _, let underlying), "InvalidRequest"?)
            where details.message?.contains("copy source is larger than the maximum allowable size") == true:
            return .service(
                "The source object is larger than 5 GiB, the most one CopyObject request copies. \(details.summary)",
                "Copy an object of up to 5 GiB (5,368,709,120 bytes) with copy, which makes one CopyObject request and "
                    + "does not copy in parts; copy a larger one with UploadPartCopy through s3Client.",
                underlying
            )
        case (.notFound(_, _, let underlying), "NoSuchKey"?):
            return .notFound(
                "The source object does not exist. \(details.summary)",
                "Check the source path, and that the object is in the source bucket.",
                underlying
            )
        case (.notFound(_, _, let underlying), "NoSuchBucket"?):
            return .notFound(
                "The source bucket or the destination bucket does not exist. \(details.summary)",
                "Check both buckets' names, in AmplifyS3ClientConfiguration or in the S3Bucket passed as "
                    + "S3CopyOptions.sourceBucket or S3CopyOptions.destinationBucket.",
                underlying
            )
        case (.accessDenied(let description, _, let underlying), "AccessDenied"?):
            return .accessDenied(
                description,
                "Check that the IAM policy of the credentials, and the buckets' policies, allow reading the source and "
                    + "writing the destination, and, for a tagged or annotated source, reading its tags or annotations "
                    + "and writing them on the copy. S3 also answers 403 for a source that does not exist when the "
                    + "credentials cannot list its bucket.",
                underlying
            )
        default:
            return error
        }
    }

    /// `path`'s key; a `.validation` description starts with the argument `path` was passed as and ": ", such as
    /// "source: ", since the resolver's texts don't say which path they are about.
    static func key(for path: S3Path, passedAs argument: String, with paths: inout PathResolver) async throws -> String {
        do {
            return try await paths.key(for: path)
        } catch S3Error.validation(let description, let suggestion, let underlying) {
            throw S3Error.validation("\(argument): \(description)", suggestion, underlying)
        }
    }

    /// The uppercase hexadecimal digits of a percent escape.
    static let hexDigits = Array("0123456789ABCDEF".utf8)

    /// The `x-amz-copy-source` value: the bucket, "/", and the key's UTF-8 with every byte escaped but RFC 3986's
    /// unreserved characters and "/". S3 URL-decodes the header and the SDK sends it as given, so unescaped, a "%" in
    /// the key would start an escape and a "?" the version ID; "+" is escaped too, so no decoder reads it as a space.
    /// The bucket checks allow only letters, digits, '.', '-' and '_' in a bucket's name, so the bucket goes as given;
    /// an access point ARN is refused before this.
    static func copySource(bucket: String, key: String) -> String {
        var encoded = Array(bucket.utf8)
        encoded.append(UInt8(ascii: "/"))
        for byte in key.utf8 {
            switch byte {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "a") ... UInt8(ascii: "z"),
                 UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                 UInt8(ascii: "~"), UInt8(ascii: "/"):
                encoded.append(byte)
            default:
                encoded += [UInt8(ascii: "%"), hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0xf)]]
            }
        }
        // Valid UTF-8: the bucket's, then ASCII, so nothing is replaced.
        return String(decoding: encoded, as: UTF8.self)
    }
}
