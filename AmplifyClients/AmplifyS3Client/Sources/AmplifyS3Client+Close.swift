//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@_spi(AmplifyExperimental)
public extension AmplifyS3Client {
    /// Closes the client: from then on its APIs fail and start nothing, while the calls and transfers it had started
    /// run on with its credentials. It lets go of the transfer store and URLSession of each bucket it transferred or
    /// listed transfers in.
    ///
    /// - After `close()`, every request API, `listTransfers` included, throws `S3Error.configuration`, "This
    ///   AmplifyS3Client is closed.", before it checks anything else, and sends nothing. Every transfer API returns an
    ///   operation that has already failed with it, and starts nothing. `s3Client` is not closed, and keeps working.
    /// - A call that has started running when `close()` is called runs to its end, and so does a transfer: it runs on
    ///   with this client's credentials provider and identity ID provider, which it calls as it needs to, for example
    ///   to presign a retry or a part, and its operation keeps working, `pause()`, `resume()` and `cancel()` included.
    ///   A call made at about the same time, as from a task that hasn't run yet, either does the same or fails with the
    ///   closed error: each call checks the client once, as it starts running. To stop the transfers, cancel their
    ///   operations before calling `close()`. A cancelled multipart upload still sends AbortMultipartUpload after its
    ///   `value` throws, signed with this client's credentials provider, retries included, and `close()` doesn't wait
    ///   for it. If that abort fails, it is sent again the next time the bucket's store is read, in a later launch or
    ///   by a client created once the store has closed, with that client's credentials, but not for an upload the store
    ///   didn't save, which ran in memory only, nor once S3 has refused it with `AccessDenied`, as without
    ///   `s3:AbortMultipartUpload`, nor once the upload was last saved more than 7 days before: the bucket's lifecycle
    ///   rule removes what is left.
    /// - A paused transfer whose operation and progress streams the app has released doesn't keep the bucket's store
    ///   and session open. Before iOS 15.4, macOS 12.3 and tvOS 15.4, one with a progress stream that was dropped or
    ///   broken out of still keeps them open until it ends, since that stream stays attached as if its consumer still
    ///   read it; `listTransfers` returns it, to resume or cancel. Once they close, it waits in the store: the next
    ///   client of the bucket with this client's `cacheIdentifier` to call `listTransfers` lists it, whenever that
    ///   client was created, and it then runs with the credentials and SDK configuration of the client `listTransfers`
    ///   describes, which may be another such client. A per-user `cacheIdentifier` keeps one user's transfers from the
    ///   next; without one, cancel them before calling `close()`.
    /// - It returns once the client has let go, without waiting for a request or a transfer to end, or for a bucket's
    ///   store and session to close. They close once no client uses them, the store's cleanup, which `listTransfers`
    ///   describes, has nothing in flight, and none of the bucket's transfers is running, has a result to deliver or a
    ///   multipart upload to abort, or is paused while its operation, or one of its progress streams, is still held.
    ///   Before iOS 15.4, macOS 12.3 and tvOS 15.4, a progress stream that is dropped or broken out of stays attached
    ///   until its transfer ends, as if its consumer still read it, so it counts as held: cancel a paused transfer you
    ///   no longer want before releasing its operation. The bucket's clients with this client's `cacheIdentifier` share
    ///   them, and a client with another, such as another user's, has its own. Another such client that has started a
    ///   transfer, or listed transfers, in the bucket keeps them open until it is closed or released, and one that uses
    ///   the bucket later shares them, or opens them again. A `handleBackgroundEvents(identifier:)` call for their
    ///   session keeps them open too, until it returns.
    /// - Calls from several tasks share one close, and each returns once it is done; a call after that returns at once.
    ///
    /// A client released without `close()` lets go in the same way, as it deinitializes: from then on no transfer it
    /// didn't start takes its credentials, but one found in the store that took them before keeps them, as after
    /// `close()`. The static APIs, such as `handleBackgroundEvents(identifier:)`, belong to no client, so `close()`
    /// doesn't affect them.
    func close() async {
        await core.lifecycle.close()
    }
}
