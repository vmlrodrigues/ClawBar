import Foundation

struct FetchError: LocalizedError {
    enum Kind { case noToken, auth, limited, other }
    let kind: Kind
    let message: String
    var retryAt: Date? = nil
    var snapshot: Snapshot? = nil
    var errorDescription: String? { message }
}

/// The one network call. A minimal inference request whose *response headers* are the
/// payload; the message body is discarded.
///
/// This request has returned subscription headers in observed responses. They are
/// undocumented, so validate their presence and values on every response.
enum AnthropicUsageClient {

    /// Verified with a subscription token; availability is not a permanent guarantee.
    static let pollModel = "claude-haiku-4-5-20251001"

    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    private static let requestBody = Data(
        #"{"model":"\#(pollModel)","max_tokens":1,"messages":[{"role":"user","content":"."}]}"#.utf8
    )

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 1
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 20
        c.waitsForConnectivity = false
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: c)
    }()

    static func fetch() async throws -> Snapshot {
        guard let token = TokenStore.read() else {
            throw FetchError(kind: .noToken, message: "No token configured")
        }
        return try await request(token: token)
    }

    private static func request(token: String) async throws -> Snapshot {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        // Bearer only — x-api-key with the same token returns 401.
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        // `anthropic-beta: oauth-2025-04-20` is deliberately omitted — verified
        // unnecessary, and leaving it out drops one undocumented dependency.
        req.httpBody = requestBody

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw FetchError(kind: .other, message: "Malformed response")
        }

        return try decode(http)
    }

    static func retryDate(_ value: String?, now: Date) -> Date? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0, seconds <= 31_536_000 {
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value).flatMap { $0 > now ? $0 : nil }
    }

    static func decode(_ http: HTTPURLResponse, now: Date = Date()) throws -> Snapshot {
        let retry = retryDate(http.value(forHTTPHeaderField: "Retry-After"), now: now)
        switch http.statusCode {
        case 200:
            break
        case 401, 403:
            throw FetchError(kind: .auth, message: "Access rejected — reconnect your Claude token.")
        case 429:
            break // Inspect any usage headers before reporting the limit.
        default:
            throw FetchError(kind: .other, message: "Usage unavailable (HTTP \(http.statusCode)).", retryAt: retry)
        }

        func window(_ key: String) -> UsageWindow? {
            let base = "anthropic-ratelimit-unified-\(key)"
            guard let u = http.value(forHTTPHeaderField: "\(base)-utilization").flatMap(Double.init),
                  u.isFinite, (0...1).contains(u),
                  let r = http.value(forHTTPHeaderField: "\(base)-reset").flatMap(Double.init),
                  r.isFinite, r > now.timeIntervalSince1970,
                  r < now.addingTimeInterval(366 * 86_400).timeIntervalSince1970
            else { return nil }   // absent stays nil — never coerced to zero
            return UsageWindow(utilization: u,
                               resetsAt: Date(timeIntervalSince1970: r),
                               status: http.value(forHTTPHeaderField: "\(base)-status") ?? "unknown")
        }

        let reading = Snapshot(
            session: window("5h"),
            weekly: window("7d"),
            overage: window("overage"),
            representative: http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-representative-claim") ?? "",
            fallbackPercentage: http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-fallback-percentage").flatMap(Double.init).flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil },
            fetchedAt: now
        )
        // A plan may have only one window. A valid meter can stand on its own;
        // an empty or malformed response cannot replace the last observation.
        let valid = reading.session != nil || reading.weekly != nil
        if http.statusCode == 429 {
            throw FetchError(kind: .limited, message: "Rate limited", retryAt: retry,
                             snapshot: valid ? reading : nil)
        }
        guard valid else {
            throw FetchError(kind: .other, message: "Usage unavailable — missing or invalid usage headers.", retryAt: retry)
        }
        return reading
    }

    /// Used by onboarding to check a pasted token before storing it.
    static func validate(token: String) async -> Result<Void, FetchError> {
        do {
            _ = try await request(token: token)
            return .success(())
        } catch let error as FetchError {
            if error.kind == .limited, error.snapshot != nil { return .success(()) }
            return .failure(error)
        } catch {
            return .failure(FetchError(kind: .other, message: error.localizedDescription))
        }
    }
}
