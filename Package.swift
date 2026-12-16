// swift-tools-version:6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.
// Swift 6.0 matches the minimum Swift toolchain supported by AWS SDK for Swift.
import PackageDescription

let platforms: [SupportedPlatform] = [
    .iOS(.v15),
    .macOS(.v12),
    .tvOS(.v15),
    .watchOS(.v9),
    .visionOS(.v1)
]
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/awslabs/aws-sdk-swift", exact: "1.8.31"),
    // Declared for the Smithy products AmplifyCognitoClient imports directly. Exactly the version
    // aws-sdk-swift 1.8.31 requires (its `clientRuntimeVersion`), so resolution does not move: bump the two together.
    .package(url: "https://github.com/smithy-lang/smithy-swift", exact: "0.268.0"),
    .package(url: "https://github.com/stephencelis/SQLite.swift.git", exact: "0.15.4"),
    .package(url: "https://github.com/mattgallagher/CwlPreconditionTesting.git", from: "2.1.0"),
    .package(url: "https://github.com/aws-amplify/amplify-swift-utils-notifications.git", from: "1.1.0")
]

let amplifyTargets: [Target] = [
    .target(
        name: "Amplify",
        path: "Amplify",
        exclude: [
            "Info.plist",
            "Categories/DataStore/Model/Temporal/README.md"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .target(
        name: "AWSPluginsCore",
        dependencies: [
            "Amplify",
            "AmplifyFoundation",
            "InternalAmplifyKeychain"
        ],
        path: "AmplifyPlugins/Core/AWSPluginsCore",
        exclude: [
            "Info.plist"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    // The one keychain implementation, shared by `AWSPluginsCore` and the standalone clients. Depends
    // only on `AmplifyFoundation`: clients must not depend on `Amplify` or `AWSPluginsCore`.
    .target(
        name: "InternalAmplifyKeychain",
        dependencies: [
            "AmplifyFoundation"
        ],
        path: "AmplifyClients/Internal/InternalAmplifyKeychain/Sources"
    ),
    // The in-memory keychain fake. Test targets only: keeping it out of `InternalAmplifyKeychain` keeps
    // it out of every app that links the plugins.
    .target(
        name: "AmplifyKeychainTestCommon",
        dependencies: [
            "InternalAmplifyKeychain"
        ],
        path: "AmplifyClients/Internal/AmplifyKeychainTestCommon"
    ),
    .target(
        name: "InternalAmplifyCredentials",
        dependencies: [
            "Amplify",
            "AWSPluginsCore",
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Core/AmplifyCredentials",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .target(
        name: "AmplifyTestCommon",
        dependencies: [
            "Amplify",
            "CwlPreconditionTesting",
            "InternalAmplifyCredentials"
        ],
        path: "AmplifyTestCommon",
        exclude: [
            "Info.plist",
            "Models/schema.graphql",
            "Models/Restaurant/schema.graphql",
            "Models/TeamProject/schema.graphql",
            "Models/M2MPostEditorUser/schema.graphql",
            "Models/Collection/connection-schema.graphql",
            "Models/TransformerV2/schema.graphql",
            "Models/CustomPrimaryKey/primarykey_schema.graphql"
        ]
    ),
    .testTarget(
        name: "AmplifyTests",
        dependencies: [
            "Amplify",
            "AmplifyTestCommon",
            "AmplifyAsyncTesting"
        ],
        path: "AmplifyTests",
        exclude: [
            "Info.plist",
            "CoreTests/README.md"
        ]
    ),
    .target(
        name: "AmplifyAsyncTesting",
        dependencies: [],
        path: "AmplifyAsyncTesting/Sources/AsyncTesting",
        linkerSettings: [.linkedFramework("XCTest")]
    ),
    .testTarget(
        name: "AmplifyAsyncTestingTests",
        dependencies: ["AmplifyAsyncTesting"],
        path: "AmplifyAsyncTesting/Tests/AsyncTestingTests"
    ),
    .target(
        name: "AWSPluginsTestCommon",
        dependencies: [
            "Amplify",
            "AWSPluginsCore",
            "InternalAmplifyCredentials",
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Core/AWSPluginsTestCommon",
        exclude: [
            "Info.plist"
        ]
    ),
    .testTarget(
        name: "AWSPluginsCoreTests",
        dependencies: [
            "AWSPluginsCore",
            "AmplifyTestCommon",
            "InternalAmplifyKeychain",
            "AmplifyKeychainTestCommon"
        ],
        path: "AmplifyPlugins/Core/AWSPluginsCoreTests",
        exclude: [
            "Info.plist"
        ]
    ),
    .testTarget(
        name: "InternalAmplifyKeychainTests",
        dependencies: [
            "InternalAmplifyKeychain",
            "AmplifyKeychainTestCommon",
            "AmplifyFoundation"
        ],
        path: "AmplifyClients/Internal/InternalAmplifyKeychain/Tests"
    ),
    .testTarget(
        name: "InternalAmplifyCredentialsTests",
        dependencies: [
            "InternalAmplifyCredentials",
            "AmplifyTestCommon",
            // For the version-parity test: the clients' copy of the version and their user-agent engine.
            "AmplifyFoundation",
            "AmplifyFoundationBridge",
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Core/AmplifyCredentialsTests"
    )
]

let apiTargets: [Target] = [
    .target(
        name: "AWSAPIPlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "InternalAmplifyCredentials")
        ],
        path: "AmplifyPlugins/API/Sources/AWSAPIPlugin",
        exclude: [
            "Info.plist",
            "AWSAPIPlugin.md"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSAPIPluginTests",
        dependencies: [
            "AWSAPIPlugin",
            "AmplifyTestCommon",
            "AWSPluginsTestCommon",
            "AmplifyAsyncTesting"
        ],
        path: "AmplifyPlugins/API/Tests/AWSAPIPluginTests",
        exclude: [
            "Info.plist"
        ]
    )
]

let authTargets: [Target] = [
    // AmplifyBigInteger, AmplifySRP, AmplifyCognitoASF, AmplifyAvailability and libtommathAmplify are Amplify-free
    // internals shared by the plugin and the client, so they live under AmplifyClients/Internal/: the client
    // never builds a target that lives in a plugin directory.
    .target(
        name: "AmplifyBigInteger",
        dependencies: [
            "libtommathAmplify"
        ],
        path: "AmplifyClients/Internal/AmplifyBigInteger/Sources"
    ),
    .target(
        name: "AmplifySRP",
        dependencies: [
            .target(name: "AmplifyBigInteger")
        ],
        path: "AmplifyClients/Internal/AmplifySRP/Sources"
    ),
    // Advanced-security user context data, also a product: `CognitoUserContextData`, public under
    // `@_spi(AmplifyExperimental)`, and the engine's encoder and readers.
    .target(
        name: "AmplifyCognitoASF",
        dependencies: [
            .target(name: "AmplifyAvailability")
        ],
        path: "AmplifyClients/Internal/AmplifyCognitoASF/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .target(
        name: "InternalAWSCognitoAuth",
        // The Cognito engine, shared by AWSCognitoAuthPlugin and AmplifyCognitoClient. Amplify-free: never
        // `Amplify`, `AWSPluginsCore`, `InternalAmplifyCredentials` or `AmplifyCognitoClient`, and nothing in
        // its closure lives under AmplifyPlugins/ (gate G6, scripts/cognito-engine/check_engine_deps.py --stage final).
        dependencies: [
            // Declared, not only reached through AmplifySRP: SRP/AmplifySRPClient.swift imports it.
            .target(name: "AmplifyBigInteger"),
            .target(name: "AmplifyCognitoASF"),
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifySRP"),
            .target(name: "InternalAmplifyKeychain"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
            .product(name: "AWSCognitoIdentityProvider", package: "aws-sdk-swift"),
            .product(name: "AWSCognitoIdentity", package: "aws-sdk-swift")
        ],
        path: "AmplifyClients/Internal/InternalAWSCognitoAuth/Sources",
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .target(
        name: "AWSCognitoAuthPlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AmplifyFoundation"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .target(name: "InternalAmplifyKeychain"),
            .target(name: "InternalAWSCognitoAuth"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
            .product(name: "AWSCognitoIdentityProvider", package: "aws-sdk-swift"),
            .product(name: "AWSCognitoIdentity", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Auth/Sources/AWSCognitoAuthPlugin",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .target(
        name: "AmplifyAvailability",
        path: "AmplifyClients/Internal/AmplifyAvailability/Sources",
        publicHeadersPath: "include"
    ),
    .target(
        name: "libtommathAmplify",
        path: "AmplifyClients/Internal/libtommathAmplify/Sources",
        exclude: [
            "changes.txt",
            "LICENSE",
            "README.md"
        ]
    ),
    .testTarget(
        name: "AWSCognitoAuthPluginUnitTests",
        dependencies: [
            "AWSCognitoAuthPlugin",
            "InternalAWSCognitoAuth",
            "AWSPluginsTestCommon",
            "AmplifyTestCommon",
            "AmplifyCognitoASF",
            "InternalAmplifyKeychain",
            "AmplifyKeychainTestCommon",
            // Tests only: the rollback matrix drives the client's real storage beside the plugin's, over
            // one keychain. The plugin itself must never depend on the client.
            "AmplifyCognitoClient"
        ],
        path: "AmplifyPlugins/Auth/Tests/AWSCognitoAuthPluginUnitTests",
        resources: [.copy("TestResources")]
    ),
    .testTarget(
        name: "AmplifyBigIntegerTests",
        dependencies: [
            "AmplifyBigInteger"
        ],
        path: "AmplifyClients/Internal/AmplifyBigInteger/Tests"
    ),
    .testTarget(
        name: "AmplifyCognitoASFTests",
        dependencies: [
            "AmplifyCognitoASF"
        ],
        path: "AmplifyClients/Internal/AmplifyCognitoASF/Tests"
    )
]

let dataStoreTargets: [Target] = [
    .target(
        name: "AWSDataStorePlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AWSPluginsCore"),
            .product(name: "SQLite", package: "SQLite.swift")
        ],
        path: "AmplifyPlugins/DataStore/Sources/AWSDataStorePlugin",
        exclude: [
            "Info.plist",
            "Sync/MutationSync/OutgoingMutationQueue/SyncMutationToCloudOperation.mmd"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSDataStoreCategoryPluginTests",
        dependencies: [
            "AWSDataStorePlugin",
            "AmplifyTestCommon",
            "AmplifyAsyncTesting"
        ],
        path: "AmplifyPlugins/DataStore/Tests/AWSDataStorePluginTests",
        exclude: [
            "Info.plist"
        ]
    )
]

let storageTargets: [Target] = [
    .target(
        name: "AWSS3StoragePlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .product(name: "AWSS3", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Storage/Sources/AWSS3StoragePlugin",
        exclude: [
            "Resources/Info.plist"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSS3StoragePluginTests",
        dependencies: [
            "AWSS3StoragePlugin",
            "AmplifyTestCommon",
            "AWSPluginsTestCommon",
            "AmplifyAsyncTesting"
        ],
        path: "AmplifyPlugins/Storage/Tests/AWSS3StoragePluginTests",
        exclude: [
            "Resources/Info.plist"
        ]
    )
]

let geoTargets: [Target] = [
    .target(
        name: "AWSLocationGeoPlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .product(name: "AWSLocation", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Geo/Sources/AWSLocationGeoPlugin",
        exclude: [
            "Resources/Info.plist"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSLocationGeoPluginTests",
        dependencies: [
            "AWSLocationGeoPlugin",
            "AmplifyTestCommon",
            "AWSPluginsTestCommon"
        ],
        path: "AmplifyPlugins/Geo/Tests/AWSLocationGeoPluginTests",
        exclude: [
            "Resources/Info.plist"
        ],
        resources: []
    )
]

let internalPinpointTargets: [Target] = [
    .target(
        name: "InternalAWSPinpoint",
        dependencies: [
            .target(name: "Amplify"),
            // No longer imported here; kept for apps and host apps that import it through a Pinpoint product
            .target(name: "AWSCognitoAuthPlugin"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .product(name: "AWSPinpoint", package: "aws-sdk-swift"),
            .product(name: "AmplifyUtilsNotifications", package: "amplify-swift-utils-notifications")
        ],
        path: "AmplifyPlugins/Internal/Sources/InternalAWSPinpoint",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "InternalAWSPinpointUnitTests",
        dependencies: [
            "InternalAWSPinpoint",
            "AmplifyTestCommon",
            "AmplifyAsyncTesting"
        ],
        path: "AmplifyPlugins/Internal/Tests/InternalAWSPinpointUnitTests"
    )
]

let analyticsTargets: [Target] = [
    .target(
        name: "AWSPinpointAnalyticsPlugin",
        dependencies: [
            .target(name: "InternalAWSPinpoint")
        ],
        path: "AmplifyPlugins/Analytics/Sources/AWSPinpointAnalyticsPlugin",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSPinpointAnalyticsPluginUnitTests",
        dependencies: [
            "AWSPinpointAnalyticsPlugin",
            "AmplifyTestCommon"
        ],
        path: "AmplifyPlugins/Analytics/Tests/AWSPinpointAnalyticsPluginUnitTests"
    ),
]

let recordCacheTargets: [Target] = [
    .target(
        name: "AmplifyRecordCache",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .product(name: "SQLite", package: "SQLite.swift"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyClients/AmplifyRecordCache/Sources",
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyRecordCacheTests",
        dependencies: [
            "AmplifyRecordCache",
            "AmplifyFoundation",
            .product(name: "SQLite", package: "SQLite.swift"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyClients/AmplifyRecordCache/Tests"
    )
]

let kinesisTargets: [Target] = [
    .target(
        name: "AmplifyKinesisClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .target(name: "AmplifyRecordCache"),
            .product(name: "SQLite", package: "SQLite.swift"),
            .product(name: "AWSKinesis", package: "aws-sdk-swift")
        ],
        path: "AmplifyClients/AmplifyKinesisClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyKinesisClientTests",
        dependencies: [
            "AmplifyKinesisClient",
            "AmplifyRecordCache"
        ],
        path: "AmplifyClients/AmplifyKinesisClient/Tests/UnitTests"
    )
]

let firehoseTargets: [Target] = [
    .target(
        name: "AmplifyFirehoseClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .target(name: "AmplifyRecordCache"),
            .product(name: "SQLite", package: "SQLite.swift"),
            .product(name: "AWSFirehose", package: "aws-sdk-swift")
        ],
        path: "AmplifyClients/AmplifyFirehoseClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyFirehoseClientTests",
        dependencies: [
            "AmplifyFirehoseClient",
            "AmplifyRecordCache"
        ],
        path: "AmplifyClients/AmplifyFirehoseClient/Tests/UnitTests"
    )
]

let eventEnrichmentTargets: [Target] = [
    .target(
        name: "AmplifyEventEnrichmentClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
        ],
        path: "AmplifyClients/AmplifyEventEnrichmentClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyEventEnrichmentClientTests",
        dependencies: [
            "AmplifyEventEnrichmentClient"
        ],
        path: "AmplifyClients/AmplifyEventEnrichmentClient/Tests/UnitTests"
    )
]

let pushNotificationsTargets: [Target] = [
    .target(
        name: "AWSPinpointPushNotificationsPlugin",
        dependencies: [
            .target(name: "InternalAWSPinpoint")
        ],
        path: "AmplifyPlugins/Notifications/Push/Sources/AWSPinpointPushNotificationsPlugin",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSPinpointPushNotificationsPluginUnitTests",
        dependencies: [
            "AWSPinpointPushNotificationsPlugin",
            "AmplifyTestCommon"
        ],
        path: "AmplifyPlugins/Notifications/Push/Tests/AWSPinpointPushNotificationsPluginUnitTests"
    )
]

let connectTargets: [Target] = [
    .target(
        name: "AmplifyConnectClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
        ],
        path: "AmplifyClients/AmplifyConnectClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyConnectClientTests",
        dependencies: [
            "AmplifyConnectClient"
        ],
        path: "AmplifyClients/AmplifyConnectClient/Tests/UnitTests"
    ),
]

let predictionsTargets: [Target] = [
    .target(
        name: "AWSPredictionsPlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .target(name: "CoreMLPredictionsPlugin"),
            .product(name: "AWSComprehend", package: "aws-sdk-swift"),
            .product(name: "AWSPolly", package: "aws-sdk-swift"),
            .product(name: "AWSRekognition", package: "aws-sdk-swift"),
            .product(name: "AWSTextract", package: "aws-sdk-swift"),
            .product(name: "AWSTranscribeStreaming", package: "aws-sdk-swift"),
            .product(name: "AWSTranslate", package: "aws-sdk-swift")
        ],
        path: "AmplifyPlugins/Predictions/AWSPredictionsPlugin",
        exclude: [],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSPredictionsPluginUnitTests",
        dependencies: ["AWSPredictionsPlugin"],
        path: "AmplifyPlugins/Predictions/Tests/AWSPredictionsPluginUnitTests",
        resources: [.copy("TestResources/TestImages")]
    ),
    .target(
        name: "CoreMLPredictionsPlugin",
        dependencies: [
            .target(name: "Amplify")
        ],
        path: "AmplifyPlugins/Predictions/CoreMLPredictionsPlugin",
        exclude: [
            "Resources/Info.plist"
        ],
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "CoreMLPredictionsPluginUnitTests",
        dependencies: [
            "CoreMLPredictionsPlugin",
            "AmplifyTestCommon"
        ],
        path: "AmplifyPlugins/Predictions/Tests/CoreMLPredictionsPluginUnitTests",
        resources: [.copy("TestResources/TestImages")]
    )
]

let loggingTargets: [Target] = [
    .target(
        name: "InternalCloudWatchLogging",
        dependencies: [],
        path: "AmplifyPlugins/Internal/Sources/InternalCloudWatchLogging",
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .target(
        name: "AWSCloudWatchLoggingPlugin",
        dependencies: [
            .target(name: "Amplify"),
            .target(name: "AWSPluginsCore"),
            .target(name: "InternalAmplifyCredentials"),
            .target(name: "InternalCloudWatchLogging"),
            .product(name: "AWSCloudWatchLogs", package: "aws-sdk-swift"),
        ],
        path: "AmplifyPlugins/Logging/Sources/AWSCloudWatchLoggingPlugin",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ]
    ),
    .testTarget(
        name: "AWSCloudWatchLoggingPluginTests",
        dependencies: [
            "AWSCloudWatchLoggingPlugin",
            "InternalCloudWatchLogging",
            "AmplifyTestCommon",
            "AWSPluginsTestCommon"
        ],
        path: "AmplifyPlugins/Logging/Tests/AWSCloudWatchLoggingPluginTests",
        resources: [
            .copy("TestResources")
        ]
    )
]

let cloudWatchLoggingClientTargets: [Target] = [
    .target(
        name: "AmplifyCloudWatchClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .target(name: "InternalCloudWatchLogging"),
            .product(name: "AWSCloudWatchLogs", package: "aws-sdk-swift"),
        ],
        path: "AmplifyClients/AmplifyCloudWatchClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyCloudWatchClientTests",
        dependencies: [
            "AmplifyCloudWatchClient",
            "InternalCloudWatchLogging",
            .product(name: "AWSCloudWatchLogs", package: "aws-sdk-swift"),
        ],
        path: "AmplifyClients/AmplifyCloudWatchClient/Tests/UnitTests"
    ),
]

let cognitoClientTargets: [Target] = [
    .target(
        name: "AmplifyCognitoClient",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .target(name: "InternalAmplifyKeychain"),
            // The Cognito engine. Amplify-free: it never reaches `Amplify`,
            // `AWSPluginsCore` or a plugin (gate G6, scripts/cognito-engine/check_engine_deps.py --stage final).
            .target(name: "InternalAWSCognitoAuth"),
            // Re-exported: `CognitoUserContextData`, which the user context data interceptor extends.
            .target(name: "AmplifyCognitoASF"),
            .product(name: "AWSCognitoIdentityProvider", package: "aws-sdk-swift"),
            .product(name: "AWSCognitoIdentity", package: "aws-sdk-swift"),
            // Imported directly (`EngineMapping`: an error status the SDK does not model).
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
            // Imported directly (`CognitoUnsignedOperationResolver`, `CognitoServiceClients`, and
            // `CognitoUserContextData+InterceptorProvider` for ClientRuntime).
            .product(name: "ClientRuntime", package: "smithy-swift"),
            .product(name: "Smithy", package: "smithy-swift"),
            .product(name: "SmithyIdentity", package: "smithy-swift"),
            .product(name: "SmithyHTTPAPI", package: "smithy-swift"),
        ],
        path: "AmplifyClients/AmplifyCognitoClient/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyCognitoClientTests",
        dependencies: [
            "AmplifyCognitoClient",
            "AmplifyCognitoASF",
            "AmplifyFoundation",
            "InternalAmplifyKeychain",
            "AmplifyKeychainTestCommon",
            "InternalAWSCognitoAuth",
        ],
        path: "AmplifyClients/AmplifyCognitoClient/Tests/UnitTests"
    ),
]

let s3ClientTargets: [Target] = [
    .target(
        name: "AmplifyS3Client",
        dependencies: [
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .product(name: "AWSS3", package: "aws-sdk-swift"),
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift"),
            .product(name: "ClientRuntime", package: "smithy-swift"),
            .product(name: "Smithy", package: "smithy-swift"),
            .product(name: "SmithyHTTPAPI", package: "smithy-swift"),
            .product(name: "SmithyIdentity", package: "smithy-swift"),
            .product(name: "SmithySerialization", package: "smithy-swift"),
            // The transfer store.
            .product(name: "SQLite", package: "SQLite.swift"),
        ],
        path: "AmplifyClients/AmplifyS3Client/Sources",
        resources: [
            .copy("Resources/PrivacyInfo.xcprivacy")
        ],
        swiftSettings: [
            .enableUpcomingFeature("StrictConcurrency")
        ]
    ),
    .testTarget(
        name: "AmplifyS3ClientTests",
        dependencies: [
            "AmplifyS3Client",
            .target(name: "AmplifyFoundation"),
            .target(name: "AmplifyFoundationBridge"),
            .product(name: "AWSS3", package: "aws-sdk-swift"),
            .product(name: "ClientRuntime", package: "smithy-swift"),
            .product(name: "Smithy", package: "smithy-swift"),
            .product(name: "SmithyHTTPAPI", package: "smithy-swift"),
            .product(name: "SmithyIdentity", package: "smithy-swift"),
            .product(name: "SmithyRetries", package: "smithy-swift"),
            .product(name: "SmithyRetriesAPI", package: "smithy-swift"),
            .product(name: "SmithySerialization", package: "smithy-swift"),
            .product(name: "SQLite", package: "SQLite.swift"),
        ],
        path: "AmplifyClients/AmplifyS3Client/Tests/UnitTests"
    ),
]

let foundationTargets: [Target] = [
    .target(
        name: "AmplifyFoundation",
        dependencies: [],
        path: "AmplifyFoundation/Sources"
    ),
    .testTarget(
        name: "AmplifyFoundationTests",
        dependencies: ["AmplifyFoundation"],
        path: "AmplifyFoundation/Tests"
    ),
]

let foundationBridgeTargets: [Target] = [
    .target(
        name: "AmplifyFoundationBridge",
        dependencies: [
            "AmplifyFoundation",
            .product(name: "AWSClientRuntime", package: "aws-sdk-swift")
        ],
        path: "AmplifyFoundationBridge/Sources"
    ),
    .testTarget(
        name: "AmplifyFoundationBridgeTests",
        dependencies: [
            "AmplifyFoundationBridge"
        ],
        path: "AmplifyFoundationBridge/Tests"
    ),
]

var targets: [Target] = []
targets.append(contentsOf: amplifyTargets)
targets.append(contentsOf: apiTargets)
targets.append(contentsOf: authTargets)
targets.append(contentsOf: dataStoreTargets)
targets.append(contentsOf: storageTargets)
targets.append(contentsOf: geoTargets)
targets.append(contentsOf: analyticsTargets)
targets.append(contentsOf: recordCacheTargets)
targets.append(contentsOf: kinesisTargets)
targets.append(contentsOf: firehoseTargets)
targets.append(contentsOf: connectTargets)
targets.append(contentsOf: eventEnrichmentTargets)
targets.append(contentsOf: pushNotificationsTargets)
targets.append(contentsOf: internalPinpointTargets)
targets.append(contentsOf: predictionsTargets)
targets.append(contentsOf: loggingTargets)
targets.append(contentsOf: cloudWatchLoggingClientTargets)
targets.append(contentsOf: cognitoClientTargets)
targets.append(contentsOf: s3ClientTargets)
targets.append(contentsOf: foundationTargets)
targets.append(contentsOf: foundationBridgeTargets)

let package = Package(
    name: "Amplify",
    platforms: platforms,
    products: [
        .library(
            name: "Amplify",
            targets: ["Amplify"]
        ),
        .library(
            name: "AWSPluginsCore",
            targets: ["AWSPluginsCore"]
        ),
        .library(
            name: "AWSAPIPlugin",
            targets: ["AWSAPIPlugin"]
        ),
        .library(
            name: "AWSCognitoAuthPlugin",
            targets: ["AWSCognitoAuthPlugin"]
        ),
        .library(
            name: "AWSDataStorePlugin",
            targets: ["AWSDataStorePlugin"]
        ),
        .library(
            name: "AWSS3StoragePlugin",
            targets: ["AWSS3StoragePlugin"]
        ),
        .library(
            name: "AWSLocationGeoPlugin",
            targets: ["AWSLocationGeoPlugin"]
        ),
        .library(
            name: "AWSPinpointAnalyticsPlugin",
            targets: ["AWSPinpointAnalyticsPlugin"]
        ),
        .library(
            name: "AWSPinpointPushNotificationsPlugin",
            targets: ["AWSPinpointPushNotificationsPlugin"]
        ),
        .library(
            name: "AWSPredictionsPlugin",
            targets: ["AWSPredictionsPlugin"]
        ),
        .library(
            name: "CoreMLPredictionsPlugin",
            targets: ["CoreMLPredictionsPlugin"]
        ),
        .library(
            name: "AWSCloudWatchLoggingPlugin",
            targets: ["AWSCloudWatchLoggingPlugin"]
        ),
        .library(
            name: "AmplifyKinesisClient",
            targets: ["AmplifyKinesisClient"]
        ),
        .library(
            name: "AmplifyFirehoseClient",
            targets: ["AmplifyFirehoseClient"]
        ),
        .library(
            name: "AmplifyConnectClient",
            targets: ["AmplifyConnectClient"]
        ),
        .library(
            name: "AmplifyEventEnrichmentClient",
            targets: ["AmplifyEventEnrichmentClient"]
        ),
        .library(
            name: "AmplifyCloudWatchClient",
            targets: ["AmplifyCloudWatchClient"]
        ),
        // Experimental: the whole public surface is `@_spi(AmplifyExperimental)`, as with
        // AmplifyCloudWatchClient. Its integration host app links it through this product.
        .library(
            name: "AmplifyCognitoClient",
            targets: ["AmplifyCognitoClient"]
        ),
        // Experimental, as AmplifyCognitoClient: the user context data for Cognito requests an app sends itself.
        .library(
            name: "AmplifyCognitoASF",
            targets: ["AmplifyCognitoASF"]
        ),
        // Experimental: the whole public surface is `@_spi(AmplifyExperimental)`.
        .library(
            name: "AmplifyS3Client",
            targets: ["AmplifyS3Client"]
        ),
        .library(
            name: "AmplifyFoundation",
            targets: ["AmplifyFoundation"]
        ),
        .library(
            name: "AmplifyFoundationBridge",
            targets: ["AmplifyFoundationBridge"]
        ),
    ],
    dependencies: dependencies,
    targets: targets,
    // Every target builds in the Swift 6 language mode, so strict concurrency checking is enforced
    // package-wide rather than per target. Set last in this migration: until it flips, `Sendable`
    // violations are warnings, which is what let the preceding changes land incrementally.
    swiftLanguageModes: [.v6]
)
