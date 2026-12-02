//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

public extension AWSPinpointAnalyticsPlugin {
    struct Options {
        static let defaultAutoFlushEventsInterval: TimeInterval = 60
        static let defaultTrackAppSession = true

        /// Ignored: the plugin no longer records or sends events.
        public let autoFlushEventsInterval: TimeInterval
        /// Ignored: the plugin no longer tracks sessions.
        public let trackAppSessions: Bool

        #if os(macOS)
        public init(
            autoFlushEventsInterval: TimeInterval = 60,
            trackAppSessions: Bool = true
        ) {
            self.autoFlushEventsInterval = autoFlushEventsInterval
            self.trackAppSessions = trackAppSessions
        }
        #else
        public init(
            autoFlushEventsInterval: TimeInterval = 60,
            trackAppSessions: Bool = true
        ) {
            self.autoFlushEventsInterval = autoFlushEventsInterval
            self.trackAppSessions = trackAppSessions
        }
        #endif

        public static var `default`: Options {
            .init()
        }
    }
}
