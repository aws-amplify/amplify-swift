//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSCognitoAuthPlugin
import AWSPinpointAnalyticsPlugin
import AWSPinpointPushNotificationsPlugin
import SwiftUI

let amplifyConfigurationFilePath = "testconfiguration/AWSPushNotificationPluginIntegrationTest-amplifyconfiguration"
let amplifyOutputsFilePath = "testconfiguration/AWSPushNotificationPluginIntegrationTest-amplify_outputs"

var pushNotificationHubSubscription: UnsubscribeToken?
var hostAppHubSubscription: UnsubscribeToken?

/// The app delegate reports failed recordNotificationReceived and recordNotificationOpened calls here, so the
/// UI tests can read them
let hostAppHubChannel = HubChannel.custom("PushNotificationHostApp")

struct ContentView: View {

    @State var hubEvents: [String] = []
    @State var showIdentifyUserDone: Bool = false
    @State var showRegisterTokenDone: Bool = false
    @State var showFailure: Bool = false
    @State var failureMessage: String = ""

    var useGen2Configuration: Bool {
        ProcessInfo.processInfo.arguments.contains("GEN2")
    }

    var body: some View {
        ScrollView {
            VStack {
                Button("Init Amplify", action: initAmplify)

                Button("Identify User", action: identifyUser)
                    .alert(isPresented: $showIdentifyUserDone) {
                        Alert(title: Text("Identified User"))
                    }

                Button("Register Device", action: registerDevice)
                    .alert(isPresented: $showRegisterTokenDone) {
                        Alert(title: Text("Registered Device"))
                    }

                Text(hubEvents.joined(separator: "\n"))
                    .alert(isPresented: $showFailure) {
                        Alert(title: Text("Failed"), message: Text(failureMessage))
                    }
                Spacer()
            }
            .padding()
        }
    }

    func initAmplify() {
        do {
            try Amplify.add(plugin: AWSCognitoAuthPlugin())
            try Amplify.add(plugin: AWSPinpointAnalyticsPlugin())
            try Amplify.add(plugin: AWSPinpointPushNotificationsPlugin(options: [.alert, .badge, .sound]))

            if useGen2Configuration {
                let data = try TestConfigHelper.retrieve(forResource: amplifyOutputsFilePath)
                try Amplify.configure(with: .data(data))
            } else {
                let config = try TestConfigHelper.retrieveAmplifyConfiguration(forResource: amplifyConfigurationFilePath)
                try Amplify.configure(config)
            }
            listenHubEvent()
        } catch {
            print("Failed to init Amplify", error)
        }
    }

    func listenHubEvent() {
        pushNotificationHubSubscription = Amplify.Hub.listen(to: .pushNotifications) { payload in
            if payload.eventName == HubPayload.EventName.Notifications.Push.requestNotificationsPermissions {
                hubEvents.append(payload.eventDescription)
            }
        }

        hostAppHubSubscription = Amplify.Hub.listen(to: hostAppHubChannel) { payload in
            hubEvents.append(payload.eventDescription)
        }
    }

    func identifyUser() {
        Task {
            do {
                try await Amplify.Notifications.Push.identifyUser(userId: UUID().uuidString)
                showIdentifyUserDone = true
            } catch {
                print(#function, "Failed to identify user", error)
                presentFailure(error)
            }
        }
    }

    func registerDevice() {
        let randomDeviceToken = Data.generateRandomDeviceToken()
        Task {
            do {
                try await Amplify.Notifications.Push.registerDevice(apnsToken: randomDeviceToken)
                showRegisterTokenDone = true
            } catch {
                print(#function, "Failed to register device token", error)
                presentFailure(error)
            }
        }
    }

    func presentFailure(_ error: Error) {
        failureMessage = (error as? AmplifyError)?.errorDescription ?? "\(error)"
        showFailure = true
    }
}

extension HubPayload {
    var eventDescription: String {
        "\(eventName) = \(String(describing: data))"
    }
}

extension Data {
    static func generateRandomDeviceToken() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }
}
