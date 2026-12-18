# AmplifyS3Client integration tests

`AmplifyS3ClientIntegrationTests` runs inside this host app on iOS and tvOS. The app gives the Cognito plugin a
keychain and lets background `URLSession`s work.

## Backend

The tests use the V2 storage plugin's integration backend, a Gen1 `amplifyconfiguration.json` with a bucket that guests
can use. The harness reads the bucket and region from `storage.plugins.awsS3StoragePlugin`, configures
`AWSCognitoAuthPlugin` from the same file, and signs requests with its guest credentials. Every object a test touches
is under `public/s3-client-integ/<UUID>/`. Paths built from the identity ID use the guest's, under that same prefix,
since guests can only reach `public/`.

Tests remove what they write when they end, but a run that crashes or times out leaves its objects behind. So the bucket
needs a lifecycle rule on `public/s3-client-integ/` that expires objects, and aborts incomplete multipart uploads, after
a day. If the bucket has versioning on, a removal, a test's own included, only adds a delete marker and keeps the
object's versions, so the rule must also expire noncurrent versions, and remove expired object delete markers, under
that prefix. On CI that is the V2 storage backend's bucket, which its owners configure.

## Running locally

1. Put `AWSS3StoragePluginTests-amplifyconfiguration.json` in `~/.aws-amplify/amplify-ios/testconfiguration/`. CI
   downloads it from the `storage` folder of the integration-test configuration. To make your own, follow the first
   section, "Schema: AWSS3StoragePluginIntegrationTests" (Gen1), of
   `AmplifyPlugins/Storage/Tests/StorageHostApp/AWSS3StoragePluginIntegrationTests/README.md`: its step 4 copies
   `amplifyconfiguration.json` under this name. The harness doesn't read its Gen2 section's `amplify_outputs.json`.
2. Run the scheme from this folder:

   ```bash
   xcodebuild test -scheme AmplifyS3ClientIntegrationTests -skipPackagePluginValidation \
     -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
   ```

A build phase copies only that file into the test bundle's `testconfiguration/`, replacing the copy from the last
build. Without the file, the build warns that the tests will fail, and they fail rather than skip.

## CI

`.github/workflows/integ_test_s3_client.yml` runs the scheme on iOS and tvOS. `integ_test.yml` calls it on pull
requests to `main` that change `AmplifyClients/AmplifyS3Client/`, and on every push to `main` and manual run.

The scheme's test plan, `AmplifyS3ClientIntegrationTests.xctestplan`, fails a test that runs for more than 5 minutes.
A hung test then fails by name, and the retries run it again, instead of the job reaching its 60-minute limit.

`build_s3_client_host_app.yml` builds the scheme for testing, without running it, on iOS and tvOS for every pull
request to `feat/amplify-s3-client` or a `feat/s3-client-*` branch, with no backend and no credentials.
