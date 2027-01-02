//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import XCTest
@testable import AWSCognitoAuthPlugin
@testable import InternalAWSCognitoAuth

/// The hosted UI's sign-in and sign-out each wait for their own redirect URI, in full.
class HostedUICallbackURLTests: XCTestCase {

    private let signInRedirectURI = "https://example.com/auth/signin"
    private let signOutRedirectURI = "https://example.com/auth/signout"

    /// Given: A configuration with `https` redirect URIs
    /// When: The ShowHostedUISignIn action is executed
    /// Then: The session is given the whole sign-in redirect URI
    func testShowHostedUISignIn_withHTTPSRedirectURI_shouldPassWholeURL() async throws {
        let session = RecordingHostedUISession()
        let action = try ShowHostedUISignIn(signInData: HostedUISigningInState(
            signInURL: XCTUnwrap(URL(string: "https://cognitodomain/oauth2/authorize")),
            state: "state",
            codeChallenge: "codeChallenge",
            presentationAnchor: nil,
            options: HostedUIOptions(
                scopes: [],
                providerInfo: HostedUIProviderInfo(authProvider: nil, idpIdentifier: nil),
                presentationAnchor: nil,
                preferPrivateSession: false,
                nonce: nil,
                language: nil,
                loginHint: nil,
                prompt: nil,
                resource: nil
            )
        ))

        await action.execute(withDispatcher: MockDispatcher { _ in }, environment: environment(session))

        XCTAssertEqual(session.callbackURLs.map(\.absoluteString), [signInRedirectURI])
    }

    /// Given: A configuration with `https` redirect URIs
    /// When: The ShowHostedUISignOut action is executed
    /// Then: The session is given the whole sign-out redirect URI
    func testShowHostedUISignOut_withHTTPSRedirectURI_shouldPassWholeURL() async {
        let session = RecordingHostedUISession()
        let action = ShowHostedUISignOut(
            signOutEvent: SignOutEventData(globalSignOut: false),
            signInData: SignedInData.testData
        )

        await action.execute(withDispatcher: MockDispatcher { _ in }, environment: environment(session))

        XCTAssertEqual(session.callbackURLs.map(\.absoluteString), [signOutRedirectURI])
    }

    private func environment(_ session: RecordingHostedUISession) -> AuthEnvironment {
        Defaults.makeDefaultAuthEnvironment(hostedUIEnvironment: BasicHostedUIEnvironment(
            configuration: HostedUIConfigurationData(
                clientId: "clientId",
                oauth: OAuthConfigurationData(
                    domain: "cognitodomain",
                    scopes: ["openid"],
                    signInRedirectURI: signInRedirectURI,
                    signOutRedirectURI: signOutRedirectURI
                )
            ),
            hostedUISessionFactory: { session },
            urlSessionFactory: { URLSession.shared },
            randomStringFactory: { MockRandomStringGenerator(mockString: "mockString", mockUUID: "mockUUID") }
        ))
    }
}
