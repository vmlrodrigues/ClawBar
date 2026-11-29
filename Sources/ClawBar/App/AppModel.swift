import Foundation

@MainActor
final class AppModel: ObservableObject {
    private struct Reading {
        var snapshot: Snapshot?
        var state: LoadState = .loading
        var weeklyProjection: Projection?
        var sessionProjection: Projection?
    }

    @Published private var reading = Reading()
    var snapshot: Snapshot? { reading.snapshot }
    var state: LoadState { reading.state }
    @Published private(set) var isRefreshing = false
    @Published private(set) var retryAt: Date?
    private var failures = 0
    private var generation = 0
    private var wakeRefreshPending = false
    private var previewHasToken: Bool?

    /// Fired whenever anything the status item renders may have changed.
    var onChange: (() -> Void)?

    let notifier = Notifier()
    private let log = UsageLog()
    private let projectionHistory = ProjectionHistory()

    /// Where the weekly window is heading, or nil while there is too little history.
    var weeklyProjection: Projection? {
        guard let window = snapshot?.weekly, window.resetsAt > Date(), readingIsFresh else { return nil }
        return reading.weeklyProjection
    }

    /// Where the session window is heading — nil unless it is heading somewhere worth
    /// mentioning. See ProjectionHistory.sessionDisplayThreshold.
    var sessionProjection: Projection? {
        guard let window = snapshot?.session, window.resetsAt > Date(), readingIsFresh else { return nil }
        return reading.sessionProjection
    }

    private var readingIsFresh: Bool {
        guard state == .ok, let snapshot else { return false }
        return Date().timeIntervalSince(snapshot.fetchedAt) <= ProjectionHistory.freshnessInterval
    }

    var hasToken: Bool { previewHasToken ?? (TokenStore.read() != nil) }

    static func preview(snapshot: Snapshot?, state: LoadState, weeklyProjection: Projection? = nil) -> AppModel {
        let model = AppModel()
        model.previewHasToken = state != .noToken
        model.reading = Reading(snapshot: snapshot, state: state, weeklyProjection: weeklyProjection)
        return model
    }

    /// Drives the polling floor near a limit.
    var worstPercent: Int {
        [snapshot?.session, snapshot?.weekly].compactMap { $0 }
            .filter { $0.resetsAt > Date() }.map(\.percent).max() ?? 0
    }

    func refresh(queueIfBusy: Bool = false) async {
        if isRefreshing {
            if queueIfBusy { wakeRefreshPending = true }
            return
        }
        let requestGeneration = generation
        repeat {
            wakeRefreshPending = false
            await refreshOnce()
        } while generation == requestGeneration && wakeRefreshPending
    }

    private func refreshOnce() async {
        guard retryAt.map({ $0 <= Date() }) ?? true else { return }
        guard hasToken else {
            reading = Reading(state: .noToken)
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
            // Recorded unconditionally: the projection must not depend on the usage log,
            // which is an optional diagnostic.
            projectionHistory.record(fresh)
            let weekly = fresh.weekly.flatMap {
                projectionHistory.projection(for: $0, kind: .weekly, now: fresh.fetchedAt)
            }
            let session = fresh.session.flatMap {
                projectionHistory.projection(for: $0, kind: .session, now: fresh.fetchedAt)
            }
            reading = Reading(snapshot: fresh, state: .ok, weeklyProjection: weekly, sessionProjection: session)
            if Preferences.shared.writeUsageLog { log?.record(fresh) }
            notifier.evaluate(fresh)
            notifier.evaluateWeeklyForecast(weekly, snapshot: fresh)
        } catch let error as FetchError {
            guard generation == requestGeneration else { return }
            if let fresh = error.snapshot {
                projectionHistory.record(fresh)
                if Preferences.shared.writeUsageLog { log?.record(fresh) }
                notifier.evaluate(fresh)
            }
            backOff(until: error.retryAt)
            let cached = error.snapshot ?? snapshot
            switch error.kind {
            case .noToken:
                reading = Reading(state: .noToken)
            case .auth:
                reading = Reading(snapshot: cached, state: .needsAuth)
            case .limited:
                reading = Reading(snapshot: cached, state: cached == nil ? .failed(error.message) : .limited)
            case .other:
                reading = Reading(snapshot: cached, state: cached == nil ? .failed(error.message) : .stale(error.message))
            }
        } catch {
            guard generation == requestGeneration else { return }
            backOff(until: nil)
            reading = Reading(snapshot: snapshot, state: snapshot == nil
                ? .failed(error.localizedDescription)
                : .stale(error.localizedDescription))
        }
    }

    private func backOff(until serverDate: Date?) {
        failures = min(failures + 1, 6)
        let delay = min(1800, 60 * pow(2, Double(failures - 1)))
        retryAt = max(serverDate ?? .distantPast, Date().addingTimeInterval(delay))
    }

    func disconnect() {
        guard TokenStore.delete() else {
            reading.state = .failed("Could not remove the token from Keychain. Try again after unlocking your Mac.")
            onChange?()
            return
        }
        clearConnectionState()
        reading = Reading(state: .noToken)
        onChange?()
    }

    private func clearConnectionState() {
        generation += 1 // An old in-flight response cannot restore a removed/replaced account.
        wakeRefreshPending = false
        isRefreshing = false
        retryAt = nil
        failures = 0
        projectionHistory.clear()
        notifier.reset()
    }

    /// Called after onboarding stores a token, to leave the error state immediately.
    func tokenChanged() async {
        clearConnectionState()
        reading = Reading(state: .loading)
        onChange?()
        await refresh()
    }
}
