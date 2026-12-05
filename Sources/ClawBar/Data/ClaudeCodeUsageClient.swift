import CryptoKit
import Darwin
import Foundation

struct FetchError: LocalizedError {
    enum Kind { case auth, expired, limited, other }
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

    private struct Response: Decodable {
        struct Window: Decodable {
            let utilization: Double
            let resetsAt: Date?

            private enum CodingKeys: String, CodingKey {
                case utilization
                case resetsAt = "resets_at"
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                utilization = try fields.decode(Double.self, forKey: .utilization)
                // An explicit null can mean the session hasn't started. A missing or
                // malformed reset field is still an incomplete reading.
                resetsAt = try fields.decodeNil(forKey: .resetsAt) ? nil : fields.decode(Date.self, forKey: .resetsAt)
            }

            var isInactive: Bool { utilization == 0 && resetsAt == nil }

            func isValid(at now: Date) -> Bool {
                guard let resetsAt else { return false }
                return (0...100).contains(utilization) && resetsAt < now.addingTimeInterval(366 * 86_400)
            }

            func usage(at now: Date) -> UsageWindow? {
                guard let resetsAt, resetsAt > now, isValid(at: now) else { return nil }
                return UsageWindow(utilization: utilization / 100, resetsAt: resetsAt,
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
                // "surface" is observed when the client is not claude-cli. It says the
                // offers were withheld from this caller, not that the account has none.
                if reason == "unavailable" || reason == "surface" {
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
            sessionInactive = (try? fields.decodeNil(forKey: .session)) == true || session?.isInactive == true
            weeklyInactive = (try? fields.decodeNil(forKey: .weekly)) == true
            resetOffers = (try? fields.decode(Inventory.self, forKey: .inventory))?.offers
            credits = (try? fields.decode(ExtraUsage.self, forKey: .extraUsage))?.credits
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

    /// Uses an existing sign-in. Only setup opens the browser.
    static func fetch(recheckCLIVersion: Bool = false, session: ClaudeSession = .shared) async throws -> Reading {
        try Task.checkCancellation()
        // Reset offers are only returned to claude-cli. The CLI is optional: without it the
        // usage windows still load and the offers row reports itself unavailable.
        let version = await versions.resolve(recheck: recheckCLIVersion)
        var tokens = try await session.accessToken()
        var (data, http) = try await requestUsage(token: tokens.accessToken, cliVersion: version)
        if http.statusCode == 401 {
            // Revoked or expired early. One forced refresh, then give up.
            tokens = try await session.accessToken(replacing: tokens)
            (data, http) = try await requestUsage(token: tokens.accessToken, cliVersion: version)
            if http.statusCode == 401 {
                try await session.signOut(afterRejectionOf: tokens)
                throw FetchError(kind: .expired, message: ClaudeSession.endedMessage, credential: identity(of: tokens))
            }
        }
        let credential = identity(of: tokens)
        let reading = try decode(data, statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                 credential: credential)
        let account = await accounts.resolve(using: usageRequest(token: tokens.accessToken, cliVersion: version),
                                             digest: credential.digest)
        return Reading(snapshot: reading.snapshot, resetOffers: reading.resetOffers, account: account,
                       credential: credential, unavailableUsage: reading.unavailableUsage)
    }

    /// Stable for one sign-in across its refreshes, so cached readings survive renewal.
    static func identity(of tokens: ClaudeTokens) -> CredentialIdentity {
        CredentialIdentity(service: KeychainTokenStorage.account, accessToken: tokens.signInID.uuidString)
    }

    private static func usageRequest(token: String, cliVersion: String?) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue(cliVersion.map { "claude-cli/\($0) (external, cli)" } ?? ClaudeOAuth.userAgent,
                         forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func requestUsage(token: String, cliVersion: String?) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: usageRequest(token: token, cliVersion: cliVersion),
                                                          delegate: RejectHTTPRedirects())
            guard let http = response as? HTTPURLResponse else { throw unavailable() }
            return (data, http)
        } catch let error as FetchError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FetchError(kind: .other, message: "ClawBar couldn’t reach Anthropic. Try again.")
        }
    }

    static func decode(_ data: Data, statusCode: Int = 200, retryAfter: String? = nil,
                       now: Date = Date(), credential: CredentialIdentity? = nil) throws -> Reading {
        let retryAt = retryDate(retryAfter, now: now)
        switch statusCode {
        case 200: break
        case 401: throw FetchError(kind: .expired, message: ClaudeSession.endedMessage, retryAt: retryAt, credential: credential)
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
        let snapshot = Snapshot(session: session, weekly: weekly, credits: response.credits,
                                fetchedAt: now, sessionNotStarted: response.sessionInactive)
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
        guard let (data, response) = try? await session.data(for: request, delegate: RejectHTTPRedirects()),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }

    private static func unavailable(credential: CredentialIdentity? = nil, retryAt: Date? = nil) -> FetchError {
        FetchError(kind: .other, message: "Claude didn’t return a usable reading.", retryAt: retryAt, credential: credential)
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

final class RejectHTTPRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
