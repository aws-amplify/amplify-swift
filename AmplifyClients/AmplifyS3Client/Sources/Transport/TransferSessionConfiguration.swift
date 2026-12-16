//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// The configuration of a scope's URLSession.
enum TransferSessionConfiguration {
    /// Whether transfers run on a background session, which the system carries on while the app is suspended: on iOS,
    /// tvOS and watchOS. macOS and visionOS use a default session, as V2 does.
    static var usesBackgroundSession: Bool {
        #if os(macOS) || os(visionOS)
        return false
        #else
        return true
        #endif
    }

    /// `scope`'s configuration: a background one on `scope.sessionIdentifier`, or a default one, with the settings of
    /// every transfer session.
    static func make(for scope: TransferScope, background: Bool = usesBackgroundSession) -> URLSessionConfiguration {
        let configuration = background
            ? URLSessionConfiguration.background(withIdentifier: scope.sessionIdentifier)
            : URLSessionConfiguration.default
        applySettings(to: configuration)
        return configuration
    }

    /// No cache; cellular allowed; no shared container, since app extensions are out of the beta; and the transfer
    /// user agent. `timeoutIntervalForResource` keeps the system's 7 days: an attempt's URL is presigned for less, and
    /// presigned again once it expires.
    static func applySettings(to configuration: URLSessionConfiguration) {
        configuration.urlCache = nil
        configuration.allowsCellularAccess = true
        configuration.sharedContainerIdentifier = nil
        configuration.httpAdditionalHeaders = ["User-Agent": TransferUserAgent.value]
    }
}
