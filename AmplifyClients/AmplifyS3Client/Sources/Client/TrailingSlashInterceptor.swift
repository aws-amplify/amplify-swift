//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import ClientRuntime
import class SmithyHTTPAPI.HTTPRequest
import class SmithyHTTPAPI.HTTPResponse

/// Adds `TrailingSlashInterceptor` to every SDK operation.
struct TrailingSlashInterceptorProvider: HttpInterceptorProvider, Sendable {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> {
        TrailingSlashInterceptor<InputType, OutputType>()
    }
}

/// Puts back the trailing "/" of a key that the SDK drops from the request's path, before each attempt is signed and
/// before a URL is presigned.
///
/// It acts only on a path that ends with the key's path, as the SDK encodes it, short of its last "/", so it does
/// nothing for an SDK that keeps the "/".
struct TrailingSlashInterceptor<InputType, OutputType>: Interceptor {
    typealias RequestType = HTTPRequest
    typealias ResponseType = HTTPResponse

    func modifyBeforeSigning(context: some MutableRequest<InputType, HTTPRequest>) async throws {
        guard let key = (context.getInput() as? any KeyInURLPath)?.key, key.hasSuffix("/") else {
            return
        }
        let request = context.getRequest()
        let keyPath = "/" + key.urlPercentEncoding(encodeForwardSlash: false)
        // The SDK joins the endpoint's path and the key's with a call that drops one trailing "/" (aws-sdk-swift#2083).
        let path = request.path + "/"
        guard !request.path.hasSuffix(keyPath), path.hasSuffix(keyPath) else {
            return
        }
        // The signer reads a path that starts with "//" as a host and sends it empty, so that one stays as it is.
        guard !path.hasPrefix("//") else {
            return
        }
        context.updateRequest(updated: request.toBuilder().withPath(path).build())
    }
}

/// An SDK input whose request carries `key` in its URL path.
protocol KeyInURLPath {
    var key: String? { get }
}

// Every S3 input that has a key carries it in its path.
extension AbortMultipartUploadInput: KeyInURLPath {}
extension CompleteMultipartUploadInput: KeyInURLPath {}
extension CopyObjectInput: KeyInURLPath {}
extension CreateMultipartUploadInput: KeyInURLPath {}
extension DeleteObjectAnnotationInput: KeyInURLPath {}
extension DeleteObjectInput: KeyInURLPath {}
extension DeleteObjectTaggingInput: KeyInURLPath {}
extension GetObjectAclInput: KeyInURLPath {}
extension GetObjectAnnotationInput: KeyInURLPath {}
extension GetObjectAttributesInput: KeyInURLPath {}
extension GetObjectInput: KeyInURLPath {}
extension GetObjectLegalHoldInput: KeyInURLPath {}
extension GetObjectRetentionInput: KeyInURLPath {}
extension GetObjectTaggingInput: KeyInURLPath {}
extension GetObjectTorrentInput: KeyInURLPath {}
extension HeadObjectInput: KeyInURLPath {}
extension ListObjectAnnotationsInput: KeyInURLPath {}
extension ListPartsInput: KeyInURLPath {}
extension PutObjectAclInput: KeyInURLPath {}
extension PutObjectAnnotationInput: KeyInURLPath {}
extension PutObjectInput: KeyInURLPath {}
extension PutObjectLegalHoldInput: KeyInURLPath {}
extension PutObjectRetentionInput: KeyInURLPath {}
extension PutObjectTaggingInput: KeyInURLPath {}
extension RenameObjectInput: KeyInURLPath {}
extension RestoreObjectInput: KeyInURLPath {}
extension SelectObjectContentInput: KeyInURLPath {}
extension UpdateObjectEncryptionInput: KeyInURLPath {}
extension UploadPartCopyInput: KeyInURLPath {}
extension UploadPartInput: KeyInURLPath {}
