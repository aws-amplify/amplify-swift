//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import AWSS3
import XCTest

final class ServiceClientCacheTests: XCTestCase {

    /// Each region and acceleration setting gets one SDK client, reused on every call.
    ///
    /// - Given: a client
    /// - When:
    ///    - its clients for two regions, with and without acceleration, are each looked up twice
    /// - Then:
    ///    - each lookup returns the instance its key returned before, and the four keys have four instances
    ///
    func testEachKeyGetsOneClient() throws {
        let clients = try AmplifyS3Client.test().core.context.clients
        let keys = [
            ServiceClientCache.Key(region: "us-east-1", accelerate: false),
            ServiceClientCache.Key(region: "us-east-1", accelerate: true),
            ServiceClientCache.Key(region: "eu-west-1", accelerate: false),
            ServiceClientCache.Key(region: "eu-west-1", accelerate: true)
        ]
        let first = keys.map { ObjectIdentifier(clients.client(for: $0)) }
        let second = keys.map { ObjectIdentifier(clients.client(for: $0)) }
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first).count, 4)
    }

    /// Each client targets its own region and acceleration setting.
    ///
    /// - Given: a client whose HTTP engine records requests
    /// - When:
    ///    - the default client, the client for another region and the accelerated client each send a HeadObject
    /// - Then:
    ///    - each request goes to that region's or the acceleration host, and is signed for the region
    ///
    func testEachClientTargetsItsRegionAndAcceleration() async throws {
        let engine = CapturingHTTPClient(respond: CapturingHTTPClient.ok())
        let clients = try AmplifyS3Client.test(dependencies: .test(engine: engine)).core.context.clients
        let keys = [
            ServiceClientCache.Key(region: "us-east-1", accelerate: false),
            ServiceClientCache.Key(region: "eu-west-1", accelerate: false),
            ServiceClientCache.Key(region: "eu-west-1", accelerate: true)
        ]
        for key in keys {
            let client = try XCTUnwrap(clients.client(for: key) as? S3Client)
            _ = try await client.headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        }

        let requests = engine.requests
        XCTAssertEqual(requests.map(\.host), [
            "my-app-bucket.s3.us-east-1.amazonaws.com",
            "my-app-bucket.s3.eu-west-1.amazonaws.com",
            "my-app-bucket.s3-accelerate.amazonaws.com"
        ])
        for (request, region) in zip(requests, ["us-east-1", "eu-west-1", "eu-west-1"]) {
            let authorization = request.headers.value(for: "Authorization") ?? ""
            XCTAssertTrue(authorization.contains("/\(region)/s3/aws4_request"), authorization)
        }
    }

    /// Two first lookups of one key that overlap in the build share one client.
    ///
    /// - Given: a client whose SDK clients come from an override that holds the first build until a second lookup is
    ///   building too
    /// - When:
    ///    - two threads look up the same new key at once
    /// - Then:
    ///    - the first build saw the second start, both builds ran, and both threads, and a later lookup, get the same
    ///      client
    ///
    func testOverlappingFirstLookupsShareOneClient() throws {
        let secondBuildStarted = DispatchSemaphore(value: 0)
        let builds = Counter()
        let missedTheSecondBuild = Counter()
        let override: ServiceClientCache.Override = { _ in
            switch builds.increment() {
            case 0:
                if secondBuildStarted.wait(timeout: .now() + 10) == .timedOut {
                    missedTheSecondBuild.increment()
                }
            case 1: secondBuildStarted.signal()
            default: break
            }
            return ScriptedS3ServiceClient()
        }
        let clients = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: override)).core.context.clients
        let key = ServiceClientCache.Key(region: "ap-south-1", accelerate: false)
        let results = LookupResults()
        let done = DispatchGroup()
        // Threads, not tasks: under the test plan's strict pool, tasks would run one after another.
        for index in 0 ..< 2 {
            done.enter()
            Thread {
                results.set(index, ObjectIdentifier(clients.client(for: key)))
                done.leave()
            }.start()
        }

        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(missedTheSecondBuild.value, 0, "the second lookup didn't start its build within 10 seconds")
        XCTAssertEqual(builds.value, 2)
        let later = ObjectIdentifier(clients.client(for: key))
        XCTAssertEqual(results.all, [0: later, 1: later])
    }

    /// Two clients never share SDK clients.
    ///
    /// - Given: two clients for the same bucket and region
    /// - When:
    ///    - each one's clients for its region and another are looked up
    /// - Then:
    ///    - no instance is shared
    ///
    func testTwoClientsShareNoSDKClient() throws {
        let first = try AmplifyS3Client.test()
        let second = try AmplifyS3Client.test()
        let other = ServiceClientCache.Key(region: "eu-west-1", accelerate: false)
        XCTAssertFalse(first.s3Client === second.s3Client)
        XCTAssertFalse(first.core.context.clients.client(for: other) === second.core.context.clients.client(for: other))
    }

    /// An override answers for every key, the default region's included.
    ///
    /// - Given: a client whose dependencies script S3 calls
    /// - When:
    ///    - its default-region client sends a HeadObject
    /// - Then:
    ///    - the scripted client answers it; `s3Client` stays the real SDK client
    ///
    func testAnOverrideAnswersForEveryKey() async throws {
        let scripted = ScriptedS3ServiceClient()
        scripted.once("HeadObject") { (_: HeadObjectInput) in HeadObjectOutput(contentLength: 5) }
        let client = try AmplifyS3Client.test(dependencies: .test(serviceClientOverride: { _ in scripted }))
        let clients = client.core.context.clients

        let output = try await clients.client(for: ServiceClientCache.Key(region: "us-east-1", accelerate: false))
            .headObject(input: HeadObjectInput(bucket: "my-app-bucket", key: "a.txt"))
        XCTAssertEqual(output.contentLength, 5)
        XCTAssertEqual(scripted.inputs("HeadObject", as: HeadObjectInput.self).map(\.key), ["a.txt"])
        XCTAssertTrue(clients.client(for: ServiceClientCache.Key(region: "eu-west-1", accelerate: true)) === scripted)
        XCTAssertFalse(clients.client(for: ServiceClientCache.Key(region: "us-east-1", accelerate: false)) === client.s3Client)
        scripted.assertConsumed()
    }
}

/// The client each thread's lookup returned.
///
/// - Note: `@unchecked Sendable`: `results` is only touched while holding `lock`.
private final class LookupResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Int: ObjectIdentifier] = [:]

    var all: [Int: ObjectIdentifier] {
        lock.lock()
        defer { lock.unlock() }
        return results
    }

    func set(_ index: Int, _ identifier: ObjectIdentifier) {
        lock.lock()
        results[index] = identifier
        lock.unlock()
    }
}
