import Darwin
import Foundation
import Network
import Security
import XCTest
@testable import ClawBar

/// ClawBar's own sign-in. The failures that matter are the ones that would bring back
/// "Reconnect": a lost rotated token, racing refreshes, and logging out on errors that do
/// not mean the sign-in has ended.
final class ClaudeSignInTests: XCTestCase {
    private final class MemoryStorage: ClaudeTokenStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: StoredClaudeSignIn?
        private var failSaves = false
        private var failDeletes = false
        private var saveInteraction: [Bool] = []
        private var onRead: (@Sendable () -> Void)?
        init(_ tokens: ClaudeTokens? = nil) { stored = tokens.map(StoredClaudeSignIn.active) }
        var tokens: ClaudeTokens? { lock.withLock { stored?.tokens } }
        var saveInteractionRequests: [Bool] { lock.withLock { saveInteraction } }
        func failingSaves(_ fail: Bool) { lock.withLock { failSaves = fail } }
        func failingDeletes(_ fail: Bool) { lock.withLock { failDeletes = fail } }
        func observeReads(_ observer: @escaping @Sendable () -> Void) { lock.withLock { onRead = observer } }
        func load() throws -> StoredClaudeSignIn? {
            lock.withLock {
                onRead?()
                return stored
            }
        }
        func save(_ signIn: StoredClaudeSignIn, allowInteraction: Bool) throws {
            try lock.withLock {
                saveInteraction.append(allowInteraction)
                if failSaves { throw TokenStorageError(status: errSecInteractionNotAllowed) }
                stored = signIn
            }
        }
        func delete() throws {
            try lock.withLock {
                if failDeletes { throw TokenStorageError(status: errSecIO) }
                stored = nil
            }
        }
    }

    /// Records every token-endpoint body and answers from a script.
    private final class TokenServer: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [[String: String]] = []
        private var delay: Duration = .zero
        var respond: @Sendable ([String: String]) -> (Int, String)
        init(_ respond: @escaping @Sendable ([String: String]) -> (Int, String)) { self.respond = respond }
        var requests: [[String: String]] { lock.withLock { bodies } }
        func delaying(_ duration: Duration) { lock.withLock { delay = duration } }

        var transport: HTTPTransport {
            { [self] request in
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]) ?? [:]
                let pause = lock.withLock { () -> Duration in bodies.append(body); return delay }
                if pause > .zero { try await Task.sleep(for: pause) }
                let (status, json) = respond(body)
                if status < 0 { throw URLError(.notConnectedToInternet) }
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), response)
            }
        }
    }

    private static let signInID = UUID()

    private static func tokens(access: String = "access-1", refresh: String = "refresh-1",
                               expiresIn: TimeInterval, chainEnds: TimeInterval? = 29 * 86_400) -> ClaudeTokens {
        ClaudeTokens(accessToken: access, accessExpiresAt: Date().addingTimeInterval(expiresIn),
                     refreshToken: refresh, refreshExpiresAt: chainEnds.map { Date().addingTimeInterval($0) },
                     signInID: signInID)
    }

    private static func granted(_ n: Int, rotate: Bool = true, scope: String? = "user:profile") -> String {
        let refresh = rotate ? #","refresh_token":"refresh-\#(n)""# : ""
        let grantedScope = scope.map { #","scope":"\#($0)""# } ?? ""
        return #"{"access_token":"access-\#(n)","expires_in":28800,"refresh_token_expires_in":2506252\#(refresh)\#(grantedScope),"token_type":"Bearer"}"#
    }

    // MARK: PKCE

    func testPKCEChallengeMatchesTheRFC7636Example() {
        XCTAssertEqual(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let verifier = PKCE.verifier()
        XCTAssertGreaterThanOrEqual(verifier.count, 43)   // RFC 7636 §4.1 minimum
        XCTAssertNil(verifier.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    // MARK: Refresh

    func testAValidAccessTokenIsUsedWithoutTouchingTheNetwork() async throws {
        let server = TokenServer { _ in XCTFail("unexpected refresh"); return (500, "") }
        let session = ClaudeSession(storage: MemoryStorage(Self.tokens(expiresIn: 3600)), transport: server.transport)
        let tokens = try await session.accessToken()
        XCTAssertEqual(tokens.accessToken, "access-1")
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testNearExpiryRefreshesAndPersistsTheRotatedTokenUnderTheSameSignIn() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 60))   // inside the 120s margin
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let session = ClaudeSession(storage: storage, transport: server.transport)

        let tokens = try await session.accessToken()

        XCTAssertEqual(tokens.accessToken, "access-2")
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-2")
        XCTAssertEqual(storage.tokens?.signInID, Self.signInID, "a refresh must not look like a new account")
        XCTAssertEqual(server.requests.first?["grant_type"], "refresh_token")
        XCTAssertEqual(server.requests.first?["refresh_token"], "refresh-1")
        XCTAssertEqual(server.requests.first?["client_id"], ClaudeOAuth.clientID)
        XCTAssertEqual(server.requests.first?["scope"], "user:profile")
    }

    func testAResponseWithoutANewRefreshTokenKeepsTheCurrentOne() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (200, Self.granted(2, rotate: false)) }
        let tokens = try await ClaudeSession(storage: storage, transport: server.transport).accessToken()
        XCTAssertEqual(tokens.refreshToken, "refresh-1")
        XCTAssertEqual(storage.tokens?.accessToken, "access-2")
    }

    func testConcurrentCallersShareOneRefresh() async throws {
        // Rotation kills the old refresh token on use, so two refreshes would sign each
        // other out. Every caller must wait for the one already in flight.
        let server = TokenServer { _ in (200, Self.granted(2)) }
        server.delaying(.milliseconds(150))
        let session = ClaudeSession(storage: MemoryStorage(Self.tokens(expiresIn: 0)), transport: server.transport)

        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 { group.addTask { try await session.accessToken().accessToken } }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        XCTAssertEqual(Set(results), ["access-2"])
        XCTAssertEqual(server.requests.count, 1)
    }

    func testIndependentSessionsOnlyRotateTheSharedTokenOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (200, Self.granted(2)) }
        server.delaying(.milliseconds(200))
        let first = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let second = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)

        async let firstToken = first.accessToken()
        async let secondToken = second.accessToken()
        let (firstResult, secondResult) = try await (firstToken, secondToken)

        XCTAssertEqual(firstResult, secondResult)
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-2")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testAStaleRejectionCannotRenewOrDeleteAnotherSessionsNewToken() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let storage = MemoryStorage(Self.tokens(expiresIn: 3_600))
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let first = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let second = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let rejected = try await second.accessToken()
        let renewed = try await first.accessToken(replacing: rejected)

        let current = try await second.accessToken(replacing: rejected)
        XCTAssertEqual(current, renewed)
        XCTAssertEqual(server.requests.count, 1)
        do {
            try await second.signOut(afterRejectionOf: rejected)
            XCTFail("Rejection of the old access token must not remove the new one")
        } catch is CancellationError {
        }
        XCTAssertEqual(storage.tokens, renewed)

        try await first.signOut()
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await second.accessToken() }
    }

    func testAStaleRejectionCannotExpireANewerRefreshTokenWithTheSameAccessToken() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let original = Self.tokens(expiresIn: 3_600)
        let storage = MemoryStorage(original)
        let payload = Self.granted(2).replacingOccurrences(of: "access-2", with: "access-1")
        let server = TokenServer { _ in (200, payload) }
        let owner = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let other = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)

        let replacement = try await owner.accessToken(forceRefresh: true)
        XCTAssertEqual(replacement.accessToken, original.accessToken)
        XCTAssertNotEqual(replacement.refreshToken, original.refreshToken)

        do {
            try await other.signOut(afterRejectionOf: original)
            XCTFail("The rejected access token belonged to an older saved credential.")
        } catch is CancellationError {
        }
        XCTAssertEqual(storage.tokens, replacement)
    }

    func testLateRefreshCannotRestoreASignedOutSession() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let (requests, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let session = ClaudeSession(storage: storage, transport: { request in
            await withCheckedContinuation { started.yield($0) }
            return try await server.transport(request)
        })
        let refresh = Task {
            defer { started.finish() }
            return try await session.accessToken()
        }
        var iterator = requests.makeAsyncIterator()
        let pending = await iterator.next()
        let releaseResponse = try XCTUnwrap(pending)
        try await session.signOut()
        releaseResponse.resume()

        do {
            _ = try await refresh.value
            XCTFail("A signed-out refresh must be cancelled")
        } catch is CancellationError {
        }
        XCTAssertNil(storage.tokens)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await session.accessToken() }
    }

    func testFailedSignOutLeavesTheSessionAvailableForRetry() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 3_600))
        let server = TokenServer { _ in XCTFail("Unexpected network request"); return (500, "") }
        let session = ClaudeSession(storage: storage, transport: server.transport)
        storage.failingDeletes(true)

        do {
            try await session.signOut()
            XCTFail("Sign Out must report a Keychain failure")
        } catch let error as TokenStorageError {
            XCTAssertEqual(error.status, errSecIO)
        }
        let current = try await session.accessToken()
        XCTAssertEqual(current, storage.tokens)

        storage.failingDeletes(false)
        try await session.signOut()
        XCTAssertNil(storage.tokens)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await session.accessToken() }
    }

    func testLateRefreshRejectionCannotSignOutAReplacementSession() async throws {
        let oldTokens = Self.tokens(expiresIn: 0)
        let storage = MemoryStorage(oldTokens)
        let (requests, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let server = TokenServer { body in
            if body["grant_type"] == "refresh_token" { return (400, #"{"error":"invalid_grant"}"#) }
            return (200, Self.granted(2))
        }
        let session = ClaudeSession(storage: storage, transport: { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]
            if body?["grant_type"] == "refresh_token" {
                await withCheckedContinuation { started.yield($0) }
            }
            return try await server.transport(request)
        }, openURL: Self.browser())
        let refresh = Task {
            defer { started.finish() }
            return try await session.accessToken()
        }
        var iterator = requests.makeAsyncIterator()
        let pending = await iterator.next()
        let releaseRejection = try XCTUnwrap(pending)
        do {
            try await session.signIn()
        } catch {
            releaseRejection.resume()
            throw error
        }
        releaseRejection.resume()

        do {
            _ = try await refresh.value
            XCTFail("The replacement sign-in must supersede the old refresh")
        } catch is CancellationError {
        }
        do {
            try await session.signOut(afterRejectionOf: oldTokens)
            XCTFail("The replacement sign-in must also supersede a late usage rejection")
        } catch is CancellationError {
        }
        let tokens = try await session.accessToken()
        XCTAssertEqual(tokens.accessToken, "access-2")
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-2")
    }

    func testARotatedTokenSurvivesAFailedKeychainWrite() async throws {
        // The previous refresh token is already dead once the server rotates it. If the
        // Keychain write fails, the new one must still be used, from memory.
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        storage.failingSaves(true)
        let server = TokenServer { body in (200, Self.granted(body["refresh_token"] == "refresh-1" ? 2 : 3)) }
        let session = ClaudeSession(storage: storage, transport: server.transport)

        _ = try await session.accessToken()
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-1", "write failed, as arranged")

        _ = try await session.accessToken(forceRefresh: true)
        XCTAssertEqual(server.requests.map { $0["refresh_token"] }, ["refresh-1", "refresh-2"],
                       "the second refresh must present the rotated token, not the dead one")

        storage.failingSaves(false)
        _ = try await session.accessToken()
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-3", "saved once the Keychain recovers")
        XCTAssertEqual(storage.saveInteractionRequests, [false, false, false, false])
    }

    func testAutomaticExpiryInAnotherSessionPreservesAnUnsavedRotation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let previous = Self.tokens(expiresIn: 0)
        let storage = MemoryStorage(previous)
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let owner = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        storage.failingSaves(true)
        let rotated = try await owner.accessToken()
        XCTAssertEqual(storage.tokens, previous)

        storage.failingSaves(false)
        let staleServer = TokenServer { _ in (400, #"{"error":"invalid_grant"}"#) }
        let other = ClaudeSession(storage: storage, lockURL: lockURL, transport: staleServer.transport)
        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await other.accessToken() }
        XCTAssertEqual(try storage.load(), .expired(fingerprint: previous.fingerprint))
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await other.accessToken() }

        let recovered = try await owner.accessToken()
        XCTAssertEqual(recovered, rotated)
        XCTAssertEqual(storage.tokens, rotated)
        let synced = try await other.accessToken()
        XCTAssertEqual(synced, rotated)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(staleServer.requests.count, 1)
    }

    func testChangedExpiryDatesCannotReviveARejectedCredential() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let original = Self.tokens(expiresIn: 3_600)
        let storage = MemoryStorage(original)
        let server = TokenServer { _ in (200, Self.granted(1, rotate: false)) }
        let owner = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let other = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)

        storage.failingSaves(true)
        let updated = try await owner.accessToken(forceRefresh: true)
        XCTAssertNotEqual(updated, original)
        XCTAssertEqual(updated.fingerprint, original.fingerprint)
        storage.failingSaves(false)

        try await other.signOut(afterRejectionOf: original)
        let expired = StoredClaudeSignIn.expired(fingerprint: original.fingerprint)
        XCTAssertEqual(try storage.load(), expired)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await owner.accessToken() }
        XCTAssertEqual(try storage.load(), expired)
    }

    func testExplicitSignOutClearsAnUnsavedRotationEvenAfterAutomaticExpiry() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let owner = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        storage.failingSaves(true)
        let rotated = try await owner.accessToken()

        storage.failingSaves(false)
        let staleServer = TokenServer { _ in (400, #"{"error":"invalid_grant"}"#) }
        let other = ClaudeSession(storage: storage, lockURL: lockURL, transport: staleServer.transport)
        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await other.accessToken() }

        storage.failingSaves(true)
        let stillPending = try await owner.accessToken()
        XCTAssertEqual(stillPending, rotated)
        try await other.signOut()
        storage.failingSaves(false)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await owner.accessToken() }
        XCTAssertNil(try storage.load())
    }

    func testForcedRenewalsWaitForAnActualRefreshAfterAKeychainSaveRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        storage.failingSaves(true)
        let server = TokenServer { body in (200, Self.granted(body["refresh_token"] == "refresh-1" ? 2 : 3)) }
        let session = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        let rotated = try await session.accessToken()
        storage.failingSaves(false)

        let descriptor = open(lockURL.path, O_RDWR)
        guard descriptor >= 0 else { return XCTFail("Could not open the test lock") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("Could not hold the test lock") }

        let (reads, didRead) = AsyncStream<Void>.makeStream()
        defer { didRead.finish() }
        storage.observeReads { _ = didRead.yield(()) }
        var read = reads.makeAsyncIterator()
        let saveRetry = Task { try await session.accessToken() }
        _ = await read.next()
        let first = Task { try await session.accessToken(replacing: rotated) }
        _ = await read.next()
        let second = Task { try await session.accessToken(replacing: rotated) }
        _ = await read.next()
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)

        let saved = try await saveRetry.value
        XCTAssertEqual(saved, rotated)
        let firstReplacement = try await first.value
        let secondReplacement = try await second.value
        XCTAssertEqual(firstReplacement.accessToken, "access-3")
        XCTAssertEqual(firstReplacement, secondReplacement)
        XCTAssertEqual(server.requests.compactMap { $0["refresh_token"] }, ["refresh-1", "refresh-2"])
    }

    func testOnlyInvalidGrantEndsTheSignIn() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (400, #"{"error":"invalid_grant","error_description":"Refresh token revoked"}"#) }
        let session = ClaudeSession(storage: storage, transport: server.transport)

        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await session.accessToken() }
        XCTAssertNil(storage.tokens)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await session.accessToken() }
        XCTAssertEqual(server.requests.count, 1, "a signed-out session makes no further requests")
        XCTAssertEqual(storage.saveInteractionRequests, [false])
    }

    func testFailedExpiryWriteIsRetriedAfterKeychainBecomesWritable() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let original = Self.tokens(expiresIn: 0)
        let storage = MemoryStorage(original)
        let server = TokenServer { _ in (400, #"{"error":"invalid_grant"}"#) }
        let running = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)

        storage.failingSaves(true)
        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await running.accessToken() }
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await running.accessToken() }
        XCTAssertEqual(storage.tokens, original)

        storage.failingSaves(false)
        var updatedDates = original
        updatedDates.accessExpiresAt = Date().addingTimeInterval(3_600)
        try storage.save(.active(updatedDates), allowInteraction: false)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await running.accessToken() }
        XCTAssertEqual(try storage.load(), .expired(fingerprint: original.fingerprint))

        let restarted = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await restarted.accessToken() }
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(storage.saveInteractionRequests, [false, false, false, false])
    }

    func testExpiryRetryPreservesANewerCredentialInKeychain() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockURL = directory.appending(path: "claude-sign-in.lock")
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (400, #"{"error":"invalid_grant"}"#) }
        let running = ClaudeSession(storage: storage, lockURL: lockURL, transport: server.transport)

        storage.failingSaves(true)
        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await running.accessToken() }

        storage.failingSaves(false)
        let replacement = Self.tokens(access: "access-2", refresh: "refresh-2", expiresIn: 3_600)
        try storage.save(.active(replacement), allowInteraction: false)
        let current = try await running.accessToken()
        XCTAssertEqual(current, replacement)
        XCTAssertEqual(storage.tokens, replacement)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(storage.saveInteractionRequests, [false, false])
    }

    func testOtherRefreshFailuresKeepTheSignIn() async throws {
        // A 400 for any other reason, a server error, or no network: none of these mean
        // the sign-in has ended, so none may delete it.
        for (status, body) in [(400, #"{"error":"invalid_request"}"#), (500, "oops"), (502, "<html>"), (-1, "")] {
            let storage = MemoryStorage(Self.tokens(expiresIn: 0))
            let session = ClaudeSession(storage: storage, transport: TokenServer { _ in (status, body) }.transport)
            await assertFetchError(.other, nil) { _ = try await session.accessToken() }
            XCTAssertEqual(storage.tokens?.refreshToken, "refresh-1", "status \(status) must not sign out")
        }
    }

    func testRenewalWithDifferentPermissionsEndsTheSignIn() async {
        let storage = MemoryStorage(Self.tokens(expiresIn: 0))
        let server = TokenServer { _ in (200, Self.granted(2, scope: "user:profile fixture:extra")) }
        let session = ClaudeSession(storage: storage, transport: server.transport)

        await assertFetchError(.auth, nil) { _ = try await session.accessToken() }
        XCTAssertNil(storage.tokens)
        await assertFetchError(.auth, ClaudeSession.signInMessage) { _ = try await session.accessToken() }
        XCTAssertEqual(server.requests.count, 1)
    }

    func testAnEndedRefreshChainSignsOutWithoutAskingTheServer() async throws {
        let storage = MemoryStorage(Self.tokens(expiresIn: 0, chainEnds: -60))
        let server = TokenServer { _ in XCTFail("no request expected"); return (500, "") }
        let session = ClaudeSession(storage: storage, transport: server.transport)
        await assertFetchError(.expired, ClaudeSession.endedMessage) { _ = try await session.accessToken() }
        XCTAssertNil(storage.tokens)
    }

    // MARK: Sign-in, through the real loopback listener

    /// Stands in for the browser: reads the authorize URL and calls the redirect.
    private static func browser(code: String = "auth-code", state override: String? = nil,
                                error: String? = nil,
                                checkPage: (@Sendable (String) -> Void)? = nil) -> @Sendable (URL) async -> Void {
        { url in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value = { (name: String) in query.first { $0.name == name }?.value }
            var callback = URLComponents(string: value("redirect_uri") ?? "")!
            let outcome = error.map { URLQueryItem(name: "error", value: $0) } ?? URLQueryItem(name: "code", value: code)
            callback.queryItems = [outcome, URLQueryItem(name: "state", value: override ?? value("state"))]
            let response = try? await URLSession.shared.data(from: callback.url!)
            checkPage?(String(decoding: response?.0 ?? Data(), as: UTF8.self))
        }
    }

    func testSignInCompletesThroughTheLoopbackListener() async throws {
        let storage = MemoryStorage()
        let server = TokenServer { _ in (200, Self.granted(1)) }
        let opened = OSAllocatedURLBox()
        let browser = Self.browser()
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: { url in
            opened.set(url)
            await browser(url)
        })

        try await session.signIn()

        let query = try XCTUnwrap(opened.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        let value = { (name: String) in query.queryItems?.first { $0.name == name }?.value }
        XCTAssertEqual(query.host, "claude.com")
        XCTAssertEqual(value("client_id"), ClaudeOAuth.clientID)
        XCTAssertEqual(value("scope"), "user:profile")
        XCTAssertEqual(value("code_challenge_method"), "S256")
        XCTAssertTrue(value("redirect_uri")?.hasPrefix("http://localhost:") == true)

        let exchange = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(exchange["grant_type"], "authorization_code")
        XCTAssertEqual(exchange["code"], "auth-code")
        XCTAssertEqual(exchange["redirect_uri"], value("redirect_uri"))
        XCTAssertEqual(exchange["state"], value("state"))
        XCTAssertEqual(PKCE.challenge(for: exchange["code_verifier"] ?? ""), value("code_challenge"),
                       "the verifier sent must be the one the challenge was made from")
        XCTAssertEqual(storage.tokens?.accessToken, "access-1")
        XCTAssertEqual(storage.tokens?.refreshToken, "refresh-1")
        XCTAssertEqual(storage.saveInteractionRequests, [true])
    }

    func testCallbackWaitsForTheFullRequestLine() async throws {
        let server = LoopbackCallbackServer(expectedState: "test")
        let port = try await server.start()
        defer { server.stop() }
        let connection = NWConnection(host: "localhost", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }

        connection.send(content: Data("GET /callback?".utf8), completion: .idempotent)
        try await Task.sleep(for: .milliseconds(200))
        connection.send(content: Data("code=fixture&state=test HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8),
                        completion: .idempotent)

        let callback = try await server.waitForCallback(timeout: 2)
        XCTAssertEqual(callback["code"], "fixture")
        XCTAssertEqual(callback["state"], "test")
    }

    func testNewSignInRequiresAKeychainWrite() async throws {
        let oldTokens = Self.tokens(expiresIn: 3_600)
        let storage = MemoryStorage(oldTokens)
        storage.failingSaves(true)
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: Self.browser())

        await assertFetchError(.other, "ClawBar couldn’t save its sign-in to the Keychain. Try again.") {
            try await session.signIn()
        }
        let current = try await session.accessToken()
        XCTAssertEqual(current, oldTokens)
        XCTAssertEqual(storage.tokens, oldTokens)

        storage.failingSaves(false)
        try await session.signIn()
        let restarted = ClaudeSession(storage: storage, transport: server.transport)
        let saved = try await restarted.accessToken()
        XCTAssertEqual(saved.accessToken, "access-2")
        XCTAssertNotEqual(saved.signInID, oldTokens.signInID)
    }

    func testSignInRejectsBroaderScopeBeforeReplacingTheStoredSession() async throws {
        let current = Self.tokens(expiresIn: 3_600)
        let storage = MemoryStorage(current)
        let server = TokenServer { _ in (200, Self.granted(2, scope: "user:profile fixture:extra")) }
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: Self.browser())

        await assertFetchError(.auth, "Claude returned a sign-in with different permissions. Sign in again.") {
            try await session.signIn()
        }
        XCTAssertEqual(storage.tokens, current)
        let tokens = try await session.accessToken()
        XCTAssertEqual(tokens, current)
    }

    func testSignInAllowsAnOmittedScope() async throws {
        let storage = MemoryStorage()
        let server = TokenServer { _ in (200, Self.granted(2, scope: nil)) }
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: Self.browser())

        try await session.signIn()
        XCTAssertEqual(storage.tokens?.accessToken, "access-2")
    }

    func testTokenTransportDoesNotFollowARedirect() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let (ports, ready) = AsyncStream<UInt16>.makeStream()
        let queue = DispatchQueue(label: "ClawBarTests.TokenRedirect")
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let port = listener.port?.rawValue { ready.yield(port) }
                ready.finish()
            case .failed, .cancelled:
                ready.finish()
            default:
                break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            let tokenRequest = Data("POST /token ".utf8)
            connection.receive(minimumIncompleteLength: tokenRequest.count, maximumLength: 4_096) { data, _, _, _ in
                let status = data?.starts(with: tokenRequest) == true
                    ? "307 Temporary Redirect\r\nLocation: /redirected"
                    : "204 No Content"
                let response = Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        var iterator = ports.makeAsyncIterator()
        let listeningPort = await iterator.next()
        let port = try XCTUnwrap(listeningPort)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://localhost:\(port)/token")))
        request.httpMethod = "POST"
        request.httpBody = Data("fixture".utf8)

        let (_, response) = try await ClaudeSession.urlSessionTransport(request)
        XCTAssertEqual(response.statusCode, 307)
        XCTAssertEqual(response.url?.path, "/token")
    }

    func testTokenExchangePreservesRetryAfter() async throws {
        let storage = MemoryStorage()
        let now = Date()
        let session = ClaudeSession(storage: storage, transport: { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                                           headerFields: ["Retry-After": "120"])!
            return (Data(), response)
        }, openURL: Self.browser(), clock: { now })

        do {
            try await session.signIn()
            XCTFail("Expected a rate limit")
        } catch let error as FetchError {
            XCTAssertEqual(error.kind, .limited)
            XCTAssertEqual(error.retryAt, now.addingTimeInterval(120))
        }
        XCTAssertNil(storage.tokens)
    }

    func testSignInRejectsAMismatchedState() async throws {
        let storage = MemoryStorage()
        let server = TokenServer { _ in XCTFail("must not exchange a forged code"); return (200, Self.granted(1)) }
        let session = ClaudeSession(storage: storage, transport: server.transport,
                                    openURL: Self.browser(state: "previous-attempt"), callbackTimeout: 0.3)
        await assertFetchError(.auth, "The sign-in timed out. Try again.") { try await session.signIn() }
        XCTAssertNil(storage.tokens)
    }

    func testUnrelatedCallbacksLeaveTheCurrentApprovalPending() async throws {
        let storage = MemoryStorage()
        let server = TokenServer { _ in (200, Self.granted(2)) }
        let staleApproval = Self.browser(state: "previous-attempt")
        let staleDenial = Self.browser(state: "previous-attempt", error: "access_denied") { page in
            XCTAssertTrue(page.contains("did not match"))
        }
        let approval = Self.browser()
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: { url in
            await staleApproval(url)
            await staleDenial(url)
            await approval(url)
        })

        try await session.signIn()
        XCTAssertEqual(storage.tokens?.accessToken, "access-2")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testDeclinedSignInSaysSo() async throws {
        let session = ClaudeSession(storage: MemoryStorage(), transport: TokenServer { _ in (500, "") }.transport,
                                    openURL: Self.browser(error: "access_denied") { page in
            XCTAssertTrue(page.contains("ClawBar wasn’t signed in"))
        })
        await assertFetchError(.auth, "The sign-in was declined.") { try await session.signIn() }
    }

    func testBrowserDoesNotConfirmAnUnsuccessfulTokenExchange() async {
        let storage = MemoryStorage()
        let session = ClaudeSession(storage: storage, transport: TokenServer { _ in (500, "") }.transport,
                                    openURL: Self.browser { page in
            XCTAssertTrue(page.contains("<h1>Return to ClawBar</h1>"))
            XCTAssertFalse(page.contains("ClawBar is signed in"))
        })
        await assertFetchError(.auth, "Claude didn’t accept the sign-in (500). Try again.") { try await session.signIn() }
        XCTAssertNil(storage.tokens)
    }

    func testCancellingDuringTokenExchangeDoesNotSaveTheSignIn() async throws {
        let storage = MemoryStorage()
        let (requests, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let server = TokenServer { _ in (200, Self.granted(1)) }
        let session = ClaudeSession(storage: storage, transport: { request in
            await withCheckedContinuation { started.yield($0) }
            return try await server.transport(request)
        }, openURL: Self.browser())
        let attempt = Task {
            defer { started.finish() }
            try await session.signIn()
        }
        var iterator = requests.makeAsyncIterator()
        let pending = await iterator.next()
        let releaseResponse = try XCTUnwrap(pending)
        attempt.cancel()
        releaseResponse.resume()

        do {
            try await attempt.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertNil(storage.tokens)
    }

    func testCancellingStopsWaitingForTheBrowser() async throws {
        let session = ClaudeSession(storage: MemoryStorage(), transport: TokenServer { _ in (500, "") }.transport,
                                    openURL: { _ in })   // the user never approves
        let attempt = Task { try await session.signIn() }
        try await Task.sleep(for: .milliseconds(200))
        attempt.cancel()
        do {
            try await attempt.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        }
    }

    func testAnUnansweredSignInTimesOut() async throws {
        let session = ClaudeSession(storage: MemoryStorage(), transport: TokenServer { _ in (500, "") }.transport,
                                    openURL: { _ in }, callbackTimeout: 0.3)
        await assertFetchError(.auth, "The sign-in timed out. Try again.") { try await session.signIn() }
    }

    @MainActor func testRestartRecoversASavedApprovalBeforeThePreferenceWasWritten() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: identifier)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer {
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: directory)
        }
        let storage = MemoryStorage()
        let server = TokenServer { _ in (200, Self.granted(1)) }
        let session = ClaudeSession(storage: storage, transport: server.transport, openURL: Self.browser())
        try await session.signIn()
        XCTAssertNotNil(storage.tokens)
        XCTAssertFalse(defaults.bool(forKey: "signedInWithClaude"))

        let restartedSession = ClaudeSession(storage: storage, transport: server.transport)
        let model = AppModel(channel: .release, defaults: defaults, historyDirectory: directory,
                             savedSignIn: { try await restartedSession.savedSignIn() },
                             signInToClaude: { XCTFail("An existing approval should not open the browser") },
                             fetchUsage: { _ in
            _ = try await restartedSession.accessToken()
            let snapshot = Snapshot(session: nil, weekly: nil, fetchedAt: Date())
            return .init(snapshot: snapshot, resetOffers: nil, account: nil)
        })

        let recovered = try await model.restoreSavedSignIn()
        XCTAssertTrue(recovered)
        XCTAssertFalse(model.needsUsageSetup)
        XCTAssertTrue(defaults.bool(forKey: "signedInWithClaude"))
        XCTAssertEqual(model.state, .loading)
        await model.refresh()
        XCTAssertEqual(model.state, .ok)
        XCTAssertEqual(server.requests.count, 1, "Only the original approval should reach the token endpoint")
    }

    @MainActor func testRelaunchClearsThePreferenceAfterKeychainDeletion() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: identifier)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer {
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: "signedInWithClaude")
        let storage = MemoryStorage(Self.tokens(expiresIn: 3_600))
        try await ClaudeSession(storage: storage).signOut()
        XCTAssertNil(try storage.load())

        let restartedSession = ClaudeSession(storage: storage)
        let model = AppModel(channel: .release, defaults: defaults, historyDirectory: directory,
                             savedSignIn: { try await restartedSession.savedSignIn() },
                             fetchUsage: { _ in
            XCTFail("Startup must not poll after its Keychain item was deleted")
            throw CancellationError()
        })
        let recovered = try await model.restoreSavedSignIn()
        XCTAssertFalse(recovered)
        XCTAssertTrue(model.needsUsageSetup)
        XCTAssertFalse(model.canPoll)
        XCTAssertFalse(defaults.bool(forKey: "signedInWithClaude"))
        await model.refresh()
        XCTAssertEqual(model.state, .noToken)
    }

    // MARK: Helpers

    private final class OSAllocatedURLBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: URL?
        var url: URL? { lock.withLock { stored } }
        func set(_ url: URL) { lock.withLock { stored = url } }
    }

    private func assertFetchError(_ kind: FetchError.Kind, _ message: String?,
                                  file: StaticString = #filePath, line: UInt = #line,
                                  _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected FetchError \(kind)", file: file, line: line)
        } catch let error as FetchError {
            XCTAssertEqual(error.kind, kind, error.message, file: file, line: line)
            if let message { XCTAssertEqual(error.message, message, file: file, line: line) }
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}
