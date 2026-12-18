# AmplifyClients — Agent Guide

## Overview

Amplify Clients are **standalone AWS service clients** independent of the core `Amplify` framework. Unlike category plugins (which require `Amplify.configure()` and the plugin system), Amplify Clients are self-contained libraries that can be used directly.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│  Amplify Clients  (e.g., AmplifyKinesisClient)          │
│  High-level APIs, actor-based, retry                    │
├─────────────────────────────────────────────────────────┤
│  AmplifyRecordCache  (Shared Caching Layer)             │
│  SQLite-backed record buffering, used by Kinesis and    │
│  Firehose                                               │
├─────────────────────────────────────────────────────────┤
│  AmplifyFoundation  (Protocol Layer)                    │
│  Pure Swift protocols — zero external deps              │
│  Credentials, Logging, Errors, Metadata                 │
├─────────────────────────────────────────────────────────┤
│  AmplifyFoundationBridge  (Adapter Layer)               │
│  Foundation ↔ AWS SDK type adapters                     │
│  Credential converters, User-Agent injection            │
├─────────────────────────────────────────────────────────┤
│  AWS SDK  (aws-sdk-swift)                               │
└─────────────────────────────────────────────────────────┘
```

**Current rule**: Clients depend on `AmplifyFoundation` + `AmplifyFoundationBridge`. They may eventually depend on types from `Amplify` core (e.g., error types), but should avoid depending on `AWSPluginsCore` or the plugin registration system.

## AmplifyFoundation (`AmplifyFoundation/Sources/`)

Zero-dependency protocol layer providing:

**Credentials** — `AWSCredentials`, `AWSTemporaryCredentials`, `AWSCredentialsProvider` (async resolution), and `AccessTokenProvider` (user pool access tokens; experimental SPI, like `CredentialsError`)

**Logging** — `Logger` protocol with `error`/`warn`/`info`/`debug`/`verbose` levels. `BroadcastLogger` routes to multiple `LogSinkBehavior` sinks. `AmplifyOSLogSink` provides os.log integration.

**Errors** — `AmplifyError` protocol requiring `errorDescription` + `recoverySuggestion` + `underlyingError`

**Metadata** — `AmplifyMetadata.version` and `.platformName`

Design: zero framework coupling, no external deps, async/await first, `Sendable` everywhere.

## AmplifyFoundationBridge (`AmplifyFoundationBridge/Sources/`)

Depends on: `AmplifyFoundation`, `AWSClientRuntime`

**Credential adapters** — Four bidirectional adapters:
- `FoundationToSDKCredentialsAdapter` / `SDKToFoundationCredentialsAdapter` (Smithy)
- `FoundationToCRTCredentialsAdapter` / `CRTToFoundationCredentialsAdapter` (CRT)

Each conforms to both Foundation and SDK protocols simultaneously.

**`UserAgentClientEngine`** — HTTP client wrapper that injects `lib/amplify-swift#<version>` into User-Agent headers.

## Shared internals (`AmplifyClients/Internal/`)

Internal modules that clients share with the plugins. They must be Amplify-free (no `Amplify`, no `AWSPluginsCore`), and a client must never depend on a target whose path is under `AmplifyPlugins/`, so shared code lives here instead.

- `InternalAmplifyKeychain/` — `Sources/` (the keychain implementation used by `AWSPluginsCore` and `AmplifyCognitoClient`) and `Tests/`
- `AmplifyKeychainTestCommon/` — the in-memory keychain fake, for test targets only
- `InternalAWSCognitoAuth/` — `Sources/` (the Cognito engine: state machine, actions, credential store; used by `AWSCognitoAuthPlugin` and `AmplifyCognitoClient`). Depends on `AmplifyFoundation`, `InternalAmplifyKeychain`, `AmplifySRP`, `AmplifyBigInteger`, `AmplifyCognitoASF` and the Cognito SDK products. `scripts/cognito-engine/check_engine_deps.py --stage final` enforces what it must never reach: `Amplify`, `AWSPluginsCore`, `InternalAmplifyCredentials` and `AmplifyCognitoClient` (in its dependency closure or as an import), or any target whose path is under `AmplifyPlugins/`. Its tests live in `AWSCognitoAuthPluginUnitTests`
- `AmplifySRP/` — `Sources/` (SRP client state and HKDF, used by the engine). Depends only on `AmplifyBigInteger`. Its tests live in `AWSCognitoAuthPluginUnitTests` (`SRPTests/`)
- `AmplifyBigInteger/` — `Sources/` (big-integer arithmetic over libtommath) and `Tests/` (`AmplifyBigIntegerTests`). Depends only on `libtommathAmplify`
- `AmplifyCognitoASF/` — the one internal module that is also a product, `AmplifyCognitoASF`. `Sources/` (the advanced-security user context data: `CognitoUserContextData`, public under `@_spi(AmplifyExperimental)`, the replacement for the AWS SDK for iOS's `AWSCognitoIdentityProviderASF`, and the `package` encoder and device and app readers the engine uses, so both send the same data; its `CognitoIdentityProviderClient` interceptor, `interceptorProvider(deviceId:)`, needs the SDK, so it lives in `AmplifyCognitoClient`, in `Sources/Providers/CognitoUserContextData+InterceptorProvider.swift`, which re-exports this module, with its tests in `AmplifyCognitoClientTests`' `UserContextDataInterceptorTests.swift` and `UserContextDataInterceptorImportTests.swift`) and `Tests/` (`AmplifyCognitoASFTests`, over fixed doubles; the system readers and the engine's format are tested in `AWSCognitoAuthPluginUnitTests`, in `EngineFoundationTests/EngineDeviceInfoTests.swift` and `CognitoASFTests/`). Depends only on `AmplifyAvailability`
- `libtommathAmplify/` — `Sources/`, the vendored libtommath C library (prefixed `amplify_`)
- `AmplifyAvailability/` — `Sources/`, a C module that reports the deployment target's minimum OS version (used for the ASF app info)

## AmplifyKinesisClient (Reference Implementation)

Location: `AmplifyClients/AmplifyKinesisClient/`
Deps: `AmplifyFoundation`, `AmplifyFoundationBridge`, `SQLite.swift`, `AWSKinesis`

### Public API

```swift
public class AmplifyKinesisClient {
    init(region: String, credentialsProvider: any AmplifyFoundation.AWSCredentialsProvider, options: Options = Options()) throws
    @discardableResult func record(data: Data, partitionKey: String, streamName: String) async throws -> RecordData
    func flush() async throws -> FlushData
    func enable() async / func disable() async
    func clearCache() async throws -> ClearCacheData
    func getKinesisClient() -> AWSKinesis.KinesisClient  // escape hatch
}
```

### Error Type

```swift
public enum KinesisError: AmplifyError {
    case cache(ErrorDescription, RecoverySuggestion, Error?)
    case cacheLimitExceeded(ErrorDescription, RecoverySuggestion, Error?)
    case validation(ErrorDescription, RecoverySuggestion, Error?)
    case credentials(ErrorDescription, RecoverySuggestion, Error?)
    case unknown(ErrorDescription, RecoverySuggestion, Error?)
}
```

May gain cases in a minor release (`@unknown default`). `.credentials` is a flush whose credentials provider threw
AmplifyFoundation's `CredentialsError`: `RecordClient` (shared with Firehose) stops the flush and acts on the error's
`disposition` (see `RecordClient.flush()`). So these two GA clients depend on that experimental-SPI property, and on
how a provider maps its states to it (the Cognito client's credentials provider, in
`AmplifyCognitoClient/Sources/Providers/`): changing either changes what a GA client does with cached records. Treat it
as a GA behaviour change, with a release-notes line.

## Building a New Amplify Client

### Directory structure

```
AmplifyClients/Amplify<Service>Client/
├── Sources/
│   ├── Amplify<Service>Client.swift      # Public facade
│   └── Support/                           # Error type, actors, protocols, impls
├── Tests/
│   └── UnitTests/
```

Integration tests are not co-located per client. `AmplifyConnectClient` has its own host app under `Tests/ConnectClientHostApp/`, `AmplifyCognitoClient` has its own under `Tests/IntegrationTests/CognitoClientHostApp/`, `AmplifyCloudWatchClient` has its own under `Tests/IntegrationTests/CloudWatchLoggingClientHostApp/`, `AmplifyS3Client` has its own under `Tests/IntegrationTests/S3ClientHostApp/`, Kinesis and Firehose share `AmplifyClients/Tests/IntegrationTests/KinesisFirehoseClientHostApp/`, and `AmplifyEventEnrichmentClient` has unit tests only.

### Package.swift target

```swift
.target(
    name: "Amplify<Service>Client",
    dependencies: ["AmplifyFoundation", "AmplifyFoundationBridge",
                    // Add "AmplifyRecordCache" (+ the SQLite product) only if the
                    // client buffers records locally, as Kinesis and Firehose do.
                    .product(name: "AWS<Service>", package: "aws-sdk-swift")],
    path: "AmplifyClients/Amplify<Service>Client/Sources",
    resources: [.copy("Resources/PrivacyInfo.xcprivacy")],
    swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
)
```

### Architectural rules

| Rule | Details |
|------|---------|
| Minimal deps | Import `AmplifyFoundation` + `AmplifyFoundationBridge`; may use `Amplify` core types if needed, avoid `AWSPluginsCore` |
| Actor internals | All mutable shared state in actors |
| Strict concurrency | Enable flag, all types `Sendable` |
| Protocol-driven | Abstract storage/network/scheduler behind protocols |
| `AmplifyError` errors | Public error enum with `errorDescription` + `recoverySuggestion` |
| Credentials via Foundation | Accept `AWSCredentialsProvider`, convert via Bridge adapters |
| User-Agent injection | Use `UserAgentClientEngine` for HTTP requests |
| Escape hatch | Expose the underlying AWS SDK client |
| Configurable | `Options` struct with sensible defaults |
| Testable | In-memory storage alternatives, mock senders |

### Wiring credentials + User-Agent

```swift
let sdkCredentials = FoundationToSDKCredentialsAdapter(provider: credentialsProvider)
var config = try AWS<Service>.<Service>Client.<Service>ClientConfiguration(
    region: region, credentialIdentityResolver: sdkCredentials
)
config.httpClientEngine = UserAgentClientEngine(
    target: config.httpClientEngine,
    additionalMetadata: ["md/amplify-<service>"]
)
```

Do not append the version here — `UserAgentClientEngine` already injects `lib/amplify-swift#<version>`, so adding `AmplifyMetadata.version` to the `md/` segment stamps it twice.
