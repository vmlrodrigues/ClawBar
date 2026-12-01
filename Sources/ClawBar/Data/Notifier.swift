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
        var acknowledged: Set<Int> = []
        var pending: [Int: PendingAlert] = [:]

        mutating func cancelPending() {
            pending.values.forEach { $0.delivery.cancel() }
            pending.removeAll()
        }
    }

    private struct PendingAlert {
        let id: String
        let delivery: Task<String?, Never>
    }

    private struct ForecastWarning: Equatable {
        let resetsAt: Date
        let projectedPercent: Int
    }

    private var states: [UsageMeter: WindowState] = [:]
    private var latestThresholdReading: Snapshot?
    private var thresholdCredential: ClaudeCodeUsageClient.CredentialIdentity?
    private var thresholdAccount: ClaudeCodeUsageClient.Account?
    private let defaults: UserDefaults
    private let thresholdAlertsEnabled: @MainActor () -> Bool
    private let clock: @MainActor () -> Date
    private let submitNotification: NotificationSubmission
    private let removeDeliveredNotifications: @MainActor () -> Void
    private var accountVerified = false
    private var forecastAlertKey: String?
    private static let releaseForecastAlertKey = "lastWeeklyForecastAlert"
    private var forecastDelivery: Task<Void, Never>?
    private var pendingForecast: ForecastWarning?

    typealias NotificationSubmission = @MainActor (UNNotificationRequest, @MainActor () -> Bool) async -> Bool

    init(defaults: UserDefaults = .standard,
         thresholdAlertsEnabled: @escaping @MainActor () -> Bool = { Preferences.shared.notificationsEnabled },
         clock: @escaping @MainActor () -> Date = Date.init,
         submitNotification: @escaping NotificationSubmission = { request, shouldSubmit in
             let center = UNUserNotificationCenter.current()
             let status = await center.notificationSettings().authorizationStatus
             guard status == .authorized || status == .provisional, shouldSubmit() else { return false }
             do {
                 try await center.add(request)
                 if !shouldSubmit() {
                     center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                     center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
                     return false
                 }
                 return true
             } catch {
                 return false
             }
         },
         removeDeliveredNotifications: @escaping @MainActor () -> Void = {
             UNUserNotificationCenter.current().removeAllDeliveredNotifications()
         }) {
        self.defaults = defaults
        self.thresholdAlertsEnabled = thresholdAlertsEnabled
        self.clock = clock
        self.submitNotification = submitNotification
        self.removeDeliveredNotifications = removeDeliveredNotifications
    }

    func useForecastAccount(_ accountKey: String?) {
        accountVerified = accountKey != nil
        guard let accountKey else {
            cancelForecastDelivery()
            return
        }
        let key = "\(Self.releaseForecastAlertKey).\(accountKey)"
        guard forecastAlertKey != key else { return }
        cancelForecastDelivery()
        forecastAlertKey = key
    }

    private func cancelForecastDelivery() {
        forecastDelivery?.cancel()
        forecastDelivery = nil
        pendingForecast = nil
    }

    func reset() {
        clearThresholdReading()
        states.removeAll()
        thresholdCredential = nil
        thresholdAccount = nil
        cancelForecastDelivery()
        if let forecastAlertKey { defaults.removeObject(forKey: forecastAlertKey) }
        removeDeliveredNotifications()
    }

    func clearThresholdReading() {
        latestThresholdReading = nil
        for meter in Array(states.keys) {
            states[meter]?.cancelPending()
        }
    }

    func acknowledgeAlerts(in snapshot: Snapshot?, weeklyProjection: Projection?) {
        guard let snapshot else { return }
        for (meter, var state) in states {
            guard let window = snapshot[keyPath: meter.keyPath], window.resetsAt == state.resetsAt,
                  !state.pending.isEmpty else { continue }
            // The reading acknowledges only the thresholds it shows.
            state.acknowledged.formUnion(state.pending.keys.filter { $0 <= window.percent })
            state.cancelPending()
            states[meter] = state
        }
        if let reset = pendingForecast?.resetsAt, snapshot.weekly?.resetsAt == reset {
            if let forecastAlertKey, Self.shouldNotifyForecast(weeklyProjection, window: snapshot.weekly,
                                                               observedAt: snapshot.fetchedAt, lastAlert: nil) {
                defaults.set(reset, forKey: forecastAlertKey)
            }
            cancelForecastDelivery()
        }
    }

    func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                guard granted else { return }
                Task { @MainActor in
                    await self?.retryThresholdAlertsAfterAuthorization()
                }
            }
    }

    func retryThresholdAlertsAfterAuthorization() async {
        // The first read may have tried to deliver before permission was granted.
        await waitForThresholdDelivery()
        evaluateLatestThresholds(deliver: true)
    }

    @discardableResult
    func waitForThresholdDelivery() async -> Set<String> {
        let deliveries = states.values.flatMap { $0.pending.values.map(\.delivery) }
        var accepted: Set<String> = []
        for delivery in deliveries {
            if let id = await delivery.value { accepted.insert(id) }
        }
        return accepted
    }

    /// Asked live rather than cached at launch. Permission can be revoked in System
    /// Settings at any time, and a stale `true` would post into the void while the
    /// Settings toggle claimed everything was fine.
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Returns new alert attempts. Live attempts latch only after macOS accepts them.
    @discardableResult
    func evaluate(_ snapshot: Snapshot, credential: ClaudeCodeUsageClient.CredentialIdentity?,
                  account: ClaudeCodeUsageClient.Account? = nil, deliver: Bool = true) -> [String] {
        guard let credential else { return [] }
        // A verified account can carry latches across token renewal. Without it,
        // keep latches only while the usage credential stays the same.
        if credential != thresholdCredential {
            if account == nil || account != thresholdAccount {
                clearThresholdReading()
                states.removeAll()
            }
            thresholdCredential = credential
            thresholdAccount = nil
        }
        if let account { thresholdAccount = account }
        latestThresholdReading = snapshot
        return evaluateLatestThresholds(deliver: deliver)
    }

    @discardableResult
    private func evaluateLatestThresholds(deliver: Bool) -> [String] {
        guard let snapshot = latestThresholdReading,
              clock().timeIntervalSince(snapshot.fetchedAt) <= ProjectionHistory.freshnessInterval else { return [] }
        return check(meter: .session, label: "Current session", window: snapshot.session, deliver: deliver)
             + check(meter: .weekly, label: "Weekly limit", window: snapshot.weekly, deliver: deliver)
    }

    static func shouldNotifyForecast(_ projection: Projection?, window: UsageWindow?,
                                     observedAt: Date, lastAlert: Date?) -> Bool {
        guard let projection, !projection.usesPriorWeek, projection.projectedPercent >= 100,
              let window, window.percent < 100, window.resetsAt > observedAt else { return false }
        return lastAlert.map { abs($0.timeIntervalSince(window.resetsAt)) >= 60 } ?? true
    }

    func evaluateWeeklyForecast(_ projection: Projection?, snapshot: Snapshot) {
        guard accountVerified, let forecastAlertKey, Preferences.shared.weeklyForecastAlerts,
              let window = snapshot.weekly, window.resetsAt > clock(),
              let projection,
              Self.shouldNotifyForecast(projection, window: window, observedAt: snapshot.fetchedAt,
                                        lastAlert: defaults.object(forKey: forecastAlertKey) as? Date)
        else {
            cancelForecastDelivery()
            return
        }
        let warning = ForecastWarning(resetsAt: window.resetsAt, projectedPercent: projection.projectedPercent)
        guard warning != pendingForecast else { return }
        cancelForecastDelivery()
        pendingForecast = warning
        forecastDelivery = Task { [weak self, submitNotification] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.forecastDelivery = nil
                    self.pendingForecast = nil
                }
            }
            let shouldSubmit = {
                !Task.isCancelled && Preferences.shared.weeklyForecastAlerts && self.clock() < warning.resetsAt
            }
            guard shouldSubmit() else { return }
            let request = self.notification(title: "Weekly usage forecast: \(warning.projectedPercent)%",
                                            body: "At the current pace, you could reach your weekly limit before it resets.")
            guard await submitNotification(request, shouldSubmit), shouldSubmit() else { return }
            self.defaults.set(warning.resetsAt, forKey: forecastAlertKey)
        }
    }

    private func check(meter: UsageMeter, label: String, window: UsageWindow?, deliver: Bool) -> [String] {
        let now = clock()
        guard let window, window.resetsAt > now else {
            states[meter]?.cancelPending()
            return []
        }
        var state = states[meter] ?? WindowState()
        var attempts: [String] = []

        // A new window is a clean slate.
        if state.resetsAt != window.resetsAt {
            state.cancelPending()
            state = WindowState(resetsAt: window.resetsAt)
        }

        let enabled = thresholdAlertsEnabled()
        if !enabled { state.cancelPending() }
        for threshold in Self.thresholds {
            if window.percent >= threshold {
                guard enabled, !state.fired.contains(threshold), !state.acknowledged.contains(threshold),
                      state.pending[threshold] == nil else { continue }
                attempts.append("\(meter)/\(threshold)")
                if deliver {
                    let request = notification(title: "\(label) at \(window.percent)%",
                                               body: "Resets \(clockTime(window.resetsAt)) · in \(shortDuration(window.resetsAt.timeIntervalSince(now))).")
                    state.pending[threshold] = submit(request, meter: meter, threshold: threshold, resetsAt: window.resetsAt)
                } else {
                    state.fired.insert(threshold)
                }
            } else if window.percent < threshold - 5 {
                state.fired.remove(threshold)
                state.acknowledged.remove(threshold)
                state.pending.removeValue(forKey: threshold)?.delivery.cancel()
            }
        }

        states[meter] = state
        return attempts
    }

    private func submit(_ request: UNNotificationRequest, meter: UsageMeter, threshold: Int, resetsAt: Date) -> PendingAlert {
        let delivery = Task<String?, Never> { [weak self, submitNotification] in
            guard let self else { return nil }
            let shouldSubmit = { !Task.isCancelled && self.thresholdAlertsEnabled() && self.clock() < resetsAt }
            let accepted = shouldSubmit() ? await submitNotification(request, shouldSubmit) : false
            guard self.states[meter]?.pending[threshold]?.id == request.identifier else { return nil }
            self.states[meter]?.pending.removeValue(forKey: threshold)
            guard accepted, shouldSubmit() else { return nil }
            self.states[meter]?.fired.insert(threshold)
            return request.identifier
        }
        return PendingAlert(id: request.identifier, delivery: delivery)
    }

    private func notification(title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }
}
