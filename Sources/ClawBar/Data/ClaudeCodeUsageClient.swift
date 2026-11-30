import CryptoKit
import Darwin
import Foundation
import os
import Security

struct FetchError: LocalizedError {
    enum Kind { case auth, expired, chooseProfile, limited, other }
    let kind: Kind
    let message: String
    var retryAt: Date? = nil
    var credential: ClaudeCodeUsageClient.CredentialIdentity? = nil
    var errorDescription: String? { message }
}

struct LimitResetOffer: Decodable {
    let remaining: Int
    let startsAt: Date?
    let expiresAt: Date?
    let paused: Bool

    init(remaining: Int, startsAt: Date?, expiresAt: Date?, paused: Bool = false) {
        self.remaining = remaining
        self.startsAt = startsAt
        self.expiresAt = expiresAt
        self.paused = paused
    }

    private enum CodingKeys: String, CodingKey {
        case remaining = "resets_left", startsAt = "starts_at", expiresAt = "ends_at", paused
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        remaining = try fields.decode(Int.self, forKey: .remaining)
        startsAt = try fields.decodeIfPresent(Date.self, forKey: .startsAt)
        expiresAt = try fields.decodeIfPresent(Date.self, forKey: .expiresAt)
        paused = try fields.decode(Bool.self, forKey: .paused)
    }

    func isAvailable(at date: Date) -> Bool {
        remaining > 0 && !paused && (startsAt.map { $0 <= date } ?? true) && (expiresAt.map { date < $0 } ?? true)
    }
}

enum ClaudeCodeUsageClient {
    static let keychainService = "Claude Code-credentials"

    enum Profile: Equatable {
        case standard
        case directory(String)

        var service: String {
            guard case .directory(let path) = self else { return keychainService }
            let normalized = path.precomposedStringWithCanonicalMapping
            let suffix = SHA256.hash(data: Data(normalized.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            return "\(keychainService)-\(suffix)"
        }

        static func configured(in environment: [String: String]) -> Profile? {
            if let override = environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
                return override.isEmpty ? .standard : .directory(override)
            }
            guard let directory = environment["CLAUDE_CONFIG_DIR"], !directory.isEmpty else { return nil }
            return .directory(directory)
        }
    }

    struct Account: Decodable, Equatable {
        struct Identity: Decodable, Equatable { let uuid: UUID }
        let account: Identity
        let organization: Identity

        var storageKey: String {
            let identity = "\(account.uuid.uuidString)/\(organization.uuid.uuidString)"
            return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct CredentialIdentity: Equatable {
        let service: String
        let digest: SHA256.Digest

        init(service: String, accessToken: String) {
            self.service = service
            digest = SHA256.hash(data: Data(accessToken.utf8))
        }
    }

    struct Reading {
        let snapshot: Snapshot
        let resetOffers: [LimitResetOffer]?
        let account: Account?
        let credential: CredentialIdentity?
        let unavailableUsage: Set<UsageMeter>

        init(snapshot: Snapshot, resetOffers: [LimitResetOffer]?, account: Account?,
             credential: CredentialIdentity? = nil, unavailableUsage: Set<UsageMeter> = []) {
            self.snapshot = snapshot
            self.resetOffers = resetOffers
            self.account = account
            self.credential = credential
            self.unavailableUsage = unavailableUsage
        }
    }

    struct KeychainAccessError: LocalizedError {
        var errorDescription: String? { "Keychain access wasn’t available." }
    }

    private static let credentialQueue = DispatchQueue(label: "ClawBar.ClaudeCodeCredential")
    private static let cliVersionQueue = DispatchQueue(label: "ClawBar.ClaudeCodeVersion", qos: .utility)
    private static let versions = CLIVersions()
    private static let accounts = AccountCache()

    actor CLIVersions {
        private var cached: String?
        private var inFlight: Task<String?, Never>?
        private let probe: @Sendable () async -> String?

        init(probe: @escaping @Sendable () async -> String? = {
            guard let path = ClaudeCode.installedPath else { return nil }
            return await probeCLIVersion(at: path)
        }) {
            self.probe = probe
        }

        func resolve(recheck: Bool) async -> String? {
            if let inFlight { return await inFlight.value }
            if !recheck, let cached { return cached }
            let task = Task { await probe() }
            inFlight = task
            let version = await task.value
            cached = version
            inFlight = nil
            return version
        }
    }

    private actor AccountCache {
        private var cached: (digest: SHA256.Digest, account: Account?, retryAt: Date)?

        func resolve(using request: URLRequest, digest: SHA256.Digest) async -> Account? {
            if let cached, cached.digest == digest, Date() < cached.retryAt { return cached.account }
            let account = await fetchAccount(using: request)
            cached = (digest, account, account == nil ? Date().addingTimeInterval(300) : .distantFuture)
            return account
        }
    }

    private struct Credential: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double
            let scopes: [String]
        }
        let claudeAiOauth: OAuth
    }

    private struct Response: Decodable {
        struct Window: Decodable {
            let utilization: Double
            let resets_at: Date

            func isValid(at now: Date) -> Bool {
                (0...100).contains(utilization) && resets_at < now.addingTimeInterval(366 * 86_400)
            }

            func usage(at now: Date) -> UsageWindow? {
                guard isValid(at: now), resets_at > now else { return nil }
                return UsageWindow(utilization: utilization / 100, resetsAt: resets_at,
                                   status: utilization < 100 ? "allowed" : "rejected")
            }
        }

        struct Inventory: Decodable {
            let offers: [LimitResetOffer]?

            private enum CodingKeys: String, CodingKey {
                case eligible, grants
                case ineligibleReason = "ineligible_reason"
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                let eligible = try fields.decode(Bool.self, forKey: .eligible)
                let reason = try fields.decodeIfPresent(String.self, forKey: .ineligibleReason)
                if reason == "unavailable" {
                    offers = nil
                    return
                }
                if !eligible {
                    offers = []
                    return
                }
                guard let grants = try fields.decodeIfPresent([LimitResetOffer].self, forKey: .grants),
                      grants.count <= 200,
                      grants.allSatisfy({ grant in
                          guard (0...100).contains(grant.remaining) else { return false }
                          if let starts = grant.startsAt, let expires = grant.expiresAt { return expires > starts }
                          return true
                      }) else {
                    offers = nil
                    return
                }
                offers = grants
            }
        }

        struct ExtraUsage: Decodable {
            let is_enabled: Bool
            let utilization: Double?
            let resets_at: Date?

            var credits: UsageCredits? {
                guard is_enabled, let utilization, (0...100).contains(utilization) else { return nil }
                return UsageCredits(utilization: utilization / 100, resetsAt: resets_at)
            }
        }

        let session: Window?
        let weekly: Window?
        let sessionInactive: Bool
        let weeklyInactive: Bool
        let resetOffers: [LimitResetOffer]?
        let credits: UsageCredits?

        enum CodingKeys: String, CodingKey {
            case session = "five_hour", weekly = "seven_day", inventory = "cedar_ember", extraUsage = "extra_usage"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            session = try? fields.decode(Window.self, forKey: .session)
            weekly = try? fields.decode(Window.self, forKey: .weekly)
            sessionInactive = (try? fields.decodeNil(forKey: .session)) == true
            weeklyInactive = (try? fields.decodeNil(forKey: .weekly)) == true
            resetOffers = (try? fields.decode(Inventory.self, forKey: .inventory))?.offers
            credits = (try? fields.decode(ExtraUsage.self, forKey: .extraUsage))?.credits
        }
    }

    private final class DirectRequest: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static func fetch(allowInteraction: Bool = false, service: String? = nil) async throws -> Reading {
        guard let version = await versions.resolve(recheck: allowInteraction) else {
            let message = ClaudeCode.installedPath == nil
                ? "Install the Claude Code CLI, then run claude in Terminal and finish signing in before connecting."
                : "ClawBar couldn’t check the Claude Code version. Try connecting again."
            throw FetchError(kind: .auth, message: message)
        }
        try Task.checkCancellation()
        let entry: (oauth: Credential.OAuth, identity: CredentialIdentity)
        do {
            entry = try await loadCredential(allowInteraction: allowInteraction, service: service)
        } catch is KeychainAccessError where !allowInteraction {
            // Give a concurrent Keychain update a chance to finish before changing the UI.
            try await Task.sleep(for: .milliseconds(700))
            entry = try await loadCredential(allowInteraction: false, service: service)
        }
        try Task.checkCancellation()

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!)
        request.setValue("Bearer \(entry.oauth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        // The verified response includes grants for the installed Claude Code version.
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request, delegate: DirectRequest())
        } catch {
            throw FetchError(kind: .other, message: "ClawBar couldn’t reach Anthropic. Try again.", credential: entry.identity)
        }
        guard let http = response as? HTTPURLResponse else { throw unavailable(credential: entry.identity) }
        let reading = try decode(data, statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                 credential: entry.identity)
        let account = await accounts.resolve(using: request, digest: entry.identity.digest)
        return Reading(snapshot: reading.snapshot, resetOffers: reading.resetOffers, account: account,
                       credential: entry.identity, unavailableUsage: reading.unavailableUsage)
    }

    static func decode(_ data: Data, statusCode: Int = 200, retryAfter: String? = nil,
                       now: Date = Date(), credential: CredentialIdentity? = nil) throws -> Reading {
        let retryAt = retryDate(retryAfter, now: now)
        switch statusCode {
        case 200: break
        case 401: throw FetchError(kind: .expired, message: renewalMessage, retryAt: retryAt, credential: credential)
        case 403:
            throw FetchError(kind: .auth, message: "Claude denied usage access for this sign-in.", retryAt: retryAt,
                             credential: credential)
        case 429:
            throw FetchError(kind: .limited, message: "Claude is limiting refreshes. Try again later.",
                             retryAt: retryAt, credential: credential)
        default: throw unavailable(credential: credential, retryAt: retryAt)
        }
        let decoder = JSONDecoder()
        let regular = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        decoder.dateDecodingStrategy = .custom { input in
            let field = try input.singleValueContainer()
            let value = try field.decode(String.self)
            guard let date = precise.date(from: value) ?? regular.date(from: value) else {
                throw DecodingError.dataCorruptedError(in: field, debugDescription: "Invalid grant date")
            }
            return date
        }
        guard let response = try? decoder.decode(Response.self, from: data) else { throw unavailable(credential: credential) }
        let session = response.session?.usage(at: now)
        let weekly = response.weekly?.usage(at: now)
        let sessionKnown = response.sessionInactive || response.session?.isValid(at: now) == true
        let weeklyKnown = response.weeklyInactive || response.weekly?.isValid(at: now) == true
        guard sessionKnown || weeklyKnown || response.resetOffers != nil || response.credits != nil
        else { throw unavailable(credential: credential) }
        var unavailableUsage: Set<UsageMeter> = []
        if !sessionKnown { unavailableUsage.insert(.session) }
        if !weeklyKnown { unavailableUsage.insert(.weekly) }
        let snapshot = Snapshot(session: session, weekly: weekly, credits: response.credits, fetchedAt: now)
        return Reading(snapshot: snapshot, resetOffers: response.resetOffers, account: nil,
                       credential: credential, unavailableUsage: unavailableUsage)
    }

    static func retryDate(_ value: String?, now: Date) -> Date? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite, (0...31_536_000).contains(seconds) {
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value).flatMap { $0 > now ? $0 : nil }
    }

    private static func fetchAccount(using usageRequest: URLRequest) async -> Account? {
        var request = usageRequest
        request.url = URL(string: "https://api.anthropic.com/api/oauth/profile")!
        request.timeoutInterval = 4
        guard let (data, response) = try? await session.data(for: request, delegate: DirectRequest()),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }

    private static func unavailable(credential: CredentialIdentity? = nil, retryAt: Date? = nil) -> FetchError {
        FetchError(kind: .other, message: "Claude didn’t return a usable reading.", retryAt: retryAt, credential: credential)
    }

    private static let renewalMessage = "Open Claude Code with this profile to renew your sign-in, then try again."

    private static func loadCredential(allowInteraction: Bool, service: String?) async throws -> (oauth: Credential.OAuth, identity: CredentialIdentity) {
        // Dispatch work does not inherit the calling Swift task’s cancellation state.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                credentialQueue.async {
                    continuation.resume(with: Result {
                        try readCredential(allowInteraction: allowInteraction, service: service) {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func selectCredentialService(from services: [String], requested: String?) throws -> String {
        let matches = services.filter { service in
            if let requested, requested != service { return false }
            return service == keychainService || service.range(of: #"^Claude Code-credentials-[0-9a-f]{8}$"#,
                                                                options: .regularExpression) != nil
        }
        guard !matches.isEmpty else {
            throw FetchError(kind: .chooseProfile, message: "No sign-in was found for this Claude Code profile. Run claude in Terminal to sign in, or choose the profile folder you use.")
        }
        guard matches.count == 1 else {
            let message = Set(matches).count == 1
                ? "More than one Keychain item matches this profile. ClawBar couldn’t identify the active item."
                : "Multiple Claude Code sign-ins were found. Choose the profile you want ClawBar to use."
            throw FetchError(kind: .chooseProfile, message: message)
        }
        return matches[0]
    }

    private static func readCredential(allowInteraction: Bool, service: String?, checkCancellation: () throws -> Void)
        throws -> (Credential.OAuth, CredentialIdentity) {
        try checkCancellation()
        let environment = ProcessInfo.processInfo.environment
        let username = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        let account = username.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil
            ? username : "claude-code-user"
        let requested = service ?? Profile.configured(in: environment)?.service
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if let requested { query[kSecAttrService as String] = requested }
        // Discovery reads item attributes with prompts disabled. Only the selected item’s
        // secret is requested, and that read is interactive only after Connect.
        query[kSecReturnAttributes as String] = true
        let (searchStatus, items) = copyCredential(query as CFDictionary, allowInteraction: false)
        if isAccessError(searchStatus) { throw KeychainAccessError() }
        guard searchStatus == errSecSuccess || searchStatus == errSecItemNotFound else { throw unavailable() }
        let attributes = (items as? [[String: Any]]) ?? (items as? [String: Any]).map { [$0] } ?? []
        let selected = try selectCredentialService(from: attributes.compactMap { $0[kSecAttrService as String] as? String },
                                                   requested: requested)
        query.removeValue(forKey: kSecReturnAttributes as String)
        query[kSecAttrService as String] = selected
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        try checkCancellation()
        let (status, item) = copyCredential(query as CFDictionary, allowInteraction: allowInteraction)
        if status == errSecItemNotFound {
            throw FetchError(kind: .auth, message: "Run claude in Terminal and finish signing in before connecting.")
        }
        if isAccessError(status) {
            throw KeychainAccessError()
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw FetchError(kind: .auth, message: "Connect again and choose Always Allow if macOS asks for Keychain access.")
        }
        guard let oauth = (try? JSONDecoder().decode(Credential.self, from: data))?.claudeAiOauth,
              oauth.scopes.contains("user:profile"), !oauth.accessToken.isEmpty else {
            throw FetchError(kind: .auth, message: "Claude Code’s sign-in doesn’t include usage access.")
        }
        let identity = CredentialIdentity(service: selected, accessToken: oauth.accessToken)
        guard oauth.expiresAt > Date().timeIntervalSince1970 * 1000 else {
            throw FetchError(kind: .expired, message: renewalMessage, credential: identity)
        }
        return (oauth, identity)
    }

    private static func isAccessError(_ status: OSStatus) -> Bool {
        status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecUserCanceled
    }

    private static func copyCredential(_ query: CFDictionary, allowInteraction: Bool) -> (OSStatus, CFTypeRef?) {
        // The legacy file-based Keychain ignores per-query authentication contexts.
        // Only the setup button enables interaction. The serial queue scopes this flag to the read.
        var previous = DarwinBoolean(true)
        if !allowInteraction {
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                return (errSecInteractionNotAllowed, nil)
            }
        }
        defer {
            if !allowInteraction { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)
        return (status, result)
    }

    static func probeCLIVersion(at path: String, timeout: TimeInterval = 5) async -> String? {
        await withCheckedContinuation { continuation in
            cliVersionQueue.async {
                continuation.resume(returning: runVersionProbe(at: path, timeout: timeout))
            }
        }
    }

    private static func runVersionProbe(at path: String, timeout: TimeInterval) -> String? {
        let process = Process()
        let output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        // A child of the version process may inherit stdout and keep it open after the CLI exits.
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return nil }
        guard (try? process.run()) != nil else { return nil }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }

        var bytes = [UInt8](repeating: 0, count: 256)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count > 0, let text = String(bytes: bytes.prefix(count), encoding: .utf8),
              let match = text.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+\b"#, options: .regularExpression)
        else { return nil }
        return String(text[match])
    }
}
