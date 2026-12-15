//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// S3's error response to a URLSession transfer request: its HTTP status and, when the body is S3's error XML, its code
/// and message.
struct TransferResponseFailure: Error, Equatable, Sendable {
    let statusCode: Int
    let s3ErrorCode: String?
    let message: String?
    /// From the body's `RequestId`, else the `x-amz-request-id` header.
    let requestId: String?
    /// From the `x-amz-bucket-region` header, which S3 sends with a redirect and with other responses.
    let bucketRegion: String?
    /// From the body's `Region`: the region S3 expected the signature for.
    let expectedRegion: String?

    init(
        statusCode: Int,
        s3ErrorCode: String? = nil,
        message: String? = nil,
        requestId: String? = nil,
        bucketRegion: String? = nil,
        expectedRegion: String? = nil
    ) {
        self.statusCode = statusCode
        self.s3ErrorCode = s3ErrorCode
        self.message = message
        self.requestId = requestId
        self.bucketRegion = bucketRegion
        self.expectedRegion = expectedRegion
    }

    init(response: HTTPURLResponse, body: Data?) {
        self.init(statusCode: response.statusCode, header: { response.value(forHTTPHeaderField: $0) }, body: body)
    }

    /// - Parameter header: Looks up a header by name, ignoring case.
    init(statusCode: Int, header: (String) -> String?, body: Data?) {
        let error = body.flatMap(S3ErrorBody.init(xml:))
        self.init(
            statusCode: statusCode,
            s3ErrorCode: error?.code,
            message: error?.message,
            requestId: error?.requestId ?? header("x-amz-request-id"),
            bucketRegion: header("x-amz-bucket-region"),
            expectedRegion: error?.region
        )
    }
}

/// The fields of S3's `<Error>` XML body the client reads.
struct S3ErrorBody: Equatable {
    let code: String?
    let message: String?
    let requestId: String?
    /// The region S3 expected the signature for, which it sends with a wrong-region signature error.
    let region: String?

    /// S3's error bodies are a few kilobytes at most (`SignatureDoesNotMatch` echoes the canonical request); a larger
    /// body is not one, and is not parsed.
    static let maximumSize = 64 * 1_024

    /// `nil` unless `xml` is a well-formed document, at most `maximumSize` bytes, whose root is `<Error>`.
    init?(xml: Data) {
        guard xml.count <= Self.maximumSize else {
            return nil
        }
        let reader = ErrorBodyReader()
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.isErrorDocument else {
            return nil
        }
        self.code = reader.fields["Code"]
        self.message = reader.fields["Message"]
        self.requestId = reader.fields["RequestId"]
        self.region = reader.fields["Region"]
    }
}

/// Collects the text of the root `<Error>` element's direct children.
private final class ErrorBodyReader: NSObject, XMLParserDelegate {
    private(set) var isErrorDocument = false
    private(set) var fields: [String: String] = [:]
    private var path: [String] = []
    private var text = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        if path.isEmpty {
            isErrorDocument = elementName == "Error"
        }
        path.append(elementName)
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if isErrorDocument, path.count == 2 {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                fields[elementName] = value
            }
        }
        path.removeLast()
        text = ""
    }
}
