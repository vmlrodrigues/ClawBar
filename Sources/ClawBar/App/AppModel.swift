import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var state: LoadState = .loading
    @Published private(set) var isRefreshing = false
    @Published private(set) var retryAt: Date?
    private var failures = 0
    private var generation = 0

    /// Fired whenever anything the status item renders may have changed.
    var onChange: (() -> Void)?

    let notifier = Notifier()
    private let log = UsageLog()
    private let projectionHistory = ProjectionHistory()

    /// Where the weekly window is heading, or nil while there is too little history.
    var weeklyProjection: Projection? {
        guard state == .ok, let weekly = snapshot?.weekly else { return nil }
        return projectionHistory.projection(for: weekly, kind: .weekly)
    }

    /// Where the session window is heading — nil unless it is heading somewhere worth
    /// mentioning. See ProjectionHistory.sessionDisplayThreshold.
    var sessionProjection: Projection? {
        guard state == .ok, let session = snapshot?.session else { return nil }
        return projectionHistory.projection(for: session, kind: .session)
    }

    var hasToken: Bool { TokenStore.read() != nil }

    /// Drives the polling floor near a limit.
    var worstPercent: Int {
        [snapshot?.session, snapshot?.weekly].compactMap { $0 }
            .filter { $0.resetsAt > Date() }.map(\.percent).max() ?? 0
    }

    func refresh() async {
        guard !isRefreshing else { return }
        guard retryAt.map({ $0 <= Date() }) ?? true else { return }
        guard hasToken else {
            snapshot = nil
            state = .noToken
            onChange?()
            return
        }

        isRefreshing = true
        let requestGeneration = generation
        onChange?()
        defer {
            if generation == requestGeneration {
                isRefreshing = false
                onChange?()
            }
        }

        do {
            let fresh = try await AnthropicUsageClient.fetch()
            guard generation == requestGeneration else { return }
            failures = 0
            retryAt = nil
            snapshot = fresh
            state = .ok
            // Recorded unconditionally: the projection must not depend on the usage log,
            // which is an optional diagnostic.
            projectionHistory.record(fresh)
            if Preferences.shared.writeUsageLog { log?.record(fresh) }
            notifier.evaluate(fresh)
        } catch let error as FetchError {
            guard generation == requestGeneration else { return }
            if let fresh = error.snapshot {
                snapshot = fresh
                projectionHistory.record(fresh)
                if Preferences.shared.writeUsageLog { log?.record(fresh) }
                notifier.evaluate(fresh)
            }
            backOff(until: error.retryAt)
            switch error.kind {
            case .noToken:
                state = .noToken
            case .auth:
                state = .needsAuth
            case .limited:
                state = snapshot == nil ? .failed(error.message) : .limited
            case .other:
                state = snapshot == nil ? .failed(error.message) : .stale(error.message)
            }
        } catch {
            guard generation == requestGeneration else { return }
            backOff(until: nil)
            state = snapshot == nil
                ? .failed(error.localizedDescription)
                : .stale(error.localizedDescription)
        }
    }

    private func backOff(until serverDate: Date?) {
        failures = min(failures + 1, 6)
        let delay = min(1800, 60 * pow(2, Double(failures - 1)))
        retryAt = max(serverDate ?? .distantPast, Date().addingTimeInterval(delay))
    }

    func disconnect() {
        guard TokenStore.delete() else {
            state = .failed("Could not remove the token from Keychain. Try again after unlocking your Mac.")
            onChange?()
            return
        }
        clearConnectionState()
        state = .noToken
        onChange?()
    }

    private func clearConnectionState() {
        generation += 1 // An old in-flight response cannot restore a removed/replaced account.
        isRefreshing = false
        snapshot = nil
        retryAt = nil
        failures = 0
        projectionHistory.clear()
        notifier.reset()
    }

    /// Called after onboarding stores a token, to leave the error state immediately.
    func tokenChanged() async {
        clearConnectionState()
        state = .loading
        onChange?()
        await refresh()
    }
}
