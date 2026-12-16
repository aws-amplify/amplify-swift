//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) import AmplifyFoundation
@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

final class PathResolverTests: XCTestCase {

    private let emptyPath = ExpectedS3Error(
        caseName: "validation",
        description: "The path is empty.",
        suggestion: "Pass the object's key, such as \"public/photo.jpg\"."
    )
    private let emptyIdentityPath = ExpectedS3Error(
        caseName: "validation",
        description: "The path is empty.",
        suggestion: "Make the S3Path.fromIdentityID closure return the object's key, such as "
            + "\"private/<identity ID>/photo.jpg\"."
    )
    private let leadingSlash = ExpectedS3Error(
        caseName: "validation",
        description: "The path starts with \"/\".",
        suggestion: "Keys that start with \"/\" can't be used with this client. If the \"/\" isn't part of the key, remove it: "
            + "\"/photo.jpg\" and \"photo.jpg\" are different keys."
    )
    private let providerFailed = ExpectedS3Error(
        caseName: "credentials",
        description: "The identity ID provider could not provide an identity ID.",
        suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; the underlying error is the one it threw."
    )
    private let emptyIdentityID = ExpectedS3Error(
        caseName: "credentials",
        description: "The identity ID provider returned an empty identity ID.",
        suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; it must return the current identity's ID."
    )
    private let blankIdentityID = ExpectedS3Error(
        caseName: "credentials",
        description: "The identity ID provider returned a blank identity ID.",
        suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; it must return the current identity's ID."
    )
    private let identityIDWithSlashOrControl = ExpectedS3Error(
        caseName: "credentials",
        description: "The identity ID provider returned an identity ID with a \"/\" or a control character in it.",
        suggestion: "Check AmplifyS3ClientOptions.identityIDProvider; it must return the current identity's ID."
    )
    private let noProvider = ExpectedS3Error(
        caseName: "configuration",
        description: "S3Path.fromIdentityID needs an identity ID provider, and this client has none.",
        suggestion: "Set AmplifyS3ClientOptions.identityIDProvider when you create the AmplifyS3Client."
    )

    /// `.validation` for a key `bytes` long in UTF-8.
    private func tooLong(_ bytes: Int) -> ExpectedS3Error {
        ExpectedS3Error(
            caseName: "validation",
            description: "The path is \(bytes) bytes long in UTF-8; S3 keys are at most 1024 bytes.",
            suggestion: "Use a shorter path."
        )
    }

    /// String paths are used exactly as given, and never ask the identity ID provider.
    ///
    /// - Given: a client whose identity ID provider counts its calls, and string paths with a directory, surrounding
    ///   spaces, only a space, a trailing "/" and a decomposed accent
    /// - When:
    ///    - one resolver resolves each path
    /// - Then:
    ///    - each key is its string byte for byte, spaces included, and the provider is never called
    ///
    func testStringPathsAreUsedAsGiven() async throws {
        let provider = ScriptedIdentityIDProvider()
        var resolver = try makeContext(provider.closure).pathResolver()
        for path in ["a.txt", "dir/a.txt", " a.txt ", " ", "dir/", "cafe\u{301}.txt"] {
            let key = try await resolver.key(for: .fromString(path))
            XCTAssertEqual(Array(key.utf8), Array(path.utf8), "\"\(path)\"")
        }
        let calls = await provider.calls
        XCTAssertEqual(calls, 0)
    }

    /// An empty path, and a path that starts with "/", are invalid.
    ///
    /// - Given: the string paths "", "/a.txt", "/", "//a.txt", and "/" followed by a combining accent
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - the empty one is `.validation` saying it is empty, the others `.validation` saying they start with "/",
    ///      each with no error underneath
    ///
    func testAnEmptyPathOrALeadingSlashIsInvalid() async throws {
        let context = try makeContext(nil)
        let cases: [(String, ExpectedS3Error)] = [
            ("", emptyPath),
            ("/a.txt", leadingSlash),
            ("/", leadingSlash),
            ("//a.txt", leadingSlash),
            ("/\u{301}a.txt", leadingSlash)
        ]
        for (path, expected) in cases {
            var resolver = context.pathResolver()
            let error = try await failure(resolving: .fromString(path), with: &resolver)
            assertS3Error(error, expected)
            XCTAssertNil((error as? S3Error)?.underlyingError, "\"\(path)\"")
        }
    }

    /// A prefix is resolved and checked as a key is, but an empty one suggests a key prefix, and `s3Client` for the
    /// whole bucket.
    ///
    /// - Given: a client whose identity ID provider answers "us-east-1:identity-1"
    /// - When:
    ///    - one resolver resolves the prefixes "photos/", " ", `fromIdentityID { "private/\($0)/" }` and 1,023 "a"
    ///      and a "/", 1,024 bytes; then "", an identity path whose resolver returns "", "/photos/", and 1,024 "a" and
    ///      a "/", 1,025 bytes
    /// - Then:
    ///    - the first two and the 1,024-byte prefix are the strings as given, and the third has the identity ID
    ///    - both empty ones are `.validation` saying the path is empty: the string's suggests a key prefix such as
    ///      "public/", and the identity path's making its closure return one; both name `s3Client` for the whole bucket
    ///    - "/photos/" is `.validation` saying it starts with "/", and the 1,025-byte prefix `.validation` giving its
    ///      length, since no key that long can match it
    ///
    func testAPrefixIsCheckedAsAKeyIs() async throws {
        var resolver = try makeContext(ScriptedIdentityIDProvider().closure).pathResolver()
        let folder = try await resolver.prefix(for: .fromString("photos/"))
        let space = try await resolver.prefix(for: .fromString(" "))
        let identity = try await resolver.prefix(for: .fromIdentityID { "private/\($0)/" })
        let longest = String(repeating: "a", count: 1_023) + "/"
        let longestPrefix = try await resolver.prefix(for: .fromString(longest))
        XCTAssertEqual([folder, space, identity], ["photos/", " ", "private/us-east-1:identity-1/"])
        XCTAssertEqual(Array(longestPrefix.utf8), Array(longest.utf8))

        let emptyPrefix = ExpectedS3Error(
            caseName: "validation",
            description: "The path is empty.",
            suggestion: "Pass a key prefix, such as \"public/\". To list the whole bucket, use s3Client."
        )
        let emptyIdentityPrefix = ExpectedS3Error(
            caseName: "validation",
            description: "The path is empty.",
            suggestion: "Make the S3Path.fromIdentityID closure return a key prefix, such as "
                + "\"private/<identity ID>/\". To list the whole bucket, use s3Client."
        )
        let cases: [(S3Path, ExpectedS3Error)] = [
            (.fromString(""), emptyPrefix),
            (.fromIdentityID { _ in "" }, emptyIdentityPrefix),
            (.fromString("/photos/"), leadingSlash),
            (.fromString(String(repeating: "a", count: 1_024) + "/"), tooLong(1_025))
        ]
        for (path, expected) in cases {
            assertS3Error(try await failure(resolving: path, with: &resolver, asPrefix: true), expected)
        }
    }

    /// An identity path is built from the provider's identity ID.
    ///
    /// - Given: a client whose identity ID provider answers "us-east-1:identity-1"
    /// - When:
    ///    - `fromIdentityID { "private/\($0)/a.txt" }` is resolved
    /// - Then:
    ///    - the key holds the identity ID, after one call to the provider
    ///
    func testAnIdentityPathUsesTheIdentityId() async throws {
        let provider = ScriptedIdentityIDProvider()
        var resolver = try makeContext(provider.closure).pathResolver()
        let key = try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        XCTAssertEqual(key, "private/us-east-1:identity-1/a.txt")
        let calls = await provider.calls
        XCTAssertEqual(calls, 1)
    }

    /// The key an identity path builds is checked as a string path is, but an empty one points at the path's closure.
    ///
    /// - Given: identity paths whose resolvers return "", a key that starts with "/" and a key of 1,025 bytes
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - they are `.validation`, saying the path is empty, with a suggestion to make the closure return the key, that
    ///      it starts with "/" and that it is 1,025 bytes long
    ///
    func testAnIdentityPathIsValidatedLikeAString() async throws {
        let context = try makeContext(ScriptedIdentityIDProvider().closure)
        let cases: [(S3Path, ExpectedS3Error)] = [
            (.fromIdentityID { _ in "" }, emptyIdentityPath),
            (.fromIdentityID { "/private/\($0)/a.txt" }, leadingSlash),
            // "private/<identity ID>/" is 29 bytes.
            (.fromIdentityID { "private/\($0)/" + String(repeating: "a", count: 996) }, tooLong(1_025))
        ]
        for (path, expected) in cases {
            var resolver = context.pathResolver()
            assertS3Error(try await failure(resolving: path, with: &resolver), expected)
        }
    }

    /// A key longer than S3's limit of 1,024 bytes in UTF-8 is invalid, counted in bytes rather than characters or
    /// UTF-16 units; a key of exactly 1,024 bytes is valid.
    ///
    /// - Given: string paths of 1,024 bytes made of 1,024 "a", 512 U+00E9 and 256 U+1F600, and the same with one
    ///   character more: 1,025, 1,026 and 1,028 bytes, though only 513 and 257 characters, and 513 and 514 UTF-16 units
    /// - When:
    ///    - each is resolved
    /// - Then:
    ///    - the 1,024-byte keys come back byte for byte, and the longer ones are `.validation` giving their length in
    ///      bytes, with no error underneath
    ///
    func testAKeyOver1024BytesIsInvalid() async throws {
        var resolver = try makeContext(nil).pathResolver()
        let longest = [
            String(repeating: "a", count: 1_024),
            String(repeating: "\u{E9}", count: 512),
            String(repeating: "\u{1F600}", count: 256)
        ]
        for path in longest {
            let key = try await resolver.key(for: .fromString(path))
            XCTAssertEqual(Array(key.utf8), Array(path.utf8), "\(path.count) characters")
        }

        let cases: [(String, ExpectedS3Error)] = [
            (String(repeating: "a", count: 1_025), tooLong(1_025)),
            (String(repeating: "\u{E9}", count: 513), tooLong(1_026)),
            (String(repeating: "\u{1F600}", count: 257), tooLong(1_028))
        ]
        for (path, expected) in cases {
            let error = try await failure(resolving: .fromString(path), with: &resolver)
            assertS3Error(error, expected)
            XCTAssertNil((error as? S3Error)?.underlyingError, "\(path.count) characters")
        }
    }

    /// One resolver asks the provider once, however many identity paths it resolves; a new resolver asks again.
    ///
    /// - Given: a client whose identity ID provider answers a new identity ID on each call
    /// - When:
    ///    - one resolver resolves two identity paths and a string path, as `copy` would, and then a new resolver
    ///      resolves an identity path
    /// - Then:
    ///    - the first two keys share the first identity ID, from one call, and the string path makes no call; the new
    ///      resolver's key has the second identity ID, from a second call
    ///
    func testOneResolverAsksTheProviderOnce() async throws {
        let provider = ScriptedIdentityIDProvider()
        let context = try makeContext(provider.closure)
        var resolver = context.pathResolver()
        let source = try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        let destination = try await resolver.key(for: .fromIdentityID { "protected/\($0)/b.txt" })
        _ = try await resolver.key(for: .fromString("public/c.txt"))
        XCTAssertEqual(source, "private/us-east-1:identity-1/a.txt")
        XCTAssertEqual(destination, "protected/us-east-1:identity-1/b.txt")
        let callsAfterFirst = await provider.calls
        XCTAssertEqual(callsAfterFirst, 1)

        var next = context.pathResolver()
        let key = try await next.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        XCTAssertEqual(key, "private/us-east-1:identity-2/a.txt")
        let callsAfterSecond = await provider.calls
        XCTAssertEqual(callsAfterSecond, 2)
    }

    /// A failed call is not kept: the resolver's next identity path asks the provider again.
    ///
    /// - Given: identity ID providers whose first call fails, by throwing, by answering "" and by answering an identity
    ///   ID with a "/", and whose later calls succeed
    /// - When:
    ///    - one resolver resolves an identity path three times, with each provider
    /// - Then:
    ///    - the first is `.credentials`, the second gets the identity ID from a second call, and the third reuses it
    ///      without a third call
    ///
    func testAFailedCallIsRetriedByTheNextPath() async throws {
        let cases: [(ScriptedIdentityIDProvider, ExpectedS3Error)] = [
            (ScriptedIdentityIDProvider([FixtureError()]), providerFailed),
            (ScriptedIdentityIDProvider(answer: { $0 == 1 ? "" : "us-east-1:identity-\($0)" }), emptyIdentityID),
            (
                ScriptedIdentityIDProvider(answer: { $0 == 1 ? "us-east-1:a/b" : "us-east-1:identity-\($0)" }),
                identityIDWithSlashOrControl
            )
        ]
        let path = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        for (provider, firstFailure) in cases {
            var resolver = try makeContext(provider.closure).pathResolver()
            assertS3Error(try await failure(resolving: path, with: &resolver), firstFailure)
            let second = try await resolver.key(for: path)
            let third = try await resolver.key(for: path)
            XCTAssertEqual(second, "private/us-east-1:identity-2/a.txt")
            XCTAssertEqual(third, second)
            let calls = await provider.calls
            XCTAssertEqual(calls, 2)
        }
    }

    /// An identity path needs an identity ID provider; a string path does not.
    ///
    /// - Given: a client with no identity ID provider
    /// - When:
    ///    - one resolver resolves an identity path, then a string path
    /// - Then:
    ///    - the identity path is `.configuration`, with no error underneath, and the string path resolves
    ///
    func testAnIdentityPathNeedsAProvider() async throws {
        var resolver = try makeContext(nil).pathResolver()
        let error = try await failure(resolving: .fromIdentityID { "private/\($0)/a.txt" }, with: &resolver)
        assertS3Error(error, noProvider)
        XCTAssertNil((error as? S3Error)?.underlyingError)

        let key = try await resolver.key(for: .fromString("public/a.txt"))
        XCTAssertEqual(key, "public/a.txt")
    }

    /// A failure of the identity ID provider is `.credentials`, with the provider's error underneath.
    ///
    /// - Given: identity ID providers that throw an error of their own, a `URLError`, a `CancellationError` while the
    ///   task is not cancelled, a `CredentialsError`, and another `AmplifyError`, as the Cognito client's errors are
    /// - When:
    ///    - an identity path is resolved with each
    /// - Then:
    ///    - the two `AmplifyError`s keep their own texts, the others get the generic texts, and each has the error it
    ///      threw underneath
    ///
    func testProviderFailuresAreCredentialsErrors() async throws {
        let expired = CredentialsError.sessionExpired("The session expired.", "Sign in again.")
        let cases: [(Error, ExpectedS3Error)] = [
            (FixtureError(), providerFailed),
            (URLError(.notConnectedToInternet), providerFailed),
            (CancellationError(), providerFailed),
            (expired, ExpectedS3Error(caseName: "credentials", description: "The session expired.", suggestion: "Sign in again.")),
            (
                SessionEndedError(
                    errorDescription: "The user's session has ended.",
                    recoverySuggestion: "Sign the user in.",
                    error: nil
                ),
                ExpectedS3Error(
                    caseName: "credentials",
                    description: "The user's session has ended.",
                    suggestion: "Sign the user in."
                )
            )
        ]
        for (thrown, expected) in cases {
            var resolver = try makeContext(ScriptedIdentityIDProvider([thrown]).closure).pathResolver()
            let error = try await failure(resolving: .fromIdentityID { "private/\($0)/a.txt" }, with: &resolver)
            assertS3Error(error, expected)
            let underlying = (error as? S3Error)?.underlyingError
            // By value, not type: a different `CredentialsError` or `URLError` underneath must fail.
            XCTAssertEqual(underlying.map { String(describing: $0) }, String(describing: thrown))
        }
    }

    /// An empty identity ID from the provider is a provider failure, whatever key the path would build from it.
    ///
    /// - Given: an identity ID provider that answers ""
    /// - When:
    ///    - `fromIdentityID { "private/\($0)/a.txt" }` and `fromIdentityID { "\($0)/a.txt" }` are resolved
    /// - Then:
    ///    - each is `.credentials` saying the provider returned an empty identity ID, with no error underneath, rather
    ///      than the key "private//a.txt" or `.validation` for a leading "/"
    ///
    func testAnEmptyIdentityIDIsACredentialsError() async throws {
        let context = try makeContext(ScriptedIdentityIDProvider(answer: { _ in "" }).closure)
        let paths: [S3Path] = [
            .fromIdentityID { "private/\($0)/a.txt" },
            .fromIdentityID { "\($0)/a.txt" }
        ]
        for path in paths {
            var resolver = context.pathResolver()
            let error = try await failure(resolving: path, with: &resolver)
            assertS3Error(error, emptyIdentityID)
            XCTAssertNil((error as? S3Error)?.underlyingError)
        }
    }

    /// A blank identity ID, or one with a "/" or a control character, is a provider failure too; other characters,
    /// spaces among them, are kept.
    ///
    /// - Given: identity ID providers that answer " ", a tab and a line break, "us-east-1:a/b", "/", a line break at
    ///   the end, a NUL and a DEL inside, and "us-east-1:a b"
    /// - When:
    ///    - `fromIdentityID { "private/\($0)/a.txt" }` is resolved with each
    /// - Then:
    ///    - the blank ones are `.credentials` saying the identity ID is blank, the next five `.credentials` saying it has
    ///      a "/" or a control character, each with no error underneath, rather than a key outside the identity's prefix
    ///    - "us-east-1:a b" gives the key "private/us-east-1:a b/a.txt"
    ///
    func testABlankIdentityIDOrOneWithASlashOrAControlCharacterIsACredentialsError() async throws {
        let cases: [(String, ExpectedS3Error)] = [
            (" ", blankIdentityID),
            ("\t\n", blankIdentityID),
            ("us-east-1:a/b", identityIDWithSlashOrControl),
            ("/", identityIDWithSlashOrControl),
            ("us-east-1:abc\n", identityIDWithSlashOrControl),
            ("us-east-1:a\u{0}b", identityIDWithSlashOrControl),
            ("us-east-1:a\u{7F}b", identityIDWithSlashOrControl)
        ]
        let path = S3Path.fromIdentityID { "private/\($0)/a.txt" }
        for (identityID, expected) in cases {
            var resolver = try makeContext { identityID }.pathResolver()
            let error = try await failure(resolving: path, with: &resolver)
            assertS3Error(error, expected)
            XCTAssertNil((error as? S3Error)?.underlyingError, "\"\(identityID)\"")
        }

        var resolver = try makeContext { "us-east-1:a b" }.pathResolver()
        let key = try await resolver.key(for: path)
        XCTAssertEqual(key, "private/us-east-1:a b/a.txt")
    }

    /// A cancelled task does not ask the identity ID provider.
    ///
    /// - Given: a task that is cancelled before it resolves an identity path, and a provider that counts its calls
    /// - When:
    ///    - the path is resolved
    /// - Then:
    ///    - it throws `CancellationError`, and the provider is never called
    ///
    func testACancelledTaskDoesNotAskTheProvider() async throws {
        let provider = ScriptedIdentityIDProvider()
        let context = try makeContext(provider.closure)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var resolver = context.pathResolver()
            return try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        }
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let calls = await provider.calls
        XCTAssertEqual(calls, 0)
    }

    /// A cancelled task still resolves a string path: only a call to the provider checks for a cancel.
    ///
    /// - Given: a task that is cancelled before it resolves a string path, and a provider that counts its calls
    /// - When:
    ///    - the path is resolved
    /// - Then:
    ///    - it gives the key, and the provider is never called
    ///
    func testACancelledTaskStillResolvesAStringPath() async throws {
        let provider = ScriptedIdentityIDProvider()
        let context = try makeContext(provider.closure)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var resolver = context.pathResolver()
            return try await resolver.key(for: .fromString("public/a.txt"))
        }
        let key = try await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(key, "public/a.txt")
        let calls = await provider.calls
        XCTAssertEqual(calls, 0)
    }

    /// A cancelled task still resolves an identity path from the identity ID its resolver already has.
    ///
    /// - Given: a resolver that has resolved an identity path, in a task that is then cancelled
    /// - When:
    ///    - the resolver resolves a second identity path
    /// - Then:
    ///    - it gives the key with the first identity ID, and the provider was called only once
    ///
    func testACancelledTaskStillUsesTheCachedIdentityId() async throws {
        let provider = ScriptedIdentityIDProvider()
        let context = try makeContext(provider.closure)
        let task = Task {
            var resolver = context.pathResolver()
            _ = try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
            withUnsafeCurrentTask { $0?.cancel() }
            return try await resolver.key(for: .fromIdentityID { "protected/\($0)/b.txt" })
        }
        let key = try await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(key, "protected/us-east-1:identity-1/b.txt")
        let calls = await provider.calls
        XCTAssertEqual(calls, 1)
    }

    /// With no provider, a cancelled task's identity path is still `.configuration`, not `CancellationError`.
    ///
    /// - Given: a client with no identity ID provider, and a task that is cancelled before it resolves an identity path
    /// - When:
    ///    - the path is resolved
    /// - Then:
    ///    - it is `.configuration`, with its exact texts
    ///
    func testACancelledTaskWithNoProviderIsStillConfiguration() async throws {
        let context = try makeContext(nil)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var resolver = context.pathResolver()
            return try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        }
        do {
            _ = try await task.value
            XCTFail("Expected .configuration")
        } catch {
            assertS3Error(error, noProvider)
        }
        XCTAssertTrue(task.isCancelled)
    }

    /// A provider failure after the task is cancelled is the cancel, not `.credentials`, and a debug line says what the
    /// cancel hid.
    ///
    /// - Given: identity ID providers that hold their failure until the test lets it go: one throws, one answers "", and
    ///   one answers an identity ID with a "/"; and a sink recording every log line
    /// - When:
    ///    - the task is cancelled while the provider runs, and then the provider fails
    /// - Then:
    ///    - the path throws `CancellationError`, with each provider
    ///    - each logs one debug line saying the call was cancelled after the error's type, or after the answer it
    ///      refused, and no line holds the identity ID
    ///
    func testAProviderFailureAfterACancelIsCancellationError() async throws {
        let sink = RecordingLogSink.shared
        let failingProviders: [((Gate) -> ScriptedIdentityIDProvider, String)] = [
            ({ ScriptedIdentityIDProvider([FixtureError()], gate: $0) }, "after FixtureError."),
            ({ ScriptedIdentityIDProvider(gate: $0, answer: { _ in "" }) }, "after an empty identity ID."),
            (
                { ScriptedIdentityIDProvider(gate: $0, answer: { _ in "us-east-1:a/b" }) },
                "after an identity ID with a \"/\" or a control character in it."
            )
        ]
        for (makeProvider, logged) in failingProviders {
            let gate = Gate()
            let provider = makeProvider(gate)
            let context = try makeContext(provider.closure)
            let linesBefore = sink.recorded.count
            let task = Task {
                var resolver = context.pathResolver()
                return try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
            }
            let asked = await provider.waitForCalls(1)
            XCTAssertTrue(asked)
            task.cancel()
            await gate.open()

            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            let lines = sink.recorded.dropFirst(linesBefore).filter { $0.contains("identity ID") }
            XCTAssertEqual(lines, ["debug AmplifyS3Client: Could not get the identity ID: cancelled, \(logged)"])
            XCTAssertFalse(lines.contains { $0.contains("us-east-1:a/b") })
        }
    }

    /// A provider that answers after the task is cancelled still gives the key, as in `perform`.
    ///
    /// - Given: an identity ID provider that holds its answer until the test lets it go
    /// - When:
    ///    - the task is cancelled while the provider runs, and then the provider answers
    /// - Then:
    ///    - the path resolves to the key with that identity ID
    ///
    func testAProviderAnswerAfterACancelGivesTheKey() async throws {
        let gate = Gate()
        let provider = ScriptedIdentityIDProvider(gate: gate)
        let context = try makeContext(provider.closure)
        let task = Task {
            var resolver = context.pathResolver()
            return try await resolver.key(for: .fromIdentityID { "private/\($0)/a.txt" })
        }
        let asked = await provider.waitForCalls(1)
        XCTAssertTrue(asked)
        task.cancel()
        await gate.open()

        let key = try await task.value
        XCTAssertEqual(key, "private/us-east-1:identity-1/a.txt")
    }

    /// No error text holds the key or the identity ID.
    ///
    /// - Given: a distinctive identity ID and object name, in paths that fail every way the resolver can: a string
    ///   and an identity key that start with "/", an empty identity key, a string and an identity key over 1,024 bytes,
    ///   no provider, providers that throw an error of their own and a `CredentialsError`, one that answers an empty
    ///   identity ID, and ones that answer the identity ID with a "/" or a line break after it
    /// - When:
    ///    - each path is resolved
    /// - Then:
    ///    - no description, suggestion or error description holds the name or the identity ID
    ///
    func testNoTextHoldsTheKeyOrTheIdentityId() async throws {
        let identityID = "us-east-1:\(UUID().uuidString)"
        let name = "secret-\(UUID().uuidString).txt"
        var errors: [Error] = []

        let answering = try makeContext { identityID }
        let invalid: [S3Path] = [
            .fromString("/\(name)"),
            .fromIdentityID { "/private/\($0)/\(name)" },
            .fromIdentityID { _ in "" },
            .fromString(name + String(repeating: "a", count: 1_024)),
            .fromIdentityID { "private/\($0)/\(name)" + String(repeating: "a", count: 1_024) }
        ]
        for path in invalid {
            var resolver = answering.pathResolver()
            let error = try await failure(resolving: path, with: &resolver)
            errors.append(error)
        }

        let providers: [AmplifyS3ClientIdentityIDProvider?] = [
            nil,
            ScriptedIdentityIDProvider([FixtureError()]).closure,
            ScriptedIdentityIDProvider([CredentialsError.notSignedIn("No user is signed in.", "Sign in.")]).closure,
            ScriptedIdentityIDProvider(answer: { _ in "" }).closure,
            ScriptedIdentityIDProvider(answer: { _ in identityID + "/x" }).closure,
            ScriptedIdentityIDProvider(answer: { _ in identityID + "\n" }).closure
        ]
        for provider in providers {
            var resolver = try makeContext(provider).pathResolver()
            let error = try await failure(resolving: .fromIdentityID { "private/\($0)/\(name)" }, with: &resolver)
            errors.append(error)
        }

        XCTAssertEqual(errors.count, 11)
        for error in errors {
            let s3Error = try XCTUnwrap(error as? S3Error, "\(error)")
            for text in [s3Error.errorDescription, s3Error.recoverySuggestion, String(describing: s3Error)] {
                XCTAssertFalse(text.contains(name), text)
                XCTAssertFalse(text.contains(identityID), text)
            }
        }
    }

    // MARK: - Helpers

    /// The context of a test client with `identityIDProvider`.
    private func makeContext(_ identityIDProvider: AmplifyS3ClientIdentityIDProvider?) throws -> ServiceContext {
        try AmplifyS3Client.test(options: AmplifyS3ClientOptions(identityIDProvider: identityIDProvider)).core.context
    }

    /// What `resolver` throws for `path`, resolved as a key, or as a prefix if `asPrefix`.
    private func failure(
        resolving path: S3Path,
        with resolver: inout PathResolver,
        asPrefix: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> Error {
        do {
            let key = try await asPrefix ? resolver.prefix(for: path) : resolver.key(for: path)
            XCTFail("Expected an error, not the key \"\(key)\"", file: file, line: line)
        } catch {
            return error
        }
        throw FixtureError()
    }
}

/// An identity ID provider that answers from a script, one outcome per call, and counts its calls. A call that
/// succeeds returns `answer` for its call number, "us-east-1:identity-<call number>" by default.
private actor ScriptedIdentityIDProvider {
    private var script: [Error?]
    private let gate: Gate?
    private let answer: @Sendable (Int) -> String
    /// How many times it was called.
    private(set) var calls = 0

    /// - Parameters:
    ///   - script: What each call throws, in order; `nil`, or the end of the script, returns an identity ID.
    ///   - gate: Held open before each call returns.
    ///   - answer: The identity ID that a call which succeeds returns, from its call number.
    init(
        _ script: [Error?] = [],
        gate: Gate? = nil,
        answer: @escaping @Sendable (Int) -> String = { "us-east-1:identity-\($0)" }
    ) {
        self.script = script
        self.gate = gate
        self.answer = answer
    }

    /// The closure to pass as `identityIDProvider`.
    nonisolated var closure: AmplifyS3ClientIdentityIDProvider {
        { try await self.identityID() }
    }

    /// Whether it has been called `count` times, checked every millisecond for at most 10 seconds.
    func waitForCalls(_ count: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while calls < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return calls == count
    }

    private func identityID() async throws -> String {
        calls += 1
        let call = calls
        let outcome = script.isEmpty ? nil : script.removeFirst()
        await gate?.wait()
        if let outcome {
            throw outcome
        }
        return answer(call)
    }
}

/// An `AmplifyError` other than `CredentialsError`, as the Cognito client's `AmplifyCognitoClientError` is.
private struct SessionEndedError: AmplifyError {
    let errorDescription: ErrorDescription
    let recoverySuggestion: RecoverySuggestion
    let underlyingError: Error?

    init(errorDescription: ErrorDescription, recoverySuggestion: RecoverySuggestion, error: Error?) {
        self.errorDescription = errorDescription
        self.recoverySuggestion = recoverySuggestion
        self.underlyingError = error
    }
}
