//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// What the client reads of the process's main bundle.
struct BundleFacts: Sendable, Equatable {
    /// The main bundle's URL: an `.app` for an app, an `.appex` for an app extension.
    let bundleURL: URL
    /// An extension's `NSExtensionPointIdentifier`, such as `com.apple.watchkit`; `nil` for an app.
    let extensionPoint: String?

    init(bundleURL: URL, extensionPoint: String? = nil) {
        self.bundleURL = bundleURL
        self.extensionPoint = extensionPoint
    }

    /// The facts of the bundle at `bundleURL` whose Info.plist is `info`: an extension's `NSExtension` dictionary holds
    /// its extension point, beside dictionaries such as its `NSExtensionAttributes`.
    init(bundleURL: URL, info: [String: Any]?) {
        let extensionInfo = info?["NSExtension"] as? [String: Any]
        self.init(bundleURL: bundleURL, extensionPoint: extensionInfo?["NSExtensionPointIdentifier"] as? String)
    }

    static var main: BundleFacts {
        BundleFacts(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary)
    }

    /// Whether the process is an app extension, whose main bundle is an `.appex`: the beta runs no transfers in one. A
    /// WatchKit extension is not one here, since it is a watch app's own process.
    var isAppExtension: Bool {
        bundleURL.pathExtension.lowercased() == "appex" && extensionPoint != Self.watchKitExtensionPoint
    }

    /// The extension point of a watch app built with a WatchKit extension.
    static let watchKitExtensionPoint = "com.apple.watchkit"
}
