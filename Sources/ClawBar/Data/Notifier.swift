import Foundation
import UserNotifications

/// Threshold alerts, latched so each crossing fires exactly once.
///
/// The latch releases on two conditions: the window resets (a new `resetsAt` means a new
/// window), or utilization drops five points below the threshold. The hysteresis matters
/// because utilization is reported at two decimal places — a value hovering on a boundary
/// would otherwise re-fire every poll.
@MainActor
final class Notifier {
    /// Matched to the colour bands in `Health.of`, deliberately.
    ///
    /// This was 50, 80, 95. Dropping 50 follows the same reasoning that moved the first
    /// colour band there: half a window used is unremarkable, and a notification is a
    /// more intrusive way to say nothing than a colour is. It also removes an
    /// inconsistency — a 50% alert would now fire while nothing on screen changed.
    static let thresholds = [80, 95]

    private struct WindowState {
        var resetsAt: Date?
        var fired: Set<Int> = []
    }

    private var states: [String: WindowState] = [:]
    private static let forecastAlertKey = "lastWeeklyForecastAlert"
    private var forecastDelivery: Task<Void, Never>?

    func reset() {
        states.removeAll()
        forecastDelivery?.cancel()
        forecastDelivery = nil
        UserDefaults.standard.removeObject(forKey: Self.forecastAlertKey)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Asked live rather than cached at launch. Permission can be revoked in System
    /// Settings at any time, and a stale `true` would post into the void while the
    /// Settings toggle claimed everything was fine.
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Returns the thresholds that fired, so the behaviour can be exercised without
    /// waiting for real usage to climb. There is no authorisation gate here on purpose:
    /// `UNUserNotificationCenter.add` is already a no-op when permission is absent, and a
    /// second gate cached at launch only added a way to be wrong.
    @discardableResult
    func evaluate(_ snapshot: Snapshot) -> [String] {
        guard Preferences.shared.notificationsEnabled else { return [] }
        var fired: [String] = []
        fired += check(key: "session", label: "Current session", window: snapshot.session)
        fired += check(key: "weekly", label: "Weekly limit", window: snapshot.weekly)
        return fired
    }

    static func shouldNotifyForecast(_ projection: Projection?, window: UsageWindow?,
                                     observedAt: Date, lastAlert: Date?) -> Bool {
        guard let projection, !projection.usesPriorWeek, projection.projectedPercent >= 100,
              let window, window.percent < 100, window.resetsAt > observedAt else { return false }
        return lastAlert.map { abs($0.timeIntervalSince(window.resetsAt)) >= 60 } ?? true
    }

    func evaluateWeeklyForecast(_ projection: Projection?, snapshot: Snapshot) {
        let defaults = UserDefaults.standard
        guard forecastDelivery == nil, Preferences.shared.weeklyForecastAlerts, let window = snapshot.weekly,
              let projection,
              Self.shouldNotifyForecast(projection, window: window, observedAt: snapshot.fetchedAt,
                                        lastAlert: defaults.object(forKey: Self.forecastAlertKey) as? Date)
        else { return }
        forecastDelivery = Task {
            defer { if !Task.isCancelled { forecastDelivery = nil } }
            let authorization = await authorizationStatus()
            guard authorization == .authorized || authorization == .provisional,
                  !Task.isCancelled, Preferences.shared.weeklyForecastAlerts,
                  window.resetsAt > Date() else { return }
            let request = notification(title: "Weekly usage forecast: \(projection.projectedPercent)%",
                                       body: "At the current pace, you could reach your weekly limit before it resets.")
            let center = UNUserNotificationCenter.current()
            do {
                try await center.add(request)
                if Task.isCancelled {
                    center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                    center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
                } else {
                    defaults.set(window.resetsAt, forKey: Self.forecastAlertKey)
                }
            } catch {
                // The next eligible poll can retry if macOS rejected the request.
            }
        }
    }

    private func check(key: String, label: String, window: UsageWindow?) -> [String] {
        guard let window else { return [] }
        var state = states[key] ?? WindowState()
        var fired: [String] = []

        // A new window is a clean slate.
        if state.resetsAt != window.resetsAt {
            state.resetsAt = window.resetsAt
            state.fired = []
        }

        for threshold in Self.thresholds {
            if window.percent >= threshold {
                if !state.fired.contains(threshold) {
                    state.fired.insert(threshold)
                    fired.append("\(key)/\(threshold)")
                    post(title: "\(label) at \(window.percent)%",
                         body: "Resets \(clockTime(window.resetsAt)) · in \(shortDuration(window.resetsAt.timeIntervalSinceNow)).")
                }
            } else if window.percent < threshold - 5 {
                state.fired.remove(threshold)
            }
        }

        states[key] = state
        return fired
    }

    private func post(title: String, body: String) {
        UNUserNotificationCenter.current().add(notification(title: title, body: body))
    }

    private func notification(title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }
}
