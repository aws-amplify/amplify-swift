# AmplifyS3Client (beta)

`AmplifyS3Client` is a standalone Amazon S3 client. You construct it with a credentials provider and a bucket, and
hold it, like the other clients in `AmplifyClients`. It needs no `Amplify.configure()` and no Storage plugin.

It uploads files and in-memory data, with one PUT or as a multipart upload, and downloads objects to a file or into
memory, with progress, pause, resume and cancel. Uploads and file downloads are saved in a transfer store for their
bucket, so they survive the app: on iOS, tvOS and watchOS they run in a background `URLSession`, which the system
carries on while the app is suspended, and after the system ends the app, and the next launch picks them up with
`listTransfers(options:)`. It also presigns URLs, and reads the properties of, lists, removes and copies objects.

## Contents

- [Status](#status)
- [Feedback](#feedback)
- [Install](#install)
- [Create a client](#create-a-client)
- [Paths and buckets](#paths-and-buckets)
- [Uploads and downloads](#uploads-and-downloads)
- [URLs, properties, lists, removal and copy](#urls-properties-lists-removal-and-copy)
- [Transfers across launches](#transfers-across-launches)
- [Background events (iOS, tvOS and watchOS)](#background-events-ios-tvos-and-watchos)
- [Permissions and the lifecycle rule](#permissions-and-the-lifecycle-rule)
- [The credentials provider](#the-credentials-provider)
- [Signing a user out](#signing-a-user-out)
- [Files the client keeps](#files-the-client-keeps)
- [Errors](#errors)
- [Escape hatch and logging](#escape-hatch-and-logging)
- [Testing background transfers on a device](#testing-background-transfers-on-a-device)
- [Known limitations](#known-limitations)

## Status

| | |
|---|---|
| Stage | Beta, for feedback |
| API | Behind `@_spi(AmplifyExperimental)`. Any release may change or remove it |
| Platforms | iOS 15, macOS 12, tvOS 15, watchOS 9 and visionOS 1, or later. Transfers run in a background `URLSession` on iOS, Mac Catalyst included, tvOS and watchOS, and in a default one on macOS and visionOS. The unit tests run on all five platforms, and the integration tests against S3 on iOS and tvOS. What happens when the system ends and relaunches the app can't be tested automatically, and hasn't been checked on a device yet: check it in your app with [Testing background transfers on a device](#testing-background-transfers-on-a-device) |
| Configuration | The `storage` section of a Gen 2 `amplify_outputs.json`, or a configuration built in code. A Gen 1 `amplifyconfiguration.json` is refused with `S3Error.configuration` |
| App extensions | The request APIs work in an app extension. The transfer APIs and `listTransfers` fail there with `S3Error.configuration`. A watch app's WatchKit extension isn't counted as one |
| Amplify categories | Independent of `Amplify.Storage`: the Storage plugin doesn't use this client, and the two share no transfers and no background session |

`S3Error` may gain cases in a minor release. Include `@unknown default` when you switch over it.

## Feedback

We want to hear what works, what doesn't, and what is confusing.

Open a GitHub issue on [aws-amplify/amplify-swift](https://github.com/aws-amplify/amplify-swift/issues) and put
`AmplifyS3Client` in the title.

Useful things to include: the API you called, what you expected, what happened, the `S3Error` case with its
`errorDescription`, `recoverySuggestion`, `statusCode` and `s3ErrorCode`, the platform, and whether the app was in the
background or had been relaunched. Don't include credentials, presigned URLs, identity IDs, or object keys and file
paths that name a user.

## Install

Add the package with Swift Package Manager and link the `AmplifyS3Client` product. The examples here sign requests
with an `AmplifyCognitoClient` session's credentials, so they link `AmplifyCognitoClient` too. Link `AmplifyFoundation`
if you name the `AWSCredentialsProvider` protocol yourself, or add a log sink.

Pin the release exactly: any release may change or remove this beta API. One version applies to the whole package,
so the pin also sets the version of the Storage plugin and the other Amplify libraries your app uses.

At a release tag the snippet names that release: the release process writes it. On the `main` branch, and at an
unstable tag, the guide can be ahead of the release the snippet names, and `<version>` means no release has this
client yet: read the guide at the tag you install, and install that tag.

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/aws-amplify/amplify-swift", exact: "<version>")
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "AmplifyS3Client", package: "amplify-swift"),
            .product(name: "AmplifyCognitoClient", package: "amplify-swift")
        ]
    )
]
```

In Xcode, use **File > Add Package Dependencies**, enter the repository URL, and choose the **Exact Version**
dependency rule with the release's version.

Import the client with the SPI:

```swift
@_spi(AmplifyExperimental) import AmplifyS3Client

// Only where you name CredentialsError, as under S3Error.credentials:
@_spi(AmplifyExperimental) import AmplifyFoundation
```

To name the `AWSCredentialsProvider` protocol or add a log sink, a plain `import AmplifyFoundation` is enough.

## Create a client

```swift
@_spi(AmplifyExperimental) import AmplifyCognitoClient
@_spi(AmplifyExperimental) import AmplifyS3Client

struct NoIdentityID: Error {}

// The Cognito session whose AWS credentials sign the requests.
let cognito = try AmplifyCognitoClient(configuration: try AmplifyCognitoClientConfiguration())

// AmplifyS3ClientConfiguration() reads the storage section of amplify_outputs.json in the main bundle.
let storage = try AmplifyS3Client(
    credentialsProvider: cognito.credentialsProvider,
    clientConfiguration: try AmplifyS3ClientConfiguration(),
    options: .init(identityIDProvider: {
        guard let identityID = try await cognito.fetchAuthSession().identityId else {
            throw NoIdentityID()
        }
        return identityID
    })
)
```

A signed-out `AmplifyCognitoClient` session's `credentialsProvider` throws `notSignedIn`, so each call fails with
`S3Error.credentials`: unlike the Auth plugin, which the Storage plugin signs with, it doesn't fall back to guest
credentials on its own. For guest access, call `try? await cognito.fetchAuthSession()` once before the first call, and
again after a sign-out, so that the session becomes a guest, if its identity pool allows guests (see the Cognito
client's README).

The configuration names the default bucket and its region, and the buckets `S3Bucket.fromOutputs(name:)` can name:
the `storage` section's `bucket_name`, `aws_region` and `buckets`. For another file, pass its name without `.json`:
`AmplifyS3ClientConfiguration(from: "amplify_outputs.staging", bundle: .main)`. The initializer throws
`S3Error.configuration` naming the problem: a missing file, a Gen 1 file, a missing `storage` section or key, or two
different buckets with one name. To configure without a file:

```swift
let configuration = AmplifyS3ClientConfiguration(
    region: "us-east-1",
    bucket: "my-app-media",
    buckets: ["archive": S3BucketInfo(bucketName: "my-app-archive", region: "eu-west-1")]
)
```

Creating the client throws `S3Error.validation` for an invalid configuration or option, such as an empty region. It
opens no transfer store and no `URLSession`: a bucket's store and session open with the bucket's first transfer,
`listTransfers` call or background event. As in the other Amplify clients, building the SDK configuration reads the
shared AWS config and credentials files, but not the endpoint URLs they or the `AWS_ENDPOINT_URL` variables set:
requests and presigned URLs go to S3 unless `configureClient` sets `endpoint`.

### Options

| Option | Default | What it does |
|---|---|---|
| `identityIDProvider` | `nil` | Returns the identity ID that `S3Path.fromIdentityID` paths are built with, asked once per call. Without it, such a path fails with `S3Error.configuration`, and an identity ID that is empty or blank, or has a "/" or a control character, fails it with `S3Error.credentials` |
| `defaultURLExpiration` | `900` | How long a `getURL` URL is valid when its options set no expiry, in seconds, from 1 to 2^63. S3 refuses a URL valid for more than 604,800 seconds (7 days): the client signs one anyway and logs a warning, and a default above that also logs one when the client is created |
| `useAccelerateEndpoint` | `false` | Whether presigned data requests, the transfers' and `getURL`'s, use S3 Transfer Acceleration. A call's options can override it |
| `multipartUploadThreshold` | 5 MiB | Uploads larger than this many bytes are multipart uploads; from 0 to 5 GiB |
| `multipartUploadPartSize` | 5 MiB | The part size, from 5 MiB to 5 GiB, doubled while an upload would need 10,000 parts or more |
| `progressStallTimeout` | `.disabled` | Fails an upload that sends no bytes for this long, `.seconds(_:)`, finite and greater than 0, with `S3Error.transfer`. Once a PUT has sent its whole body, the wait for S3's response is left to the request's timeout. It counts from when a request is handed to URLSession, so one that URLSession holds back stalls too: past its connections per host, 4 on iOS and 6 on macOS by default, which every transfer to the bucket's host counts against, downloads included, and which one multipart upload's 4 parts can take on iOS; or in a background session that starts it later. For many transfers to one bucket at once, use a timeout longer than the transfers ahead take, or leave it off. An upload's options can override it, or turn it off with `.disabled`; their `nil` uses this one |
| `cacheIdentifier` | `nil` | Keeps this client's transfers apart from other clients' in the bucket: it lists, resumes and cleans up only the transfers of clients with the same identifier, or, if `nil`, of clients with none. Give each user's client its own, such as the user's identity ID, so that no user's saved transfers are listed to, or resumed with the credentials of, another user's client. An empty one is refused with `S3Error.validation` |
| `configureClient` | `nil` | Customizes the S3 SDK client's configuration. See [Escape hatch and logging](#escape-hatch-and-logging) |

For an app whose users sign in, create a client for each signed-in user, once they have signed in, and close it when
they sign out (see [Signing a user out](#signing-a-user-out)). With the user's identity ID as its `cacheIdentifier`, no
other user's client lists or resumes the transfers it saves:

```swift
// The signed-in user's client: their identity ID builds their paths and keeps their transfers apart.
guard let identityID = try await cognito.fetchAuthSession().identityId else {
    throw NoIdentityID()
}
let userStorage = try AmplifyS3Client(
    credentialsProvider: cognito.credentialsProvider,
    clientConfiguration: try AmplifyS3ClientConfiguration(),
    options: .init(identityIDProvider: { identityID }, cacheIdentifier: identityID)
)
```

Its identity ID provider keeps returning that user's ID, so even a call made after another user has signed in to the
session never builds that user's paths, nor saves their transfers under this user's identifier.

## Paths and buckets

An `S3Path` names an object's key:

- `.fromString("public/photo.jpg")` uses the key exactly as given.
- `.fromIdentityID { identityID in "media/\(identityID)/photo.jpg" }` builds it from the identity ID that
  `identityIDProvider` returns.

The samples here use paths under `media/<identity ID>/`, which the access rule in
[Amplify Gen 2's default access](#amplify-gen-2s-default-access) grants each signed-in user. If your access rules grant
other paths, change the samples' paths to match: with a `public/*` rule, for example, use
`.fromString("public/photo.jpg")`.

A key is used as given, never trimmed, and is refused, with `S3Error.validation`, only if it is empty, starts with "/"
or is longer than 1,024 bytes in UTF-8, S3's limit. A key that ends in "/", such as a folder marker the S3 console
creates, reaches S3 with its "/". `removeMany` also refuses a key with a character that XML 1.0 can't carry, such as
U+0001, since it sends its keys as XML, and in a directory bucket, whose name ends in "--x-s3", or through its access
point, "--xa-s3", one that is all whitespace or has a control character other than a tab, line feed or carriage
return, since S3 then refuses the whole batch: remove that object with `remove(path:)`.

A call uses `clientConfiguration.bucket` unless its options name another: `S3Bucket.fromOutputs(name: "archive")` for
one in `clientConfiguration.buckets`, or `S3Bucket.fromBucketInfo(S3BucketInfo(bucketName:region:))` for any other. A
bucket name is 3 to 255 letters, digits, periods, hyphens and underscores: name an access point by its alias, not its
ARN, which is refused with `S3Error.validation`.

## Uploads and downloads

```swift
let photo = URL(fileURLWithPath: "/path/to/photo.jpg")
let upload = storage.uploadFile(
    path: .fromIdentityID { identityID in "media/\(identityID)/photo.jpg" },
    local: photo,
    options: .init(contentType: "image/jpeg")
)
for await progress in upload.progress {
    print(progress.state, progress.fractionCompleted ?? 0)
}
let uploaded = try await upload.value
print(uploaded.item.path, uploaded.item.eTag ?? "")

let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
let download = storage.downloadFile(
    path: .fromIdentityID { identityID in "media/\(identityID)/report.pdf" },
    local: documents.appendingPathComponent("report.pdf")
)
let downloaded = try await download.value
print(downloaded.localURL)
```

The transfer APIs return an `S3Operation` at once and never throw: every error, a validation error included, comes
through its `value`. Any number of tasks can await `value`, and each access to `progress` is a new stream: the latest
snapshot, then the updates, ending after the last one. A slow consumer skips to the newest snapshot, but always gets
the last one. A stream doesn't carry the result: keep the operation to read `value`. Before iOS and tvOS 15.4 and macOS
12.3, a stream that is dropped or broken out of stays attached until its transfer ends, as if its consumer still read
it, and so keeps a paused transfer's transfer store and URLSession open: there, a loop lets go of its stream only if
its task is cancelled while, or before, the loop waits for a snapshot.

- `uploadFile(path:local:options:)` sends a file with one PUT when it is at most `multipartUploadThreshold` bytes, and
  as a multipart upload when it is larger, or has `serverSideEncryption`. A PUT sends a hard link to the file that the
  client makes in its staging directory, so deleting or replacing the file doesn't stop an attempt in flight, unless the
  file is on another volume, where it is sent from its own path; a multipart upload sends a copy of each part. Each
  later attempt, and each part, reads the file again, so it must stay where it is, unchanged and readable, until the
  upload ends; otherwise the upload fails with `S3Error.localFile`. An upload that may run while the device is locked,
  as in the background, needs a file that can be read then, as with `completeUntilFirstUserAuthentication` protection:
  with `complete` protection, it fails with `S3Error.localFile` once it reads the file while the device is locked, as
  for its next part.
- `uploadData(path:data:options:)` first resolves the key, then writes the data to a file of the client's, then uploads
  that file as `uploadFile` does. If the device reports less room than the data needs, it fails with `S3Error.localFile`
  before it writes anything.
- `downloadFile(path:local:options:)` writes the object, or a byte range of it, to `local` once every byte has arrived,
  replacing a file there in one step. A byte range is `.closed(0 ... 1_023)`, both ends included, or `.from(1_024)`, to
  the object's end without knowing its size. A symbolic link at `local` is replaced, not what it points to, and the new
  file takes its directory's protection class, or the replaced file's if that is stronger. On another volume than the
  client's staging directory, as a Mac's external drive, the download is first copied to a hidden file beside `local`,
  or, where the app may write only `local` itself, to the volume's temporary-items folder. A partial copy that the app's
  end leaves beside `local` is deleted the next time the bucket's store is read, but one in temporary-items isn't.
- `downloadData(path:options:)` returns the bytes in memory. It isn't saved, so it doesn't survive the app: a background
  session may still finish its GET once the app has ended, and the bytes are then deleted unread. It is cancelled once
  nothing holds its operation or one of its progress streams. Before iOS and tvOS 15.4 and macOS 12.3, a progress stream
  that is dropped or broken out of keeps it running to the end: call `cancel()` before letting go of the operation. For
  a large object, use `downloadFile`.

Both downloads return the object's bytes as S3 stores them, not decoded for a `Content-Encoding` such as gzip, as the
Storage plugin's downloads are.

The operation's controls return at once and apply in call order:

- `pause()`: a download keeps what it has, and continues from there on `resume()` when it can. An upload's PUT is
  cancelled and, on `resume()`, sent again from the first byte, though a PUT stopped after its last byte may already
  be stored, and a versioned bucket then keeps both copies; a multipart upload keeps the parts S3 has.
- `cancel()`: `value` throws `S3Error.cancelled`, unless the transfer finishes first.
- Cancelling a task that awaits `value` makes only that task throw `CancellationError`; the transfer goes on, unless it
  is a `downloadData` that nothing else holds, as in `try await storage.downloadData(path: path).value`: it is then
  cancelled with that task, since nothing could get its result.

A failed attempt is retried after a backoff when S3 or the network may let the next one succeed: up to 3 times, up to
7 when S3 asks for fewer requests, and up to 9, over 45 to 90 seconds, when the device has no network connection or
loses it, with backoffs of up to 20 seconds. A request whose presigned URL expired while it waited to be sent is
presigned again without counting. A presign whose credentials provider failed for a reason that may pass, with a
`CredentialsError` that says to retry with backoff or a network failure, is retried as a failed attempt is, a
multipart part's within that part's count; a signed-out user, an expired session or a misconfigured provider fails the
transfer at once. A download's retry continues from the bytes URLSession kept, when it kept them. These counts are the
client's own, for the presigned PUTs, GETs and parts. A multipart upload's CompleteMultipartUpload has a count of its
own, up to 9 retries over 45 to 90 seconds, and one that S3 answers with `NoSuchUpload` is checked with a HeadObject,
which needs `s3:GetObject`. The upload's other requests that the SDK sends, such as CreateMultipartUpload, retry as
the SDK's retry strategy says, twice by default, which `retryStrategyOptions` in `configureClient` changes.

On iOS, tvOS and watchOS, the background session holds a request until the device has a network connection, for up
to 7 days, so a transfer started offline waits there, where on macOS and visionOS it fails after its retries. To fail
sooner, cancel the operation on a timer of the app's own, or, for an upload, set `progressStallTimeout`. Each API's
documentation says what it sends, what it saves and what it throws.

## URLs, properties, lists, removal and copy

```swift
let photo = S3Path.fromIdentityID { identityID in "media/\(identityID)/photo.jpg" }

// A URL that anyone who has it can use to download the object for an hour, or until the credentials that signed it
// expire, if that is sooner.
let url = try await storage.getURL(path: photo, options: .init(expires: 3_600)).url

let item = try await storage.getProperties(path: photo)

let photos = S3Path.fromIdentityID { identityID in "media/\(identityID)/photos/" }
let page = try await storage.list(path: photos, options: .init(pageSize: 100))
let everything = try await storage.listAll(path: photos)

try await storage.remove(path: photo)
let removed = try await storage.removeMany(paths: [
    .fromIdentityID { identityID in "media/\(identityID)/a.jpg" },
    .fromIdentityID { identityID in "media/\(identityID)/b.jpg" },
])

try await storage.copy(
    source: .fromIdentityID { identityID in "media/\(identityID)/a.jpg" },
    destination: .fromIdentityID { identityID in "media/\(identityID)/copy-of-a.jpg" }
)
```

| API | What it does |
|---|---|
| `getURL(path:options:)` | Presigns a GET or PUT URL, valid for `expires` or `defaultURLExpiration`, in whole seconds from just before signing. Signing sends nothing to S3; with `validateObjectExistence`, a GET URL is signed only after a HeadObject finds the object. The URL stops working when the credentials that signed it expire. One valid for more than 7 days, which S3 refuses, is signed with a warning. A `.put` URL carries no server-side encryption, and a header that a `configureClient` interceptor adds before signing is signed into the URL, which then works only for a request that sends it |
| `getProperties(path:options:)` | One HeadObject: the size, last-modified date, ETag, content type, metadata and version ID |
| `list(path:options:)` | One ListObjectsV2 page of the keys that start with the path. Pass its `nextToken` to read the next |
| `listAll(path:options:)` | Every page, held in memory |
| `remove(path:options:)` | One DeleteObject. Removing a key that doesn't exist succeeds |
| `removeMany(paths:options:)` | DeleteObjects in batches of up to 1,000 keys, with what S3 reported for each key. If a cancel or a failed batch stops it after the first batch, it returns, with the keys S3 didn't answer for in `unsentPaths` |
| `copy(source:destination:options:)` | One CopyObject, done by S3, of a source up to 5 GiB, keeping its content type and metadata. A copy onto its source, the same bucket name and key, is refused with `S3Error.validation` |

`list` and `listAll` take a key prefix, used as given: "photos/" lists what is under that folder, and "photos" also
lists "photos2/a.jpg". An empty prefix is refused. `s3Client` can list a whole bucket, but only one in
`clientConfiguration.region`, and with credentials that may list it without a prefix, which Amplify's storage access
rules don't grant (see [Escape hatch and logging](#escape-hatch-and-logging)).

## Transfers across launches

`uploadFile`, `uploadData` and `downloadFile` save each transfer in its bucket's transfer store: as it starts, pauses,
resumes and ends, and, for a multipart upload, as S3 takes each part. On iOS, tvOS and watchOS the transfers run in
the bucket's background `URLSession`, which the system carries on while the app is suspended, and after it ends the app.
On macOS and visionOS they run in a default session, which stops with the app, and the next launch starts them again
from the store. On tvOS the store is in Caches, which the system can purge between launches, and with it the saved
transfers and staged files (see [Files the client keeps](#files-the-client-keeps)).

**Call `listTransfers(options:)` at launch for each bucket the app transfers in.** An earlier launch's transfers go
on only once this launch calls `listTransfers`, starts a transfer, or handles background events for their bucket:
that first call reads the bucket's store, opens its session and matches the session's tasks to their transfers.

```swift
// At launch, once for each bucket the app transfers in.
for transfer in try await storage.listTransfers() {
    switch transfer.kind {
    case .upload(let operation):
        Task {
            do {
                // A finished upload's value is there at once.
                let result = try await operation.value
                print("Uploaded", result.item.path)
            } catch {
                print("An upload failed:", error)
            }
        }
    case .download(let operation):
        Task {
            do {
                let result = try await operation.value
                print("Downloaded to", result.localURL)
            } catch {
                print("A download failed:", error)
            }
        }
    }
}
```

What a call returns, oldest first:

- Every `uploadFile`, `uploadData` and `downloadFile` transfer of the bucket that hasn't finished, of the clients with
  this client's `cacheIdentifier`, or with none if it has none: this launch's, from any such client of the bucket, and
  those in the store, whichever launch or such client started them. A client with another identifier lists its own. A
  transfer whose operation the app still holds comes back as that same instance. A transfer is listed once its object
  key is known. A transfer found in the store names the local file it was given, but may spell it otherwise, as `/var`
  for `/private/var` on a device: compare resolved paths, or match transfers by `transferID`.
- **Each finished transfer whose result reached no operation,** such as one that ended while the app wasn't running, or
  held only a progress stream of it, **is listed once,** by one call, with an operation whose `value` holds the result
  at once. Its record is then removed, so handle or keep what each call returns. A result that no call lists is kept for
  7 days after it was last saved, and removed at the first read of the store after that. At most 1,000 such results are
  kept in memory; past that, they wait in the store for its next read, as in a later launch.

What happens to the transfers in the store:

- A transfer that was running goes on with its task, if the session still has it, or starts its attempt again: an upload
  with one PUT from the file's first byte, a download from the first byte, and a multipart upload with the parts S3
  doesn't have. A paused transfer stays paused until `resume()`, unless its earlier task finished before the pause could
  stop it: it then completes with that task's result, as within a launch.
- A multipart upload of an earlier launch is first checked against S3 with ListParts and, if S3 no longer has the
  upload, with a HeadObject that tells whether it completed: the object counts as the upload's only if its ETag is the
  one S3 makes from the upload's part ETags, which needs every part's, it has the file's size, and S3 dated it no
  earlier than 15 minutes before the upload started. Otherwise the upload fails with `S3Error.notFound` (see
  [Permissions and the lifecycle rule](#permissions-and-the-lifecycle-rule)).
- An upload whose file is another file, a directory or not a regular file, or has another size or modification date
  than when it started, fails with `S3Error.localFile`, paused or not, and so does one whose file is missing, unless it
  is a paused `uploadFile` upload: that one stays paused, and `resume()` fails it only if the file is still missing
  then. A multipart upload that S3 has every part of still completes, and one that S3 no longer has completes, or fails
  with `S3Error.notFound`, as the HeadObject decides.
- On macOS and visionOS, a transfer that isn't paused, has no task left to go on with, and was last saved more than 7
  days before fails with `S3Error.transfer` instead of starting again. On iOS, tvOS and watchOS, whose background
  session may report an earlier launch's task's end only after it lists its tasks, only a multipart upload that S3 never
  gave an upload ID fails for its age; any other such transfer starts again. A paused transfer, and a multipart upload
  that S3 gave an upload ID, which the ListParts check above decides, are never failed for their age. These 7 days, and
  the 7 days a result or a failing abort is kept for, follow the device's clock.
- A transfer in the store that this version of the client can't go on from, such as a multipart upload whose saved
  part size it would now split differently, fails with `S3Error.transfer` and is listed once as a finished one; a
  multipart upload's abort is left to the cleanup below.
- A transfer of an earlier launch signs its requests with the credentials of an open client of its bucket in this launch
  with the transfer's `cacheIdentifier`, never a client's with another: one created for the bucket, as its default
  bucket or in `buckets`, or one that has started a transfer or listed transfers there. Until there is one, those
  requests wait, so create each signed-in user's client, with its identifier, at launch. It keeps that client's
  credentials provider, and its SDK configuration from `configureClient`, for the rest of the transfer, and an upload
  takes its `progressStallTimeout`.
- Once the tasks are matched and a client gives its credentials, the store is cleaned up: aborts that are owed are sent
  again, and staged files that no transfer needs are deleted.

If another process has the store open, as a second copy of a macOS app may, only this launch's transfers are listed, and
nothing is cleaned up: this process keeps its transfers in memory until every client that has started a transfer in the
bucket or listed its transfers is closed or released, and the bucket's transfers have ended, and the next call for the
bucket then opens the store again. If the store can't be read, as before the device's first unlock after a restart, only
this launch's transfers are listed too, but the next `listTransfers` call for the bucket, or the next opening of its
session, as for background events, reads the store again, and cleans it up then: an app that iOS may launch before the
first unlock can list the bucket's transfers again on `protectedDataDidBecomeAvailableNotification` (see
[Known limitations](#known-limitations)). A transfer whose task ended while the store couldn't be read and the session
was open starts its attempt again once the store is read. A transfer that the store can't save runs on in memory only.

If SQLite finds a bucket's store damaged, the client replaces it with an empty one: its transfers are lost, and their
multipart uploads are left to the lifecycle rule.

## Background events (iOS, tvOS and watchOS)

When a background session's tasks finish, or need the app, while it is suspended or not running, the system launches
or wakes the app in the background and asks it to handle the session's events. Pass an `AmplifyS3Client` session's
identifier to the client, then call the completion handler; hand any other identifier, with its completion handler, to
its owner:

```swift
import UIKit
@_spi(AmplifyExperimental) import AmplifyS3Client

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard AmplifyS3Client.isBackgroundSessionIdentifier(identifier) else {
            // Another session's: hand it, and the completion handler, to its owner.
            return
        }
        Task {
            await AmplifyS3Client.handleBackgroundEvents(identifier: identifier)
            completionHandler()
        }
    }
}
```

The task inherits the app delegate's main actor, so the completion handler runs on the main thread, as UIKit requires.
A SwiftUI app adds the delegate with `@UIApplicationDelegateAdaptor(AppDelegate.self)`.

On watchOS, call it with the `sessionIdentifier` of each `WKURLSessionRefreshBackgroundTask` that
`isBackgroundSessionIdentifier(_:)` accepts, then mark that task completed. Leave the other sessions' tasks to their
owners, which complete them:

```swift
import WatchKit
@_spi(AmplifyExperimental) import AmplifyS3Client

final class AppDelegate: NSObject, WKApplicationDelegate {
    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            guard let urlTask = task as? WKURLSessionRefreshBackgroundTask else {
                // The app's other background tasks.
                task.setTaskCompletedWithSnapshot(false)
                continue
            }
            guard AmplifyS3Client.isBackgroundSessionIdentifier(urlTask.sessionIdentifier) else {
                // Another session's: hand the task to its owner, which completes it.
                continue
            }
            let work = Task {
                await AmplifyS3Client.handleBackgroundEvents(identifier: urlTask.sessionIdentifier)
                urlTask.setTaskCompletedWithSnapshot(false)
            }
            // WatchKit doesn't say which thread calls it, so the closure is @Sendable.
            urlTask.expirationHandler = { @Sendable in work.cancel() }
        }
    }
}
```

A SwiftUI watch app adds the delegate with `@WKApplicationDelegateAdaptor(AppDelegate.self)`. The call can wait for up
to 20 seconds, and watchOS documents no time limit for a URL session background task, which may allow less. So the
sample keeps the call's `Task` and cancels it from the task's `expirationHandler`, which watchOS calls shortly before
the task's time runs out: the call then stops waiting, and returns once the records changed by then are saved.

What `handleBackgroundEvents(identifier:)` does:

- It needs no client, since the system can relaunch the app before the app creates one. It finds the bucket from the
  identifier, reads the bucket's transfer store and opens the bucket's session, which the system delivers the events
  to, unless the store is out of reach (below). The transfers in the store go on as [above](#transfers-across-launches).
- It returns once the session reports that the system has delivered every event, and the work those events started is
  done: a finished download moved to its file, a multipart upload's next parts started, a request that failed in a
  way worth retrying, such as with S3's 503 `SlowDown`, sent again if its backoff ends before the call stops waiting,
  and their records saved. It doesn't wait for a part whose retry then has to wait for a free slot, since a bucket's
  uploads run at most 4 parts at once: the parts that hold the slots are in the session.
- With an open client of the bucket, it also waits for the store's cleanup, if that runs then: its aborts, the records
  it saves or removes, its check of uploads' files and its listing of the staged files, but not the deletion of those
  that no transfer needs, which may come after it returns.
- It stops waiting 20 seconds after the call, or once its task is cancelled, and returns once the records changed by
  then are saved, so the completion handler runs even if the session never reports the end of the events. Reading the
  store and opening the session go on after a call that stopped first.
- A report from the 20 seconds before the call goes to one call, which then waits only for the work it started. A
  second call with that identifier waits for the next report, up to its 20 seconds, so call it once per identifier per
  wake.
- Each call waits for its own session's report, and calls with one identifier that are waiting when its report comes
  all return once the work is done.
- A transfer that needs credentials, as a multipart upload does to presign its next part, waits for an open client of
  its bucket with the `cacheIdentifier` it was saved under, and the call doesn't wait for one: without such a client, it
  can return before the upload's next parts start. **Create the app's clients at launch,** each signed-in user's with
  its identifier, in `application(_:didFinishLaunchingWithOptions:)`, in `applicationDidFinishLaunching()` on watchOS,
  or in the app's `init`, so a background relaunch has them. For a bucket the app reaches only through
  `S3Bucket.fromBucketInfo`, also call `listTransfers(options:)` for it at launch.
- If the bucket's store is out of reach, since it couldn't be read, as before the device's first unlock after a restart,
  or another process holds it, the call leaves the session closed, so that the session's events wait until the store is
  read. A store that couldn't be read is read again by the next call for the bucket, or its next `listTransfers` call:
  once it can be read, as after the first unlock, the call opens the session and handles the events. A transfer started
  in the bucket before then opens the session: the call then handles the events, and the earlier launch's transfers are
  matched to their tasks once the store is read, but one whose task ended before that starts its attempt again. A store
  that another process holds stays out of reach until this process's clients and transfers in the bucket are done, as
  [above](#transfers-across-launches).
- It returns what it did, an `S3BackgroundEventsResult`. It returns `.unrecognized` at once for an identifier that isn't
  an `AmplifyS3Client` session's, and always on macOS and visionOS, whose default sessions get no such events: such an
  identifier isn't the client's, so its events and completion handler go to their owner. It returns `.deferred` when the
  events wait for a later call or launch: because the bucket can't be found now, as when no client or transfer in the
  process has it and its transfer store is missing or can't be read; because the store is out of reach, unless a
  transfer in the bucket has opened its session or is opening it; or because the session can't open, as in an app
  extension. Otherwise it returns `.handled`, also when it stopped waiting at 20 seconds or because its task was
  cancelled. For `.handled` and `.deferred`, call the completion handler, or complete the background task.

`AmplifyS3Client.bucketInfo(forBackgroundSessionIdentifier:)` returns the bucket and region a session identifier belongs
to, or `nil`: a client with a `cacheIdentifier` has a session of its own in each of its buckets, whose identifier maps
to the bucket too. `isBackgroundSessionIdentifier(_:)` checks only the identifier's prefix,
`com.amazonaws.amplify.storage.`.

## Permissions and the lifecycle rule

The credentials need these actions, on the object's ARN, or on the bucket's for a list:

| API | Actions |
|---|---|
| `uploadFile`, `uploadData` | `s3:PutObject`, which covers a multipart upload's CreateMultipartUpload, UploadPart and CompleteMultipartUpload. A multipart upload also needs `s3:AbortMultipartUpload` and `s3:ListMultipartUploadParts`, and `s3:GetObject` for the HeadObject that checks an upload S3 no longer has, in any launch, on the user's own path only (below). With SSE-KMS and a customer managed key, `kms:GenerateDataKey` and `kms:Decrypt` on the key |
| `downloadFile`, `downloadData`, `getProperties` | `s3:GetObject`. Without `s3:ListBucket` too, S3 answers a missing object with 403, `S3Error.accessDenied`, rather than 404. A download of an object encrypted with SSE-KMS and a customer managed key also needs `kms:Decrypt` on the key |
| `getURL` | None to sign. The URL's request needs `s3:GetObject` for `.get` and `s3:PutObject` for `.put`, for the credentials that signed it; `validateObjectExistence` needs `s3:GetObject`. With SSE-KMS and a customer managed key, a `.get` URL's request also needs `kms:Decrypt` on the object's key, and a `.put` URL's `kms:GenerateDataKey` on the bucket's default key |
| `list`, `listAll` | `s3:ListBucket` on the bucket, for the prefix |
| `remove`, `removeMany` | `s3:DeleteObject` |
| `copy` | `s3:GetObject` on the source and `s3:PutObject` on the destination. For a tagged or annotated source, also `s3:GetObjectTagging` and `s3:GetObjectAnnotation` on it, and `s3:PutObjectTagging` and `s3:PutObjectAnnotation` on the copy, which Amplify's storage access rules don't grant. With SSE-KMS and a customer managed key, `kms:Decrypt` on an encrypted source's key and `kms:GenerateDataKey` on the key the copy is encrypted with |

### Amplify Gen 2's default access

Amplify Gen 2's storage access rules (`defineStorage`'s `access`) grant `s3:GetObject`, `s3:ListBucket`,
`s3:PutObject` and `s3:DeleteObject`, and nothing else (checked in `@aws-amplify/backend-storage` 1.6.0). Every upload
larger than `multipartUploadThreshold`, 5 MiB by default, and every upload with server-side encryption is a multipart
upload, which needs two more. S3's documentation lets the principal that started a multipart upload abort it, and list
its parts, by default, but not another principal, as when a later launch sends the abort with another client's
credentials, nor through a VPC endpoint whose policy doesn't allow it. Where S3 refuses:

- **`s3:AbortMultipartUpload`.** Without it, a cancelled or failed multipart upload's parts stay in S3, where they are
  stored and billed, until a lifecycle rule removes them. The client keeps the upload's record, and sends the abort
  again each time the bucket's store is read, at most 4 at a time, until S3 answers AccessDenied, as it does without
  this permission, or for 7 days after the upload was last saved; it then drops the record and leaves the parts to the
  lifecycle rule. An upload the store couldn't save, which ran in memory only, gets no abort after its first. A
  `handleBackgroundEvents(identifier:)` call made while those aborts are sent, as when it reads the store with an open
  client of the bucket, waits for them, for up to 20 seconds.
- **`s3:ListMultipartUploadParts`.** Without it, the check of an earlier launch's multipart upload is skipped, and the
  parts saved in the store stand. An upload whose CompleteMultipartUpload S3 carried out while the response was lost,
  as when the app ended at that moment, then sends it again after the relaunch; S3 answers that it no longer has the
  upload, and a HeadObject tells whether the upload made the object, by the rule in
  [Transfers across launches](#transfers-across-launches), as it does for any CompleteMultipartUpload that gets that
  answer. That needs `s3:GetObject`: on a path that the app may write but not read, as with Gen 2's `write` access
  alone, such an upload fails with `S3Error.notFound` though its object exists. A ListParts that fails for a reason
  that may pass, such as a network failure or S3's 503, is sent again after a backoff, then every 10 to 20 seconds,
  until S3 answers; only a refusal, such as the 403 that Gen 2's default access gets, skips the check.

Grant both on the paths the app uploads to. Where the app may write but not read, grant `s3:GetObject` too, but only
on a path that holds the user's identity ID, as `media/{entity_id}/` does, so each user reads only their own objects.
Never grant it on a path that users share, such as one where guests or every signed-in user may write: each of them
could then read, and presign URLs for, the others' objects there. Leave it out there, and accept that an upload whose
CompleteMultipartUpload response was lost can then fail with `S3Error.notFound` though its object exists. For a Gen 2
backend whose users upload under `media/{entity_id}/`, with this access rule in `amplify/storage/resource.ts`:

```ts
import { defineStorage } from '@aws-amplify/backend';

export const storage = defineStorage({
  name: 'myProjectFiles',
  access: (allow) => ({
    'media/{entity_id}/*': [allow.entity('identity').to(['read', 'write', 'delete'])],
  }),
});
```

grant them in `amplify/backend.ts`:

```ts
import { defineBackend } from '@aws-amplify/backend';
import { Policy, PolicyStatement } from 'aws-cdk-lib/aws-iam';
import { auth } from './auth/resource';
import { storage } from './storage/resource';

const backend = defineBackend({ auth, storage });
const { bucket, cfnResources } = backend.storage.resources;

// Abort, and list the parts of, the signed-in user's own multipart uploads.
const multipartUploadPolicy = new Policy(backend.storage.stack, 'MultipartUploadPolicy', {
  statements: [
    new PolicyStatement({
      actions: ['s3:AbortMultipartUpload', 's3:ListMultipartUploadParts'],
      resources: [bucket.bucketArn + '/media/${cognito-identity.amazonaws.com:sub}/*'],
    }),
    // Only where the rule gives `write` without `read`; never on a path that users share.
    new PolicyStatement({
      actions: ['s3:GetObject'],
      resources: [bucket.bucketArn + '/media/${cognito-identity.amazonaws.com:sub}/*'],
    }),
  ],
});
backend.auth.resources.authenticatedUserIamRole.attachInlinePolicy(multipartUploadPolicy);
```

Create the policy in the storage stack and attach it to the role, as here. A statement added to the role's own policy
with `addToPrincipalPolicy` would make the auth and storage stacks depend on each other, which CloudFormation can't
deploy. For paths that guests upload to, create a policy the same way with only the first statement, on the guests'
paths, and attach it to `backend.auth.resources.unauthenticatedUserIamRole`. Guests share their paths, so leave
`s3:GetObject` out.

### The lifecycle rule

Give the bucket an `AbortIncompleteMultipartUpload` lifecycle rule. It removes the parts of the multipart uploads
that nothing completes or aborts: one whose abort failed, or wasn't allowed, or one whose app was deleted before the
upload ended. S3 counts the days from when the upload started, and a paused upload is no exception: once the rule
has removed it, the upload fails with `S3Error.notFound`, when it resumes or at the next launch's check, and must
start again. So pick at least as many days as the app lets an upload stay paused. In the Gen 2 backend above:

```ts
// Replaces any lifecycle configuration set on the bucket before.
cfnResources.cfnBucket.lifecycleConfiguration = {
  rules: [
    {
      id: 'abort-incomplete-multipart-uploads',
      status: 'Enabled',
      abortIncompleteMultipartUpload: { daysAfterInitiation: 7 },
    },
  ],
};
```

## The credentials provider

The client asks the credentials provider to sign every SDK request and every presigned URL, unless `configureClient`
replaces the SDK configuration's credentials resolver, which then signs them instead. It asks from several tasks at
once (a bucket's uploads presign up to 4 parts at the same time, beside the app's own calls), and doesn't serialize
the calls. So **the provider must be safe to call concurrently.** An `AmplifyCognitoClient` session's
`credentialsProvider` is.

A transfer keeps the provider of the client that started it until it ends, also once that client is closed, while the
process holds the bucket's transfers. A transfer read back from the store takes the provider of an open client of its
bucket with its `cacheIdentifier`, as [above](#transfers-across-launches): one of an earlier launch, and a paused one
whose operation the app let go of, once the process no longer holds the bucket's transfers (see
[Signing a user out](#signing-a-user-out)).

The identity ID provider is asked once per call that has a `fromIdentityID` path, so calls that run at the same time
can ask it at the same time too.

A failure of either provider, or of a resolver set in `configureClient`, is `S3Error.credentials`, with the error it
threw underneath, except once it is read back from the transfer store (see [Errors](#errors)). A `CredentialsError`
keeps its own description and suggestion, and so does any other `AmplifyError` that the identity ID provider throws,
such as `AmplifyCognitoClientError`.

## Signing a user out

`close()` stops the client from starting anything, but not what it started: its transfers run on with its credentials
provider until they end, and their operations keep working. A paused transfer whose operation the app has let go of, and
a finished one whose result nothing took, wait for the next client of the bucket with the same `cacheIdentifier`. It
lists them with `listTransfers`, and can resume the paused one: with its own credentials once the transfer is read back
from the store, but with the closed client's credentials provider while the process still holds the bucket's transfers,
as when the closed client's other transfers still run, or another such client has started a transfer in the bucket or
listed its transfers. Before iOS and tvOS 15.4 and macOS 12.3, a paused transfer whose progress stream was dropped or
broken out of stays attached, as if its consumer still read it, and keeps the bucket's store and session open: cancel
such a transfer before releasing its operation. Where the store is in memory only, as in a second copy of a macOS app, a
paused transfer and an unclaimed result are dropped once the process no longer holds the bucket's transfers, not only
when it ends. So when a user signs out, cancel the user's transfers before closing the client:

```swift
struct SignOutFailed: Error {
    let result: AmplifyCognitoClientSignOutResult
}

func signOut(storage: AmplifyS3Client, cognito: AmplifyCognitoClient, buckets: [S3Bucket?]) async throws {
    // A task of its own, so that cancelling the caller can't stop the sign-out halfway.
    try await Task {
        var transfers: [S3Transfer] = []
        // nil is the client's default bucket.
        for bucket in buckets {
            transfers += try await storage.listTransfers(options: .init(bucket: bucket))
        }
        for transfer in transfers {
            switch transfer.kind {
            case .upload(let operation): operation.cancel()
            case .download(let operation): operation.cancel()
            }
        }
        // Awaited together, so that the sign-out waits for the slowest, not for their sum.
        await withTaskGroup(of: Void.self) { group in
            for transfer in transfers {
                group.addTask {
                    switch transfer.kind {
                    case .upload(let operation): _ = try? await operation.value
                    case .download(let operation): _ = try? await operation.value
                    }
                }
            }
        }
        let result = await cognito.signOut()
        guard result.signedOutLocally else {
            // Still signed in, and the client is still open: calling this again retries.
            throw SignOutFailed(result: result)
        }
        await storage.close()
    }.value
}
```

If a `listTransfers` call throws, the function throws before it cancels anything, signs the user out or closes the
client. If the sign-out fails, the user is still signed in: the function throws `SignOutFailed` and leaves the client
open, so calling it again retries. Awaiting each `value` delivers the result to the operation, so the next user's
`listTransfers` doesn't list the transfer; a finished transfer's `value` is there at once. A cancelled multipart
upload's `value` throws once its parts' requests have ended, after 30 seconds at most. But a cancel can't stop a
CreateMultipartUpload or CompleteMultipartUpload in flight, or the HeadObject that checks an upload S3 no longer has:
`value` waits for that request, and the upload completes if the Complete succeeds or the HeadObject finds its object.
Cancel the operations the app holds too: a transfer that has just started is listed only once its object key is known.

With a per-user `cacheIdentifier`, as [above](#options), `listTransfers` returns only the user's transfers, so the
sample cancels exactly those. A client with none lists the transfers of every client of the bucket that has none, so the
sample is right there only when one user's clients use the bucket. With several users' clients on one bucket and no
identifier, as with several `AmplifyCognitoClient` sessions, cancel only the user's, picked by `path`: for example those
under `media/<identity ID>/`, with the identity ID read before the sign-out. A transfer under a path that users share
can't be told apart. Hand the other transfers the calls return to the code that handles them at launch, since a finished
one is listed only once.

What still runs once that returns:

- A cancelled multipart upload's AbortMultipartUpload is sent as the upload ends, when its `value` throws, with the
  transfer's credentials provider, and nothing waits for it. If it fails, as when the user's credentials are gone by
  then, it is sent again the next time the bucket's store is read, in a later launch or by a client created once the
  store has closed, with that client's credentials, until S3 answers AccessDenied or for 7 days after the upload was
  last saved, but not for an upload that ran in memory only. The [lifecycle rule](#the-lifecycle-rule) removes what is
  left.
- A request API call that has started running when `close()` is called runs to its end. One made at about the same
  time, as from a task that hasn't run yet, either does the same or fails with the closed error.

## Files the client keeps

| | |
|---|---|
| Where | `Application Support/amplify-s3/` in the app's container. On a Mac (macOS and Mac Catalyst) it is `Application Support/<bundle identifier>/amplify-s3/`, since apps that aren't sandboxed share Application Support; a tool without a bundle identifier uses its executable name instead, so two tools of one name share their stores and each other's saved transfers. On tvOS it is `Caches/amplify-s3/`, since tvOS keeps only purgeable local data: the system can purge it between launches, and with it the saved transfers and staged files |
| For each bucket | The transfer store, `awss3transfer_<hash>.db`, an SQLite database with its `-wal` and `-shm` files, or a `-journal` file where the file system can't use WAL, and the staging directory `<hash>/`, each with a lock file beside it. A write to the store survives the app's end; a power loss or an OS crash can undo its latest writes, as SQLite's WAL mode with `synchronous = NORMAL` allows. `<hash>` is 16 hexadecimal digits of a SHA-256 of the bucket's name and region, and of the client's `cacheIdentifier` if it has one, so each identifier has a store, a staging directory and a background session of its own: `com.amazonaws.amplify.storage.<hash>` |
| In the store | For each transfer: its kind and state, the object key, the local file's path, size, modification date and inode number, the content type, metadata, server-side encryption and KMS key ID, the byte range, a multipart upload's upload ID and its parts' ETags, the result's ETag and version ID, and the last error's case, texts, and S3's status and code. A paused download keeps URLSession's resume data too, which holds the download's presigned URL, with its access key ID and any session token: anyone with the URL can fetch that object until it expires. Its `meta` row saves the bucket's name and region and the `cacheIdentifier`. The store holds no secret key |
| In the staging directory | A download's bytes until they are moved to `local`, a hard link to the file of each `uploadFile` PUT while it is sent, a copy of each multipart part until S3 has it, the bytes of an `uploadData` transfer until it ends, and the bodies of upload responses |
| Protection | Excluded from backup and, except on macOS, protected with `completeUntilFirstUserAuthentication`, whatever the app's default data protection, so that a background relaunch while the device is locked can read them. The Storage plugin sets no protection class, so its files take the app's default |

## Errors

Every error the client throws is an `S3Error`, except `CancellationError` when the calling task is cancelled: each
API's documentation says when.

| Case | When |
|---|---|
| `.accessDenied` | S3 refused the request: HTTP 401, a 403 other than for an archived object, or a code such as `ExpiredToken` that rejects its credentials. A HEAD's error has no body, so a HEAD whose credentials S3 refuses with 400, as for an expired session token, is `.service` |
| `.credentials` | The credentials provider, a resolver set in `configureClient` or the identity ID provider failed, or returned credentials with an empty access key ID or secret, or an identity ID that is empty or blank, or has a "/" or a control character; the error underneath is the one it threw, if any |
| `.notFound` | HTTP 404: no such key, bucket or multipart upload |
| `.service` | Any other S3 or HTTP error, such as a server error, a redirect or an archived object |
| `.validation` | An invalid input: a configuration value, an option, a path, a local URL, a bucket reference or a byte range |
| `.localFile` | A local file is missing, unreadable or unwritable, or an upload's source changed |
| `.transfer` | A transfer stalled, or a transfer found in the store had not run for more than 7 days or could not be resumed. A transfer store that can't be read or written fails no transfer: the transfer runs on in memory |
| `.cancelled` | `S3Operation.cancel()` stopped the transfer |
| `.configuration` | Invalid set-up: an `amplify_outputs` file that can't be loaded, an SDK client that can't be configured, endpoint rules, no identity ID provider, a closed client, an app extension, or a background session that another process holds |
| `.unknown` | Any other failure, including a request that got no HTTP response, such as a network failure on the last attempt. An error response from an SDK call whose body isn't XML is `.unknown` too, with no `statusCode` |

`statusCode` and `s3ErrorCode` give S3's HTTP status and error code, such as `NoSuchKey` or `SlowDown`, for
`.accessDenied`, `.notFound` and `.service`, and are `nil` for the other cases. A description names S3's status and
code, but never S3's message, nor the message of an SDK or endpoint-rules error, which can hold the key or the identity
ID. The original error stays as `underlyingError`, except in an error read back from the transfer store, as a finished
transfer of an earlier launch's is, which keeps only its case, its texts and S3's status and code; a URL loading failure
stays there without the request's URL.

## Escape hatch and logging

`s3Client` is the SDK's `S3Client` for `clientConfiguration.region`, which signs with the client's credentials
provider, unless `configureClient` replaced the resolver: the instance the client's own requests to that region use
when they aren't accelerated. Its requests keep a key's trailing "/", which a plain `S3Client` drops, so pass a key
such as "photos/" as it is, without doubling the "/". Use it for what the client doesn't wrap, such as listing a whole
bucket, page by page:

```swift
import AWSS3

var keys: [String] = []
for try await page in storage.s3Client.listObjectsV2Paginated(input: ListObjectsV2Input(bucket: "my-app-media")) {
    keys += page.contents?.compactMap(\.key) ?? []
}
```

That works only for a bucket in `clientConfiguration.region`, and with credentials that may list it without a prefix,
which Amplify's storage access rules never grant: they allow `s3:ListBucket` only for the prefixes of their paths.
`ListObjectsV2Input` needs `import AWSS3`. `AmplifyS3Client` brings in the `aws-sdk-swift` package, at the exact
version amplify-swift pins, so an app that adds that package itself, to declare the dependency, needs a requirement
that allows that version. `s3Client` keeps working after `close()`.

`configureClient` customizes the SDK configuration once, in `init`, after the region, signing region and credentials are
set, and after S3 Express session auth is turned off, so that directory buckets are signed with SigV4. Changing the
region or the signing region, or turning on acceleration, there throws `S3Error.validation`. The configuration ignores
endpoint URLs from the shared AWS config files and the environment, so requests go to S3 unless `configureClient` sets
`endpoint`. Amplify wraps the credentials resolver and the HTTP engine after it runs, so a resolver it sets is the
client's credentials, whose failures are `S3Error.credentials`. An HTTP interceptor it adds also runs when `getURL` or a
transfer presigns a URL, so a header it adds before signing is signed into the URL: a `getURL` URL then works only for a
request that sends that header, and a transfer's URLSession requests don't send it, so S3 refuses them.

The SDK reads some settings before `configureClient` runs: to change retries, set `retryStrategyOptions`, and to
change timeouts, replace `httpClientEngine`. Both apply only to the requests the SDK client sends, such as `list`'s,
or a multipart upload's CreateMultipartUpload. The transfers move an object's bytes with the client's own URLSession,
which keeps its own timeouts, proxy and TLS trust, whatever the engine does, and retry as
[Uploads and downloads](#uploads-and-downloads) says.

The client logs through AmplifyFoundation's logging, under the category `AmplifyS3Client`. No line holds an object
key, a local path, an identity ID or S3's message: a line about a bucket's transfers names the bucket by its `<hash>`.
Most lines are `debug`. Warnings mark what the app may want to know about: a URL signed, or a `defaultURLExpiration`
set, for longer than S3 accepts; a transfer store that can't be read or written, one that another process holds or
that can't be locked on its file system, so that the client keeps its transfers in memory, one that was damaged and
replaced with an empty store, a record in it that couldn't be read and was dropped, or one that can't use WAL; parts a
multipart upload left in S3 when its abort failed or S3 refused it, or that the client stopped trying to abort after
7 days; a downloaded file whose backup flag couldn't be set, or whose directory's protection class couldn't be read;
or a staging directory that couldn't be locked, which startup cleanup then leaves alone, and where a transfer then
stages nothing: it fails with `S3Error.localFile`. Add a sink to see them:

```swift
import AmplifyFoundation

AmplifyLogging.addSink(AmplifyOSLogSink(logLevel: .debug))
```

## Testing background transfers on a device

A simulator, and the unit tests, can't show what a device does when the system ends the app, or before the first
unlock after a restart. Check the app's wiring on a device.

**The system ends the app while transfers run.**

1. Add a debug control that ends the app the way the system does, once the app is in the background: for example, a
   button that sets a flag, and a call to `exit(0)` in `applicationDidEnterBackground(_:)`, or the scene delegate's
   `sceneDidEnterBackground(_:)`, when the flag is set. A timer started at the tap won't do: iOS can suspend the app
   before it fires, and it then fires when the system wakes the app for the session's events. Don't force-quit the
   app from the app switcher instead: iOS then cancels the session's tasks, and doesn't relaunch the app for them, so
   at the next launch the transfers start their attempts again.
2. Start an upload larger than `multipartUploadThreshold`, and a `downloadFile`, tap the control, then leave the app,
   which ends it.
3. Wait. When the session's tasks finish or need the app, iOS relaunches it in the background and calls
   `application(_:handleEventsForBackgroundURLSession:completionHandler:)`: log the identifier it gets, and what
   `handleBackgroundEvents(identifier:)` returns. The launch-time `listTransfers(options:)` call lists the upload and
   the download, and its code gets their results as they finish: log them too. The multipart upload's next parts start
   only if the app creates its client for the bucket at launch. Before opening the app, check the log: the delegate
   method ran with the bucket's session, the call returned, and the results arrived.
4. Open the app. `listTransfers(options:)` returns what still runs: a transfer whose result went to the launch-time
   code in step 3 isn't listed again. A transfer listed then as finished, or one that starts its attempt again, means
   step 3 didn't handle it: check the app's background events wiring. Check the object in S3 and the file at `local`.

**A restart, before the first unlock.** The client's files can't be read before the device's first unlock after a
restart.

1. Start a large upload, leave the app, restart the device, and don't unlock it.
2. If iOS launches the app in the background before the first unlock, `handleBackgroundEvents(identifier:)` returns
   `.deferred`, and the client logs a warning that the store couldn't be opened or read.
   `bucketInfo(forBackgroundSessionIdentifier:)` returns `nil` too, unless a client created for the bucket, with the
   session's `cacheIdentifier`, exists in the process, or the process runs the session's transfers, as once its launch
   code listed or started one there, since it then answers from memory. Call the completion handler anyway: the
   session's events wait until the store is read, later in this launch or at a later one.
3. Unlock the device and open the app. `listTransfers(options:)` reads the store, also in a process that iOS
   launched in step 2, and the upload goes on with its task, or starts its attempt again.

## Known limitations

- **Transfers from app extensions** are refused, on every platform. The request APIs work.
- **A transfer of an earlier launch takes the credentials of an open client of its bucket with its `cacheIdentifier`:**
  the first that has started a transfer or listed transfers in the bucket in this launch, or was created for the bucket
  while its transfers ran, else the first created for the bucket. Without per-user identifiers, with clients for several
  users on one bucket, as with several `AmplifyCognitoClient` sessions, that can be another user's client, and
  `listTransfers` returns every user's transfers in the bucket: give each user's client its own `cacheIdentifier`, or,
  when a user signs out, cancel that user's transfers, picked by their paths
  (see [Signing a user out](#signing-a-user-out)); a transfer under a path that users share can't be told apart.
- **A `cacheIdentifier`'s store, staging directory and saved transfers stay** once its user signs out, and wait for a
  client with that identifier: another user's client neither lists nor cleans them up. A client first given an
  identifier doesn't list the transfers of clients with none, such as an earlier version of the app left: let those end,
  or cancel them, first. An `AmplifyCognitoClient` session's ID, as the identifier, keeps one session's transfers apart
  from another's, but not those of users who sign in to the session in turn, so prefer the identity ID.
- **A launch before the device's first unlock after a restart can't read the transfer store,** so until the unlock it
  resumes no transfer of an earlier launch, and handles no background events for them; the next `listTransfers` call
  or background event after the unlock reads the store. A transfer started in the bucket before then isn't saved, and
  runs in memory only, and an earlier launch's transfer whose task ends meanwhile starts its attempt again once the
  store is read. On iOS, an app that may launch then can wait for the first unlock before it starts transfers, and list
  them again once it comes: at launch, it adds an observer for `protectedDataDidBecomeAvailableNotification`, then
  reads a file it wrote with `completeUntilFirstUserAuthentication` protection, as the client's files are, and waits
  only if the read fails with `NSFileReadNoPermissionError`. A file that doesn't exist yet, as at the first launch, is
  written then, and the app waits only if that write is refused too. `UIApplication.shared.isProtectedDataAvailable`
  can't tell: it is also `false` whenever the device is locked after the first unlock, when the store can be read, so
  waiting on it would hold back transfers in a background relaunch on a locked device.
- **`close()` doesn't wait** for a cancelled multipart upload's abort, or for a request in flight.
- **Every upload with server-side encryption is a multipart upload,** since a presigned PUT can't carry it. At or below
  `multipartUploadThreshold` it is one part: three requests instead of one, a staged copy of the file, and a multipart
  ETag.
- **Metadata**: a multipart upload sends a value with text other than printable ASCII as an RFC 2047 encoded word, which
  S3 decodes, and one PUT sends it as it is. S3 counts an encoded value at its encoded size against its 2 KB limit, so
  the same metadata can fit one PUT and fail a multipart upload with `S3Error.validation`, as do metadata names equal
  but for case, and a content type or KMS key ID that isn't printable ASCII. `getProperties` and the downloads return
  each value as S3 sends it, so a non-ASCII one comes back RFC 2047-encoded. ASCII is the portable choice.
- **A file reached through a security-scoped URL**, as from a document picker, is saved by path only, not as a
  bookmark. After a relaunch, its transfer goes on only if the app can reach the file again; otherwise it fails with
  `S3Error.localFile` when the client next reads the file.
- **A file in the app's bundle** has another path and inode once the app is updated, so a resumable upload of one
  fails with `S3Error.localFile` after an update: copy the file into the app's container before uploading it.
- **`downloadData`** holds the whole object in memory.
- **A download into a directory with `complete` protection** that ends while the device is locked stays `.inProgress`,
  its bytes in the client's staged file, and moves within 10 seconds of the app running with the device unlocked; if
  the app is killed meanwhile, it starts over.
- **`copy`** copies a source of up to 5 GiB (5,368,709,120 bytes), in one CopyObject; a larger one needs UploadPartCopy
  through `s3Client`. It sends no encryption header, so a destination bucket whose policy requires one refuses every
  copy with `S3Error.accessDenied`; CopyObject through `s3Client` can send the encryption fields.
- **With the device clock more than 15 minutes off,** `getProperties`, and `getURL` with `validateObjectExistence`,
  throw `S3Error.accessDenied`: a HEAD's error has no code that the SDK can correct its clock from. They work again
  once another call to the bucket, such as `list`, has corrected it, or once the clock is set right.
- **On 32-bit watchOS** (arm64_32), an object of 2 GiB or more has a `size` of `nil` from `list` and `listAll`, since
  the SDK reads the size into an `Int`.
- **A macOS app opened twice**: only one process holds a bucket's store. The other keeps its transfers in memory, so
  they don't survive it, nor its clients of the bucket once those are closed and its transfers there have ended, and
  it doesn't clean the store up. On Mac Catalyst, which uses a background session as iOS does, the second copy's
  transfers in a bucket the first copy is using fail with `S3Error.configuration`, since the first holds the bucket's
  session.
- **Background relaunch isn't checked on an iPhone or Apple Watch yet.** The unit tests run it against a fake
  URLSession. Still to be checked on a device: that a background session's tasks keep, after the system ends the
  app, the descriptions the client matches them to their transfers by; the order in which the system calls the app
  and the session; a restart before the first unlock; and, on an Apple Watch, how long a URL session background task
  may run, against the call's 20 seconds.
- **On tvOS the store and the staging directory are in Caches,** since tvOS keeps only purgeable local data: the system
  can purge them between launches, and with them the saved transfers and staged files. This isn't checked on an
  Apple TV device yet.
