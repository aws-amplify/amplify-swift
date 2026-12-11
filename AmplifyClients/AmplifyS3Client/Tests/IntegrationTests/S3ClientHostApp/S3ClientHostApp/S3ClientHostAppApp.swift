//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import SwiftUI

/// The app the integration tests run in, so they have an app's keychain and, later, background sessions.
@main
struct S3ClientHostAppApp: App {
    var body: some Scene {
        WindowGroup {
            Text("AmplifyS3Client integration test host")
        }
    }
}
