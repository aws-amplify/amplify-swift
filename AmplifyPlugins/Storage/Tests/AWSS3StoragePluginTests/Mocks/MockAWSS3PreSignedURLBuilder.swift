//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AWSS3
import Foundation
@testable import AWSS3StoragePlugin

final class MockAWSS3PreSignedURLBuilder {

    var interactions: [String] = []
    var accelerateValues: [Bool?] = []

    var getPreSignedURLHandler: (String, AWSS3SigningOperation, Int64?) async throws -> URL = { _, _, _ in
        return URL(fileURLWithPath: NSTemporaryDirectory())
    }
}

extension MockAWSS3PreSignedURLBuilder: AWSS3PreSignedURLBuilderBehavior {
    func getPreSignedURL(
        key: String,
        signingOperation: AWSS3SigningOperation,
        metadata: [String: String]?,
        accelerate: Bool?,
        expires: Int64?
    ) async throws -> URL {
            accelerateValues.append(accelerate)
            interactions.append("\(#function) \(key) \(signingOperation) \(String(describing: metadata)) \(String(describing: expires))")
            return try await getPreSignedURLHandler(key, signingOperation, expires)
        }
}
