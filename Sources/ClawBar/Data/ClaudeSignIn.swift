import AppKit
import CryptoKit
import Darwin
import Foundation
import Network
import Security

/// ClawBar's own sign-in to Claude.
///
/// ClawBar signs in through the browser and keeps its own tokens in its own Keychain item.
/// It renews them itself, as DexBar's Codex client does. Earlier builds borrowed Claude
/// Code's Keychain item instead. That item belongs to another app, so macOS kept asking
/// for access. Its access token also lasts hours and only Claude Code renews it, so
/// ClawBar fell over whenever Claude Code had not run recently.
///
/// Anthropic offers no OAuth client for third-party apps, so this uses Claude Code's
/// public client ID. Claude's approval page therefore names Claude Code. The values were
/// read from the Claude Code 2.1.326 binary, and the whole flow was observed working on
/// 2026-12-01. See VERIFICATION.md.
enum ClaudeOAuth {
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let authorizeURL = URL(string: "https://claude.com/cai/oauth/authorize")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// Read-only usage and account details, nothing more. A token with this scope cannot
    /// send messages or spend the plan. Observed: the server grants exactly this scope.
    static let scope = "user:profile"
    /// An honest User-Agent. The token endpoint served a non-JSON page to Python's
    /// default agent, and accepted this one.
    static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "ClawBar/\(version) (macOS)"
    }
}

struct ClaudeTokens: Codable, Equatable {
    var accessToken: String
    var accessExpiresAt: Date
    var refreshToken: String
    var refreshExpiresAt: Date?
    /// Stable for one sign-in across every refresh. Readings, offers and alert state are
    /// tied to it, so an eight-hourly token refresh does not discard cached data.
    var signInID: UUID

    var fingerprint: Data {
        let access = Data(SHA256.hash(data: Data(accessToken.utf8)))
        let refresh = Data(SHA256.hash(data: Data(refreshToken.utf8)))
        return Data(SHA256.hash(data: Data(signInID.uuidString.utf8) + access + refresh))
    }
}

enum StoredClaudeSignIn: Codable, Equatable {
    case active(ClaudeTokens)
    case expired(fingerprint: Data)

    var tokens: ClaudeTokens? {
        if case .active(let tokens) = self { return tokens }
        return nil
    }
}

protocol ClaudeTokenStorage: Sendable {
    func load() throws -> StoredClaudeSignIn?
    func save(_ signIn: StoredClaudeSignIn, allowInteraction: Bool) throws
    func delete() throws
}

struct TokenStorageError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "ClawBar couldn’t use its Keychain item (\(status))." }
}

/// ClawBar owns this item. Background operations do not request Keychain UI.
struct KeychainTokenStorage: ClaudeTokenStorage {
    let service: String
    static let account = "claude-sign-in"
    private static let interactionLock = NSLock()

    static var current: KeychainTokenStorage {
        KeychainTokenStorage(service: CurrentBuild.isDevelopment ? "com.victorrodrigues.ClawBar.dev"
                                                                 : "com.victorrodrigues.ClawBar")
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: Self.account]
    }

    private func withInteraction<T>(allowed: Bool, _ operation: () throws -> T) throws -> T {
        try Self.interactionLock.withLock {
            guard !allowed else { return try operation() }
            // File-based Keychain interaction is controlled at the process level.
            var previous = DarwinBoolean(true)
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                throw TokenStorageError(status: errSecInteractionNotAllowed)
            }
            defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            return try operation()
        }
    }

    func load() throws -> StoredClaudeSignIn? {
        let data: Data? = try withInteraction(allowed: false) {
            var lookup = query
            lookup[kSecReturnData] = true
            lookup[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(lookup as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw TokenStorageError(status: status) }
            return data
        }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        if let tokens = try? decoder.decode(ClaudeTokens.self, from: data) { return .active(tokens) }
        return try? decoder.decode(StoredClaudeSignIn.self, from: data)
    }

    func save(_ signIn: StoredClaudeSignIn, allowInteraction: Bool) throws {
        let encoder = JSONEncoder()
        // Keep the existing on-disk format for active credentials.
        let data = if let tokens = signIn.tokens { try encoder.encode(tokens) } else { try encoder.encode(signIn) }
        try withInteraction(allowed: allowInteraction) {
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecValueData] = data
                item[kSecAttrLabel] = "ClawBar — Claude sign-in"
                // Polling continues while the screen is locked.
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
                let added = SecItemAdd(item as CFDictionary, nil)
                guard added == errSecSuccess else { throw TokenStorageError(status: added) }
            } else if status != errSecSuccess {
                throw TokenStorageError(status: status)
            }
        }
    }

    func delete() throws {
        try withInteraction(allowed: true) {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw TokenStorageError(status: status) }
        }
    }
}

/// A separate lock per build channel lets the app and its command-line diagnostics
/// share a Keychain item without rotating the same refresh token twice.
private struct ClaudeCredentialLock: Sendable {
    let url: URL

    func acquire() async throws -> Int32 {
        let failure = FetchError(kind: .other, message: "ClawBar couldn’t coordinate its Claude sign-in. Try again.")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw failure
        }
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw failure }
        do {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(35))
            // Wait without blocking the actor. Another process may be awaiting a token response.
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR, clock.now < deadline else { throw failure }
                try await Task.sleep(for: .milliseconds(150))
            }
            try Task.checkCancellation()
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    static func release(_ descriptor: Int32?) {
        if let descriptor { close(descriptor) }
    }
}

enum PKCE {
    static func verifier() -> String { randomURLSafe(byteCount: 32) }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func randomURLSafe(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else {
            return UUID().uuidString + UUID().uuidString
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

actor ClaudeSession {
    enum SavedSignIn: Sendable {
        case active
        case expired
        case missing
    }

    private struct Renewal {
        let tokens: ClaudeTokens
        var replacedAccessToken: String?
    }

    static let signInMessage = "Sign in to Claude to show your usage."
    static let endedMessage = "Your Claude sign-in has ended. Sign in again."
    private static let unexpectedScopeMessage = "Claude returned a sign-in with different permissions. Sign in again."
    /// Refresh shortly before expiry, so a token never lapses mid-request.
    static let refreshMargin: TimeInterval = 120
    static let callbackTimeout: TimeInterval = 300

    static let shared = ClaudeSession(storage: KeychainTokenStorage.current,
                                      lockURL: UsageLog.directory.appending(path: "claude-sign-in.lock"))

    private let storage: ClaudeTokenStorage
    private let credentialLock: ClaudeCredentialLock?
    private let transport: HTTPTransport
    private let openURL: @Sendable (URL) async -> Void
    private let clock: @Sendable () -> Date
    private let callbackTimeout: TimeInterval

    private var cached: ClaudeTokens?
    /// The last observed Keychain value. If a rotation could not be saved, keep using
    /// its in-memory token while Keychain still contains or marks that predecessor as expired.
    private var lastStored: StoredClaudeSignIn?
    private var refreshing: Task<Renewal, Error>?
    private var generation = 0

    init(storage: ClaudeTokenStorage,
         lockURL: URL? = nil,
         transport: @escaping HTTPTransport = ClaudeSession.urlSessionTransport,
         openURL: @escaping @Sendable (URL) async -> Void = { url in
             await MainActor.run { _ = NSWorkspace.shared.open(url) }
         },
         clock: @escaping @Sendable () -> Date = { Date() },
         callbackTimeout: TimeInterval = ClaudeSession.callbackTimeout) {
        self.storage = storage
        self.credentialLock = lockURL.map(ClaudeCredentialLock.init(url:))
        self.transport = transport
        self.openURL = openURL
        self.clock = clock
        self.callbackTimeout = callbackTimeout
    }

    // MARK: Tokens

    /// Checks ClawBar's own Keychain item without opening the browser or renewing tokens.
    func savedSignIn() throws -> SavedSignIn {
        switch try storage.load() {
        case .active: return .active
        case .expired: return .expired
        case nil: return .missing
        }
    }

    /// A usable access token. Refreshes when it is near expiry, or always when forced.
    func accessToken(forceRefresh: Bool = false, replacing rejected: ClaudeTokens? = nil) async throws -> ClaudeTokens {
        try Task.checkCancellation()
        let current = if cached == nil, let stored = lastStored?.tokens {
            // The session is expired in memory, but the expiry write did not reach Keychain.
            try await retryExpiry(of: stored.fingerprint)
        } else {
            try loadTokens()
        }
        guard let current else { throw FetchError(kind: .auth, message: Self.signInMessage) }
        if let rejected, rejected.signInID != current.signInID { throw CancellationError() }
        let force = forceRefresh || rejected != nil
        if !force, current == lastStored?.tokens, accessIsFresh(current) { return current }
        let expectedGeneration = generation
        let renewed = try await refresh(rejected ?? current, force: force)
        try checkGeneration(expectedGeneration)
        guard renewed.signInID == current.signInID else { throw CancellationError() }
        return renewed
    }

    func signOut() async throws {
        let descriptor = try await credentialLock?.acquire()
        defer { ClaudeCredentialLock.release(descriptor) }
        try storage.delete()
        lastStored = nil
        forgetSession()
    }

    func signOut(afterRejectionOf tokens: ClaudeTokens) async throws {
        let descriptor = try await credentialLock?.acquire()
        defer { ClaudeCredentialLock.release(descriptor) }
        try Task.checkCancellation()
        let current = try loadTokens()
        guard current?.fingerprint == tokens.fingerprint else {
            throw CancellationError()
        }
        expireSession()
    }

    private func expireSession() {
        forgetSession()
        // A second process may still hold a rotation that replaced this credential.
        // Keep the fingerprint so that process can recognise the expiry and save its token.
        if let stored = lastStored?.tokens { persist(.expired(fingerprint: stored.fingerprint)) }
    }

    private func retryExpiry(of fingerprint: Data) async throws -> ClaudeTokens? {
        let expectedGeneration = generation
        let descriptor = try await credentialLock?.acquire()
        defer { ClaudeCredentialLock.release(descriptor) }
        try checkGeneration(expectedGeneration)

        let current = try loadTokens()
        guard lastStored?.tokens?.fingerprint == fingerprint else { return current }
        persist(.expired(fingerprint: fingerprint))
        return nil
    }

    private func forgetSession() {
        invalidateRefresh()
        cached = nil
    }

    private func invalidateRefresh() {
        generation += 1
        refreshing?.cancel()
        refreshing = nil
    }

    private func checkGeneration(_ expected: Int) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    private func loadTokens() throws -> ClaudeTokens? {
        do {
            let stored = try storage.load()
            if stored != lastStored {
                let keepCached: Bool
                switch (cached, lastStored?.tokens) {
                case (nil, let rejected?):
                    // A change to expiry dates alone cannot revive the rejected token.
                    keepCached = stored?.tokens?.fingerprint == rejected.fingerprint
                case (let replacement?, let previous?) where stored == .expired(fingerprint: previous.fingerprint):
                    keepCached = replacement.fingerprint != previous.fingerprint
                default:
                    keepCached = false
                }
                if !keepCached { cached = stored?.tokens }
                lastStored = stored
            }
            return cached
        } catch {
            throw FetchError(kind: .other, message: "ClawBar couldn’t read its sign-in from the Keychain. Try again.")
        }
    }

    private func accessIsFresh(_ tokens: ClaudeTokens) -> Bool {
        tokens.accessExpiresAt > clock().addingTimeInterval(Self.refreshMargin)
    }

    private func refresh(_ observed: ClaudeTokens, force: Bool) async throws -> ClaudeTokens {
        // Refresh tokens rotate and the previous one dies on use. Concurrent refreshes would
        // sign each other out, so every caller shares the one in flight.
        let expectedGeneration = generation
        while let refreshing {
            let result = try await refreshing.value
            try checkGeneration(expectedGeneration)
            guard result.tokens.signInID == observed.signInID else { throw CancellationError() }
            // A save retry may return the same token without contacting Claude.
            if !force || result.tokens.accessToken != observed.accessToken ||
                result.replacedAccessToken == observed.accessToken {
                return result.tokens
            }
        }
        let task = Task {
            defer {
                if generation == expectedGeneration { refreshing = nil }
            }
            return try await self.performRefresh(observed, force: force, generation: expectedGeneration)
        }
        refreshing = task
        return try await task.value.tokens
    }

    private func performRefresh(_ observed: ClaudeTokens, force: Bool, generation expected: Int) async throws -> Renewal {
        let descriptor = try await credentialLock?.acquire()
        defer { ClaudeCredentialLock.release(descriptor) }
        try checkGeneration(expected)
        guard let current = try loadTokens(), current.signInID == observed.signInID else { throw CancellationError() }
        if current != lastStored?.tokens { persist(.active(current)) }
        if (!force || current.accessToken != observed.accessToken), accessIsFresh(current) {
            return Renewal(tokens: current)
        }
        if let ends = current.refreshExpiresAt, ends <= clock() {
            expireSession()
            throw FetchError(kind: .expired, message: Self.endedMessage)
        }
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
            "client_id": ClaudeOAuth.clientID,
            "scope": ClaudeOAuth.scope,
        ]
        let (data, response) = try await post(body)
        try checkGeneration(expected)
        // Other 400 and 401 responses do not establish that the token was rejected.
        if [400, 401].contains(response.statusCode), Self.isInvalidGrant(data) {
            expireSession()
            throw FetchError(kind: .expired, message: Self.endedMessage)
        }
        switch response.statusCode {
        case 200:
            let renewed: ClaudeTokens
            do {
                renewed = try tokens(from: data, signInID: current.signInID, previousRefresh: current.refreshToken)
            } catch let error as FetchError where error.kind == .auth {
                // The service may already have invalidated the previous refresh token.
                expireSession()
                throw error
            }
            // Memory first. The old refresh token is already dead, so the new one must
            // survive a failed Keychain write.
            cached = renewed
            persist(.active(renewed))
            return Renewal(tokens: renewed, replacedAccessToken: current.accessToken)
        case 429:
            throw rateLimit(response, message: "Claude is limiting sign-in renewals. Try again later.")
        default:
            throw FetchError(kind: .other, message: "ClawBar couldn’t renew its Claude sign-in. It will try again.")
        }
    }

    private func persist(_ signIn: StoredClaudeSignIn) {
        if (try? storage.save(signIn, allowInteraction: false)) != nil { lastStored = signIn }
    }

    // MARK: Sign-in

    /// Opens Claude's approval page and waits for the browser to return to a one-shot
    /// listener on this Mac's loopback interface.
    func signIn() async throws {
        let expectedGeneration = generation
        try checkGeneration(expectedGeneration)
        let verifier = PKCE.verifier()
        let state = PKCE.randomURLSafe(byteCount: 24)
        let server = LoopbackCallbackServer(expectedState: state)
        let port = try await server.start()
        defer { server.stop() }
        try checkGeneration(expectedGeneration)

        let redirect = "http://localhost:\(port)/callback"
        var components = URLComponents(url: ClaudeOAuth.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: ClaudeOAuth.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "scope", value: ClaudeOAuth.scope),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        await openURL(components.url!)

        let callback = try await server.waitForCallback(timeout: callbackTimeout)
        try checkGeneration(expectedGeneration)
        if let error = callback["error"] {
            let reason = error == "access_denied" ? "The sign-in was declined." : "Claude didn’t complete the sign-in (\(error))."
            throw FetchError(kind: .auth, message: reason)
        }
        guard let code = callback["code"], !code.isEmpty else {
            throw FetchError(kind: .auth, message: "The sign-in response didn’t match this request. Try again.")
        }

        let (data, response) = try await post([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "client_id": ClaudeOAuth.clientID,
            "code_verifier": verifier,
            "state": state,
        ])
        try checkGeneration(expectedGeneration)
        if response.statusCode == 429 {
            throw rateLimit(response, message: "Claude is limiting sign-in attempts. Try again later.")
        }
        guard response.statusCode == 200 else {
            throw FetchError(kind: .auth, message: "Claude didn’t accept the sign-in (\(response.statusCode)). Try again.")
        }
        let signedIn = try tokens(from: data, signInID: UUID(), previousRefresh: nil)
        let descriptor = try await credentialLock?.acquire()
        defer { ClaudeCredentialLock.release(descriptor) }
        try checkGeneration(expectedGeneration)
        do {
            try storage.save(.active(signedIn), allowInteraction: true)
        } catch {
            throw FetchError(kind: .other, message: "ClawBar couldn’t save its sign-in to the Keychain. Try again.")
        }
        invalidateRefresh()
        cached = signedIn
        lastStored = .active(signedIn)
    }

    // MARK: Plumbing

    private func rateLimit(_ response: HTTPURLResponse, message: String) -> FetchError {
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
        return FetchError(kind: .limited, message: message,
                          retryAt: ClaudeCodeUsageClient.retryDate(retryAfter, now: clock()))
    }

    private func post(_ body: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: ClaudeOAuth.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(ClaudeOAuth.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            return try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FetchError(kind: .other, message: "ClawBar couldn’t reach Claude. Try again.")
        }
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Double
        let refresh_token: String?
        let refresh_token_expires_in: Double?
        let scope: String?
    }

    private func tokens(from data: Data, signInID: UUID, previousRefresh: String?) throws -> ClaudeTokens {
        guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !response.access_token.isEmpty, response.expires_in > 0,
              let refresh = response.refresh_token ?? previousRefresh, !refresh.isEmpty else {
            throw FetchError(kind: .other, message: "Claude returned an unreadable sign-in response.")
        }
        // OAuth allows a missing scope when the grant matches the requested scope.
        if let scope = response.scope, Set(scope.split(separator: " ")) != [Substring(ClaudeOAuth.scope)] {
            throw FetchError(kind: .auth, message: Self.unexpectedScopeMessage)
        }
        let now = clock()
        return ClaudeTokens(accessToken: response.access_token,
                            accessExpiresAt: now.addingTimeInterval(response.expires_in),
                            refreshToken: refresh,
                            refreshExpiresAt: response.refresh_token_expires_in.map { now.addingTimeInterval($0) },
                            signInID: signInID)
    }

    private static func isInvalidGrant(_ data: Data) -> Bool {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let error = object?["error"] as? String ?? ((object?["error"] as? [String: Any])?["type"] as? String)
        return error == "invalid_grant"
    }

    static let urlSessionTransport: HTTPTransport = { request in
        let (data, response) = try await tokenSession.data(for: request, delegate: RejectHTTPRedirects())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    private static let tokenSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
}

/// Receives one OAuth redirect on the loopback interface, then stops. It accepts loopback
/// connections only, so nothing else on the network can reach it.
final class LoopbackCallbackServer: @unchecked Sendable {
    private static let maxRequestLineBytes = 16_384
    private static let lineEnding = Data([13, 10])
    private let expectedState: String
    private let queue = DispatchQueue(label: "ClawBar.SignInCallback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var pending: Result<[String: String], Error>?
    private var completed = false
    private var started = false   // touched only on `queue`

    init(expectedState: String) {
        self.expectedState = expectedState
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard !self.started, let port = listener.port?.rawValue else { return }
                    self.started = true
                    continuation.resume(returning: port)
                case .failed(let error):
                    if self.started { self.finish(.failure(error)) } else {
                        self.started = true
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeout: TimeInterval) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let pending {
                    lock.unlock()
                    continuation.resume(with: pending)
                    return
                }
                self.continuation = continuation
                lock.unlock()
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(FetchError(kind: .auth, message: "The sign-in timed out. Try again.")))
                }
            }
        } onCancel: { [weak self] in
            self?.finish(.failure(CancellationError()))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func finish(_ result: Result<[String: String], Error>) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pending = result
            lock.unlock()
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak connection] in
            connection?.cancel()
        }
        readRequestLine(on: connection)
    }

    private func readRequestLine(on connection: NWConnection, buffered: Data = Data()) {
        let remaining = Self.maxRequestLineBytes - buffered.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var request = buffered
            if let data { request.append(data) }
            if let end = request.range(of: Self.lineEnding) {
                self.handleRequestLine(request[..<end.lowerBound], on: connection)
            } else if !isComplete, request.count < Self.maxRequestLineBytes {
                self.readRequestLine(on: connection, buffered: request)
            } else {
                Self.respond(connection, status: "400 Bad Request", body: "Incomplete request")
            }
        }
    }

    private func handleRequestLine(_ line: Data, on connection: NWConnection) {
        let parts = String(data: line, encoding: .utf8)?.split(separator: " ") ?? []
        guard parts.count == 3, parts[0] == "GET",
              let components = URLComponents(string: "http://localhost" + parts[1]),
              components.path == "/callback" else {
            Self.respond(connection, status: "404 Not Found", body: "Not found")
            return
        }
        var parameters: [String: String] = [:]
        for item in components.queryItems ?? [] { parameters[item.name] = item.value ?? "" }
        let approved = parameters["code"]?.isEmpty == false && parameters["error"] == nil
        let denied = parameters["error"]?.isEmpty == false && parameters["code"] == nil
        guard parameters["state"] == expectedState, approved || denied else {
            Self.respond(connection, status: "400 Bad Request", body: "This callback did not match the current ClawBar sign-in.")
            return
        }
        Self.respond(connection, status: "200 OK", body: Self.page(approved: approved))
        finish(.success(parameters))
    }

    private static func respond(_ connection: NWConnection, status: String, body: String) {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func page(approved: Bool) -> String {
        let (title, detail) = approved
            ? ("Return to ClawBar", "You can close this tab. ClawBar will show whether sign-in succeeded.")
            : ("ClawBar wasn’t signed in", "Return to ClawBar to try again.")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
        <style>body{font:15px -apple-system,sans-serif;display:grid;place-items:center;height:90vh;margin:0;
        color:#222;background:#fafafa}@media(prefers-color-scheme:dark){body{color:#eee;background:#1e1e1e}}
        h1{font-size:20px;margin:0 0 6px}</style></head>
        <body><div><h1>\(title)</h1><div>\(detail)</div></div></body></html>
        """
    }
}
