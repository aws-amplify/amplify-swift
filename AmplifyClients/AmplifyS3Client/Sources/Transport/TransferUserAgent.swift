//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import AmplifyFoundation
import Foundation

/// The `User-Agent` of a transfer session's requests, `lib/amplify-swift#<v> md/amplify-s3#<v> os/<name>#<version>`:
/// the tokens the SDK requests end with (D22), then V2's OS token. A multipart upload's parts add V2's
/// ` MultiPart/UploadPart`. It replaces URLSession's own, so each token appears once.
enum TransferUserAgent {
    static let value = [
        "lib/\(AmplifyMetadata.platformName)#\(AmplifyMetadata.version)",
        "\(S3ClientFactory.userAgentMetadata)#\(AmplifyMetadata.version)",
        "os/\(operatingSystemName)#\(operatingSystemVersion)"
    ].joined(separator: " ")

    /// The user agent of `tag`'s request: a part, from 1, is an UploadPart.
    static func value(for tag: TaskTag) -> String {
        tag.part > 0 ? value + " MultiPart/UploadPart" : value
    }

    /// The platform's name, as V2 sends it, except on an iPad, which V2 names `iPadOS`, and under Mac Catalyst, where
    /// the version is the Mac's and V2 sends UIKit's `iPadOS` and iOS version.
    static var operatingSystemName: String {
        #if targetEnvironment(macCatalyst)
        return "macOS"
        #elseif os(iOS)
        return "iOS"
        #elseif os(tvOS)
        return "tvOS"
        #elseif os(watchOS)
        return "watchOS"
        #elseif os(visionOS)
        return "visionOS"
        #else
        return "macOS"
        #endif
    }

    /// `<major>.<minor>`, then `.<patch>` unless it is 0, as UIKit's `systemVersion` reads, from `ProcessInfo`, since
    /// `UIDevice` is main-actor-isolated.
    static var operatingSystemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? release : "\(release).\(version.patchVersion)"
    }
}
