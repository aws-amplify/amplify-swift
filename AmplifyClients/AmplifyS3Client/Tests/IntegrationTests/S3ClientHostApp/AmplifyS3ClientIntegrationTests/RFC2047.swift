//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// `value` as RFC 2047 encoded words in UTF-8, each `=?UTF-8?B?…?=` or `=?UTF-8?Q?…?=`, decoded and joined; `nil` if it
/// isn't such words. S3 may return a non-ASCII metadata value so encoded (Q9).
func decodingRFC2047(_ value: String) -> String? {
    var decoded = ""
    for word in value.split(separator: " ") {
        let fields = word.split(separator: "?", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0] == "=", fields[4] == "=", fields[1].uppercased() == "UTF-8" else {
            return nil
        }
        let text = fields[3]
        let bytes: [UInt8]? = switch fields[2].uppercased() {
        case "B":
            Data(base64Encoded: String(text)).map(Array.init)
        case "Q":
            quotedPrintableBytes(text)
        default:
            nil
        }
        guard let bytes, let string = String(bytes: bytes, encoding: .utf8) else {
            return nil
        }
        decoded += string
    }
    return decoded
}

/// The bytes of RFC 2047's Q encoding: `_` is a space, and `=XX` a byte in hex.
private func quotedPrintableBytes(_ text: Substring) -> [UInt8]? {
    let input = Array(text.utf8)
    var bytes: [UInt8] = []
    var index = 0
    while index < input.count {
        switch input[index] {
        case UInt8(ascii: "_"):
            bytes.append(UInt8(ascii: " "))
            index += 1
        case UInt8(ascii: "="):
            guard index + 2 < input.count,
                  let byte = UInt8(String(decoding: input[(index + 1) ... (index + 2)], as: UTF8.self), radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index += 3
        default:
            bytes.append(input[index])
            index += 1
        }
    }
    return bytes
}
