import Foundation
import Security

struct LimitResetOffer: Decodable {
    let remaining: Int
    let startsAt: Date
    let expiresAt: Date?
    let paused: Bool

    init(remaining: Int, startsAt: Date, expiresAt: Date?, paused: Bool = false) {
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
        startsAt = try fields.decode(Date.self, forKey: .startsAt)
        expiresAt = try fields.decode(Date?.self, forKey: .expiresAt)
        paused = try fields.decode(Bool.self, forKey: .paused)
    }

    func isAvailable(at date: Date) -> Bool {
        remaining > 0 && !paused && startsAt <= date && (expiresAt.map { date < $0 } ?? true)
    }
}

enum LimitResetClient {
    struct Failure: LocalizedError {
        let message: String
        var retryAt: Date? = nil
        var errorDescription: String? { message }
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
        struct Inventory: Decodable {
            let eligible: Bool
            let grants: [LimitResetOffer]?
        }
        let cedar_ember: Inventory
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

    static func fetch() async throws -> [LimitResetOffer] {
        guard CurrentBuild.isDevelopment else { throw unavailable }
        let credential = try readCredential()
        try Task.checkCancellation()
        guard let version = installedCLIVersion() else {
            throw Failure(message: "ClawBar couldn’t read the installed Claude Code version.")
        }
        try Task.checkCancellation()

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!)
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        // The verified response includes grants for the installed Claude Code version.
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request, delegate: DirectRequest())
        guard let http = response as? HTTPURLResponse else { throw unavailable }
        switch http.statusCode {
        case 200: return try decode(data)
        case 401: throw Failure(message: "Claude Code’s sign-in expired. Open Claude Code to refresh it.")
        case 403: throw Failure(message: "Claude wouldn’t share reset offers with this connection.")
        case 429:
            throw Failure(message: "Claude is limiting reset checks. Try again later.",
                          retryAt: AnthropicUsageClient.retryDate(http.value(forHTTPHeaderField: "Retry-After"),
                                                                 now: Date()) ?? Date().addingTimeInterval(60))
        default: throw unavailable
        }
    }

    static func decode(_ data: Data) throws -> [LimitResetOffer] {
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
        guard let response = try? decoder.decode(Response.self, from: data),
              response.cedar_ember.eligible,
              let grants = response.cedar_ember.grants, grants.count <= 200,
              grants.allSatisfy({ grant in
                  (0...100).contains(grant.remaining) &&
                      (grant.expiresAt.map { $0 > grant.startsAt } ?? true)
              })
        else { throw unavailable }
        return grants
    }

    private static var unavailable: Failure {
        Failure(message: "Claude didn’t return reset offers. Check Claude Usage.")
    }

    private static func readCredential() throws -> Credential.OAuth {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw Failure(message: "Sign in to Claude Code on this Mac to check reset offers.")
        }
        guard status == errSecSuccess else {
            throw Failure(message: "Keychain access is needed. Use Check Now in Settings.")
        }
        guard let data = result as? Data, let credential = try? JSONDecoder().decode(Credential.self, from: data),
              credential.claudeAiOauth.scopes.contains("user:profile"),
              !credential.claudeAiOauth.accessToken.isEmpty else {
            throw Failure(message: "Claude Code’s sign-in doesn’t include profile access.")
        }
        let oauth = credential.claudeAiOauth
        guard oauth.expiresAt > Date().timeIntervalSince1970 * 1000 else {
            throw Failure(message: "Claude Code’s sign-in expired. Open Claude Code to refresh it.")
        }
        return oauth
    }

    private static func installedCLIVersion() -> String? {
        guard let path = ClaudeCode.installedPath else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: bytes, encoding: .utf8),
              let match = text.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+\b"#, options: .regularExpression)
        else { return nil }
        return String(text[match])
    }
}
