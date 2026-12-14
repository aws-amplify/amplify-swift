//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The SDK calls only a multipart upload found in the store makes, as it checks its parts against S3's (§5.9, step 6).
extension TransferCoordinator {
    /// Lists every part S3 has of the upload, a page at a time, until a page says it is the last, repeats its marker, or
    /// `maximumListPartsPages` pages have come.
    nonisolated static func listParts(
        _ request: MultipartUploadMachine.ListPartsRequest,
        for id: TransferID,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            var listed: [MultipartUploadMachine.ListedPart] = []
            var marker: String?
            for _ in 0 ..< MultipartEffect.maximumListPartsPages {
                let page = try await ClientCore.perform(MultipartEffect.listPartsAction) {
                    try await context.client(for: request.target).listParts(input: request.input(after: marker))
                }
                listed += (page.parts ?? []).compactMap(MultipartUploadMachine.ListedPart.init)
                guard page.isTruncated == true, let next = page.nextPartNumberMarker, next != marker else {
                    break
                }
                marker = next
            }
            return .multipart(.partsListed(id, listed))
        } catch {
            return .multipart(.listPartsFailed(id, error))
        }
    }

    /// Reads the headers of the object the upload would have made.
    nonisolated static func head(
        _ request: MultipartUploadMachine.HeadRequest,
        for id: TransferID,
        with context: ServiceContext
    ) async -> EffectOutcome {
        do {
            let output = try await ClientCore.perform(MultipartEffect.headAction) {
                try await context.client(for: request.target).headObject(input: request.input)
            }
            let object = MultipartUploadMachine.HeadedObject(
                eTag: output.eTag,
                versionId: output.versionId,
                size: output.contentLength.map(Int64.init),
                lastModified: output.lastModified
            )
            return .multipart(.headed(id, object))
        } catch {
            return .multipart(.headFailed(id, error))
        }
    }
}
