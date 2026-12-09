//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import SwiftUI

struct SignUpView: View {

    @State private var username: String = ""
    @State private var password: String = ""

    @State var errorLabel: String? = nil
    @State var successLabel: String? = nil
    /// Set when the sign-up button's tap reaches the app, so the UI tests can tell a lost tap from a
    /// slow sign-up and only tap again for the former.
    @State var signUpStarted = false

    private enum Identifiers {
        static let usernameField = "hostedUI_signup_username_field"
        static let passwordField = "hostedUI_signup_password_field"
        static let signUpButton = "hostedUI_signup_button"

        static let successLabel = "hostedUI_success_text"
        static let errorLabel = "hostedUI_error_text"
        static let signUpStartedLabel = "hostedUI_signUp_started_text"
    }

    var body: some View {
        VStack {
            TextField("Username", text: $username)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .accessibility(identifier: Identifiers.usernameField)

            SecureField("Password", text: $password)
                .textContentType(.password)
                .accessibility(identifier: Identifiers.passwordField)

            Button("SignUp") {
                signUpStarted = true
                Task {
                    await signUp()
                }
            }
            .accessibility(identifier: Identifiers.signUpButton)
            // One sign-up per screen: a tap that arrives late, after the UI test tapped again, starts no second one.
            .disabled(signUpStarted)
            Spacer()
            if signUpStarted {
                Text("Sign up started")
                    .accessibilityIdentifier(Identifiers.signUpStartedLabel)
            }
            if let error = errorLabel {
                Text("Error occured: \(error)")
                    .accessibilityLabel(Identifiers.errorLabel)
                    .accessibilityValue(error)
            }
            if let successLabel {
                Text("SignUp Succeeded \(successLabel)")
                    .accessibilityLabel(Identifiers.successLabel)
            }
        }
        .padding(20)
    }

    func signUp() async {
        successLabel = nil
        errorLabel = nil
        print("Password \(password)")
        do {
            let options = AuthSignUpRequest.Options(userAttributes: [.init(.email, value: username)])
            let signUpResult = try await Amplify.Auth.signUp(
                username: username,
                password: password,
                options: options
            )
            if signUpResult.isSignUpComplete {
                successLabel = "Complete"
            } else {
                errorLabel = "SignUp is not complete: \(signUpResult.nextStep)"
            }
        } catch {
            print("Unexpected error: \(error)")
            errorLabel = error.info()
        }
    }
}

struct SignUpView_Previews: PreviewProvider {
    static var previews: some View {
        SignUpView()
    }
}
