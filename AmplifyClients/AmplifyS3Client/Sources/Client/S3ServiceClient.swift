//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation

/// The S3 calls the client makes through the SDK. `S3Client` conforms; tests script them.
protocol S3ServiceClient: AnyObject, Sendable {
    func headObject(input: HeadObjectInput) async throws -> HeadObjectOutput
    func listObjectsV2(input: ListObjectsV2Input) async throws -> ListObjectsV2Output
    func deleteObject(input: DeleteObjectInput) async throws -> DeleteObjectOutput
    func deleteObjects(input: DeleteObjectsInput) async throws -> DeleteObjectsOutput
    func copyObject(input: CopyObjectInput) async throws -> CopyObjectOutput
    func createMultipartUpload(input: CreateMultipartUploadInput) async throws -> CreateMultipartUploadOutput
    func completeMultipartUpload(input: CompleteMultipartUploadInput) async throws -> CompleteMultipartUploadOutput
    func abortMultipartUpload(input: AbortMultipartUploadInput) async throws -> AbortMultipartUploadOutput
    func listParts(input: ListPartsInput) async throws -> ListPartsOutput
    func presignedURLForGetObject(input: GetObjectInput, expiration: TimeInterval) async throws -> URL
    func presignedURLForPutObject(input: PutObjectInput, expiration: TimeInterval) async throws -> URL
    func presignedURLForUploadPart(input: UploadPartInput, expiration: TimeInterval) async throws -> URL
}

extension S3Client: S3ServiceClient {}
