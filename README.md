## Amplify Library for Swift
<img src="https://s3.amazonaws.com/aws-mobile-hub-images/aws-amplify-logo.png" alt="AWS Amplify" width="550" >

AWS Amplify provides a declarative and easy-to-use interface across different categories of cloud operations. Our default implementation works with Amazon Web Services (AWS), but AWS Amplify is designed to be open and pluggable for any custom backend or service.

The Amplify Library for Swift is layered on the [AWS SDK for Swift](https://aws.amazon.com/sdk-for-swift/). This allows for access to the AWS SDK for Swift for a breadth of service-centric APIs.

[**API Documentation**](https://aws-amplify.github.io/amplify-swift/docs/)

[**Getting Started Guide**](https://docs.amplify.aws/swift/start/quickstart/)

[![CI/CD](https://img.shields.io/github/actions/workflow/status/aws-amplify/amplify-swift/deploy_unstable.yml?logo=github&label=CI%2FCD)](https://github.com/aws-amplify/amplify-swift/actions/workflows/deploy_unstable.yml)
[![Codecov](https://img.shields.io/codecov/c/github/aws-amplify/amplify-swift?logo=codecov&label=codecov)](https://app.codecov.io/gh/aws-amplify/amplify-swift)
[![Discord](https://img.shields.io/discord/308323056592486420?logo=discord)](https://discord.gg/jWVbPfC)

## Features/APIs


| Category                                                                                                            | AWS Provider | Description                                                                                   | Gen2 | Gen1 |
|-----------------------------------------------------------------------------------------------------------------------|--------------|-----------------------------------------------------------------------------------------------|------|------|
| **[Authentication](https://docs.amplify.aws/swift/build-a-backend/auth/set-up-auth/)**                              | Cognito      | Building blocks to create auth experiences                                                    | ✅   | ✅   |
| **[Storage](https://docs.amplify.aws/swift/build-a-backend/storage/set-up-storage/)**                               | S3           | Manages content in public, protected, private storage buckets                                 | ✅   | ✅   |
| **[Analytics](https://docs.amplify.aws/swift/build-a-backend/add-aws-services/analytics/set-up-analytics/)**        | Pinpoint     | Deprecated: Amazon Pinpoint analytics ended on October 30, 2026. Use AmplifyKinesisClient     | ✅   | ✅   |
| **[Geo](https://docs.amplify.aws/swift/build-a-backend/add-aws-services/geo/set-up-geo/)**                          | Location     | Add maps to your app with APIs and map UI components                                          | ✅   | ✅   |
| **[Data (API GraphQL)](https://docs.amplify.aws/swift/build-a-backend/data/set-up-data/)**                          | AppSync, DynamoDB | Real-time API and data storage                                                           | ✅   | ✅   |
| **[DataStore](https://docs.amplify.aws/gen1/swift/build-a-backend/more-features/datastore/)**                       | AppSync      | Programming model for shared and distributed data, with simple online/offline synchronization |      | ✅   |
| **[API (REST)](https://docs.amplify.aws/gen1/swift/build-a-backend/restapi/set-up-rest-api/)**                      | API Gateway  | Sigv4 signing and AWS auth for API Gateway and other REST endpoints                           |      | ✅   |
| **[Predictions](https://docs.amplify.aws/gen1/swift/prev/build-a-backend/more-features/predictions/set-up-predictions/)** | Various*     | Connect your app with machine learning services like NLP, computer vision, TTS, and more.     |      | ✅   |
| **[Push Notifications](https://docs.amplify.aws/gen1/swift/build-a-backend/push-notifications/set-up-push-notifications/)** | Pinpoint     | Deprecated: Amazon Pinpoint endpoints ended on October 30, 2026. Registers with APNs          |      | ✅   |

\* Predictions utilizes a range of Amazon's Machine Learning services, including: Amazon Comprehend, Amazon Polly, Amazon Rekognition, Amazon Textract, and Amazon Translate.

> [!IMPORTANT]
> **Amazon Pinpoint end of support** — AWS ended support for the Amazon Pinpoint engagement features, including endpoints and analytics, on October 30, 2026. The Analytics plugin's calls now only log an error, once per operation, and the Push Notifications plugin's `identifyUser`, `registerDevice`, `recordNotificationReceived` and `recordNotificationOpened` throw. Send events with `AmplifyKinesisClient`, add sessions and global attributes with `AmplifyEventEnrichmentClient`, and keep user profiles and device tokens with `AmplifyConnectClient`. See the [migration guidance](MobileSDK_To_AmplifySwift_Guidance.md) and the [Amazon Pinpoint migration guide](https://docs.aws.amazon.com/pinpoint/latest/userguide/migrate.html).

## Platform Support

| Platform  | Versions  | Support Level |
| ---------: | -------:  | :-----------: |
| iOS       | 15+       | GA            |
| macOS     | 12+       | GA            |
| tvOS      | 15+       | GA            |
| watchOS   | 9+        | GA            |
| visionOS  | 1+        | GA            |

### Swift Version Support

The current minimum supported Swift language version is **Swift 6.2** (6.2.3 or later, included in Xcode 26.2).

> [!NOTE]
> The minimum Swift language version supported by Amplify Swift matches the version included in the minimum Xcode version allowed by Apple to upload apps to App Store Connect. Historically, Apple updates the minimum allowed Xcode version in April each year. You can expect Amplify Swift to update the minimum supported Swift version within the following 60 days. This is done to ensure Amplify Swift can provide modern Swift APIs and take advantage of Swift language improvements.

## Semantic versioning

We follow [semantic versioning](https://semver.org/) for our releases.

### Semantic versioning and enumeration cases

When Amplify adds a new enumeration value, we will publish a new **minor** version
of the library.

Applications that evaluate all members of an enumeration using a `switch` statement can add a `default` case to prevent new cases from causing compile warnings or errors.

#### Semantic versioning and dependencies update

We follow [semantic versioning for updating our dependencies](https://semver.org/#what-should-i-do-if-i-update-my-own-dependencies-without-changing-the-public-api).

## License

This library is licensed under the Apache 2.0 License.

## Installation

Amplify requires Xcode 26.2 or later for all the supported platforms.

| For more detailed instructions, follow the getting started guides in our [documentation site](https://docs.amplify.aws/gen1/swift/tools/libraries/)   |
|-------------------------------------------------|

### Swift Package Manager

1. Swift Package Manager is distributed with Xcode. To start adding the Amplify Libraries to your iOS project, open your project in Xcode and select **File > Add Packages**.

    ![Add package dependency](readme-images/spm-setup-01-add-package.png)

1. Enter the Amplify Library for Swift GitHub repo URL (`https://github.com/aws-amplify/amplify-swift`) into the search bar.

1. You'll see the Amplify Library for Swift repository rules for which version of Amplify you want Swift Package Manager to install. Choose **Up to Next Major Version** and enter **2.0.0** as the minimum version for the Dependency Rule, then click **Add Package**.

    ![Dependency version options](readme-images/spm-setup-02-amplify-repo-options.png)

1. Choose which of the libraries you want added to your project. Always select the **Amplify** library. The "Plugin" to install depends on which categories you are using:

    - API: **AWSAPIPlugin**
    - Analytics: **AWSPinpointAnalyticsPlugin** (no longer records events; see the Amazon Pinpoint note above)
    - Auth: **AWSCognitoAuthPlugin**
    - DataStore: **AWSDataStorePlugin**
    - Geo: **AWSLocationGeoPlugin**
    - Storage: **AWSS3StoragePlugin**

    ![Select dependencies](readme-images/spm-setup-03-select-dependencies.png)

    Select all that are appropriate, then click **Add Package**.

    You can always go back and modify which SPM packages are included in your project by opening the `Package Dependencies` tab for your project: Click on the Project file in the Xcode navigator, then click on your project under the Project section, then select the **Package Dependencies** tab.

1. In your app code, explicitly import a plugin when you need to add a plugin to Amplify, access plugin options, or access a category escape hatch.

    ```swift
    import Amplify
    import AWSCognitoAuthPlugin
    import AWSAPIPlugin
    import AWSDataStorePlugin

    // ...

    func initializeAmplify() {
        do {
            try Amplify.add(plugin: AWSCognitoAuthPlugin())
            try Amplify.add(plugin: AWSAPIPlugin())
            try Amplify.add(plugin: AWSDataStorePlugin())
            // and so on ...
            try Amplify.configure()
        } catch {
            assertionFailure("Error initializing Amplify: \(error)")
        }
    }
    ```

    If you're just accessing Amplify category APIs (e.g., `Auth.signIn()` or `Storage.uploadFile()`), you only need to import Amplify:

    ```swift
    import Amplify

    // ...

    func signIn() async throws {
        let signInResult = try await Amplify.Auth.signIn(...)
        // ...
    }
    ```

## Escape Hatch

All services and features not listed in the [**Features/API sections**](#featuresapis) are supported via the [Swift SDK](https://github.com/awslabs/aws-sdk-swift) or if supported by a category can be accessed via the Escape Hatch like below:

```swift
import Amplify
import AWSS3StoragePlugin
import AWSS3

// ...

guard let plugin = try Amplify.Storage.getPlugin(for: "awsS3StoragePlugin") as? AWSS3StoragePlugin else {
    print("Unable to to cast to AWSS3StoragePlugin")
    return
}

let awsS3 = plugin.getEscapeHatch()

let accelerateConfigInput = PutBucketAccelerateConfigurationInput()
do {
    let accelerateConfigOutput = try await awsS3.putBucketAccelerateConfiguration(
        input: accelerateConfigInput
    )
    print("putBucketAccelerateConfiguration output: \(accelerateConfigOutput)")
} catch {
    print("putBucketAccelerateConfiguration error: \(error)")
}
```

## Describing use of required reason API

As required by the Apple App Store, we provide the new `PrivacyInfo.xcprivacy` file for describing use of required reason API, see [Describing use of required reason API
](https://developer.apple.com/documentation/bundleresources/privacy_manifest_files/describing_use_of_required_reason_api). You can also export the privacy report after archiving your App in Xcode, see [Create your app’s privacy report](https://developer.apple.com/documentation/bundleresources/privacy_manifest_files/describing_data_use_in_privacy_manifests#4239187).

The following Amplify targets have been identified to be using the [User defaults APIs](https://developer.apple.com/documentation/bundleresources/privacy_manifest_files/describing_use_of_required_reason_api#4278401):

* `AWSCognitoAuthPlugin`
* `AWSDataStorePlugin`
* `AWSCloudWatchLoggingPlugin`
* `InternalAWSPinpoint`
* `AmplifyConnectClient`

> [!NOTE]
> The `AmplifyConnectClient` privacy manifest declares every data type the client is capable of transmitting (email address, name, phone number, coarse location, device ID). All `UserProfile` fields are optional, so when preparing your app's privacy report you should narrow your app-level declarations to the fields your app actually sends.

## Reporting Bugs/Feature Requests

[![Open Bugs](https://img.shields.io/github/issues/aws-amplify/amplify-swift/bug?color=d73a4a&label=bugs)](https://github.com/aws-amplify/amplify-swift/issues?q=is%3Aissue+is%3Aopen+label%3Abug)
[![Open Questions](https://img.shields.io/github/issues/aws-amplify/amplify-swift/question?color=558dfd&label=questions)](https://github.com/aws-amplify/amplify-swift/issues?q=is%3Aissue+label%3A%22question%22+is%3Aopen+)
[![Feature Requests](https://img.shields.io/github/issues/aws-amplify/amplify-swift/feature-request?color=ff9001&label=feature%20requests)](https://github.com/aws-amplify/amplify-swift/issues?q=is%3Aissue+label%3A%22feature-request%22+is%3Aopen+)
[![Closed Issues](https://img.shields.io/github/issues-closed/aws-amplify/amplify-swift?color=%2325CC00)](https://github.com/aws-amplify/amplify-swift/issues?q=is%3Aissue+is%3Aclosed+)

We welcome you to use the GitHub issue tracker to report bugs or suggest features.

When filing an issue, please check [existing open](https://github.com/aws-amplify/amplify-swift/issues), or [recently closed](https://github.com/aws-amplify/amplify-swift/issues?utf8=%E2%9C%93&q=is%3Aissue%20is%3Aclosed%20), issues to make sure somebody else hasn't already
reported the issue. Please try to include as much information as you can. Details like these are incredibly useful:

* Expected behavior and observed behavior
* A reproducible test case or series of steps
* The version of our code being used
* Any modifications you've made relevant to the bug
* Anything custom about your environment or deployment

## Open Source Contributions

We welcome any and all contributions from the community! Make sure you read through our contribution guide [here](./CONTRIBUTING.md) before submitting any PR's. Thanks! ♥️
