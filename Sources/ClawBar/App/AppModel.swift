import Foundation

@MainActor
final class AppModel: ObservableObject {
    private struct Reading {
        var snapshot: Snapshot?
        var state: LoadState = .loading
        var weeklyProjection: Projection?
        var sessionProjection: Projection?
        var cachedUsageCheckedAt: [UsageMeter: Date] = [:]
        var resetOffers: [LimitResetOffer]?
        var resetOffersCheckedAt: Date?
        var resetOffersAreCached = false
    }

    @Published private var reading = Reading()
    var snapshot: Snapshot? {
        guard var snapshot = reading.snapshot else { return nil }
        let now = clock()
        for meter in reading.cachedUsageCheckedAt.keys where (snapshot[keyPath: meter.keyPath]?.resetsAt ?? .distantPast) <= now {
            snapshot[keyPath: meter.keyPath] = nil
        }
        return snapshot
    }
    var state: LoadState { reading.state }
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSigningIn = false
    @Published private(set) var retryAt: Date?
    @Published private(set) var serverRetryAt: Date?
    @Published private var signInExpired = false
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var isSigningOut = false
    @Published private(set) var connectionMessage: String?
    @Published private(set) var signOutMessage: String?
    private let defaults: UserDefaults
    private let historyDirectory: URL
    private let savedSignIn: () async throws -> ClaudeSession.SavedSignIn
    private let signInToClaude: () async throws -> Void
    private let fetchUsage: (Bool) async throws -> ClaudeCodeUsageClient.Reading
    private let signOutOfClaude: () async throws -> Void
    private let removeLegacyStatusLine: () throws -> Void
    private let clock: () -> Date
    private let channel: BuildChannel
    /// The browser sign-in has its own key. Leave the old Claude Code connection
    /// preferences available if the user rolls back to an earlier release.
    private let signInPreference: String
    // Retry the migration for builds that only checked their current executable path.
    private static let legacyCleanupPreference = "devRemovedLegacyStatusLineFromPriorLocations"

    init(channel: BuildChannel = CurrentBuild.channel, defaults: UserDefaults = .standard,
         historyDirectory: URL = UsageLog.directory,
         savedSignIn: @escaping () async throws -> ClaudeSession.SavedSignIn = AppModel.savedSharedSignIn,
         signInToClaude: @escaping () async throws -> Void = { try await ClaudeSession.shared.signIn() },
         fetchUsage: @escaping (Bool) async throws -> ClaudeCodeUsageClient.Reading = {
             try await ClaudeCodeUsageClient.fetch(recheckCLIVersion: $0)
         },
         signOutOfClaude: @escaping () async throws -> Void = AppModel.signOutOfSharedSession,
         removeLegacyStatusLine: @escaping () throws -> Void = { try LegacyClaudeCodeStatusLine.local.removeIfInstalled() },
         clock: @escaping () -> Date = Date.init,
         notifier: Notifier? = nil) {
        self.defaults = defaults
        self.channel = channel
        signInPreference = channel == .development ? "devSignedInWithClaude" : "signedInWithClaude"
        self.historyDirectory = historyDirectory
        self.savedSignIn = savedSignIn
        self.signInToClaude = signInToClaude
        self.fetchUsage = fetchUsage
        self.signOutOfClaude = signOutOfClaude
        self.removeLegacyStatusLine = removeLegacyStatusLine
        self.clock = clock
        self.notifier = notifier ?? Notifier(defaults: defaults)
        log = UsageLog(directory: historyDirectory)
        isSignedIn = defaults.bool(forKey: signInPreference)
        if !isSignedIn {
            reading = Reading(state: .noToken)
        }
    }

    var resetOffers: [LimitResetOffer]? { reading.resetOffers }
    var staleResetOffersCheckedAt: Date? {
        state == .ok && !reading.resetOffersAreCached ? nil : reading.resetOffersCheckedAt
    }
    var hasCachedUsage: Bool { reading.cachedUsageCheckedAt.keys.contains { staleUsageCheckedAt($0) != nil } }
    var manualRefreshAt: Date? { signInExpired ? serverRetryAt : retryAt }
    var needsReconnect: Bool { state == .needsAuth }
    var needsUsageSetup: Bool { !hasConnection }
    private var failures = 0
    private var generation = 0
    private var wakeRefreshPending = false
    private var needsCLIVersionRecheck = false
    private var previewHasConnection: Bool?

    /// Fired whenever anything the status item renders may have changed.
    var onChange: (() -> Void)?

    let notifier: Notifier
    private let log: UsageLog?
    private var projectionHistory: ProjectionHistory?
    private var forecastAccount: ClaudeCodeUsageClient.Account?
    private var lastCredential: ClaudeCodeUsageClient.CredentialIdentity?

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

    var hasConnection: Bool { previewHasConnection ?? isSignedIn }

    var canPoll: Bool { isSignedIn && !isSigningIn && !isSigningOut }

    /// Reconciles the preference with Keychain. Returns true when an approval is recovered.
    @discardableResult
    func restoreSavedSignIn() async throws -> Bool {
        guard !isRefreshing, !isSigningIn, !isSigningOut else { return false }
        let requestGeneration = generation
        let saved: ClaudeSession.SavedSignIn
        do {
            saved = try await savedSignIn()
        } catch {
            if !Task.isCancelled, generation == requestGeneration, !isSigningIn, !isSigningOut {
                connectionMessage = "ClawBar couldn’t check its saved sign-in in Keychain. Try again."
                onChange?()
            }
            throw error
        }
        try Task.checkCancellation()
        guard generation == requestGeneration, !isRefreshing, !isSigningIn, !isSigningOut else { return false }
        connectionMessage = nil
        switch saved {
        case .active where !isSignedIn:
            defaults.set(true, forKey: signInPreference)
            isSignedIn = true
            clearCachedReading()
            onChange?()
            return true
        case .missing where isSignedIn:
            defaults.removeObject(forKey: signInPreference)
            isSignedIn = false
            signInExpired = false
            signOutMessage = nil
            clearCachedReading(state: .noToken)
            onChange?()
            return false
        default:
            return false
        }
    }

    func staleUsageCheckedAt(_ meter: UsageMeter) -> Date? {
        guard (reading.snapshot?[keyPath: meter.keyPath]?.resetsAt ?? .distantPast) > clock() else { return nil }
        return reading.cachedUsageCheckedAt[meter]
    }

    static func preview(snapshot: Snapshot?, state: LoadState, weeklyProjection: Projection? = nil,
                        resetOffers: [LimitResetOffer]? = nil) -> AppModel {
        let model = AppModel()
        model.previewHasConnection = state != .noToken
        model.reading = Reading(snapshot: snapshot, state: state, weeklyProjection: weeklyProjection,
                                resetOffers: resetOffers)
        return model
    }

    /// Drives the polling floor near a limit.
    var worstPercent: Int {
        [snapshot?.session, snapshot?.weekly].compactMap { $0 }
            .filter { $0.resetsAt > Date() }.map(\.percent).max() ?? 0
    }

    func refresh(queueIfBusy: Bool = false, onDemand: Bool = false, recheckCLIVersion: Bool = false) async {
        guard !isSigningOut else { return }
        if isRefreshing || isSigningIn {
            if queueIfBusy {
                wakeRefreshPending = true
                needsCLIVersionRecheck = needsCLIVersionRecheck || recheckCLIVersion
            }
            return
        }
        needsCLIVersionRecheck = needsCLIVersionRecheck || recheckCLIVersion
        let requestGeneration = generation
        var ignoreLocalBackoff = onDemand && signInExpired
        repeat {
            wakeRefreshPending = false
            await refreshOnce(ignoreLocalBackoff: ignoreLocalBackoff)
            ignoreLocalBackoff = false
        } while generation == requestGeneration && wakeRefreshPending
    }

    /// Returns once browser sign-in is saved, so setup can close before fetching usage.
    func signIn() async -> Bool {
        guard !Task.isCancelled, !isRefreshing, !isSigningIn, !isSigningOut,
              (serverRetryAt ?? .distantPast) <= clock() else { return false }
        let requestGeneration = generation
        isSigningIn = true
        connectionMessage = nil
        onChange?()
        var connected = false
        defer {
            if generation == requestGeneration {
                isSigningIn = false
                onChange?()
                if wakeRefreshPending, !connected {
                    wakeRefreshPending = false
                    // A wake refresh belongs to the app, even if setup was cancelled.
                    Task { [weak self] in
                        guard let self, self.generation == requestGeneration else { return }
                        await self.refresh(queueIfBusy: true)
                    }
                }
            }
        }
        do {
            try await signInToClaude()
            guard generation == requestGeneration else { return false }
            // Keep a saved sign-in even if the window closes as the browser returns.
            defaults.set(true, forKey: signInPreference)
            isSignedIn = true
            connected = true
            signOutMessage = nil
            signInExpired = false
            failures = 0
            retryAt = nil
            serverRetryAt = nil
            clearCachedReading()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return false }
            recordFailure(error)
            return false
        }
    }

    private func refreshOnce(ignoreLocalBackoff: Bool) async {
        let deadline = ignoreLocalBackoff ? serverRetryAt : retryAt
        guard !Task.isCancelled, canPoll, (deadline ?? .distantPast) <= clock() else { return }

        isRefreshing = true
        let recheckCLIVersion = needsCLIVersionRecheck
        needsCLIVersionRecheck = false
        let requestGeneration = generation
        onChange?()
        defer {
            if generation == requestGeneration {
                isRefreshing = false
                onChange?()
            }
        }

        do {
            cleanUpLegacyStatusLine()
            let fresh = try await fetchUsage(recheckCLIVersion)
            guard !Task.isCancelled, generation == requestGeneration else { return }
            useForecastAccount(fresh.account)
            connectionMessage = nil
            signInExpired = false
            record(fresh)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            recordFailure(error)
        }
    }

    private func recordFailure(_ failure: Error) {
        let error = (failure as? FetchError)
            ?? FetchError(kind: .other, message: "ClawBar couldn’t reach Anthropic. Try again.")
        backOff(until: error.retryAt, serverLimited: error.kind == .limited)
        signInExpired = error.kind == .expired
        connectionMessage = error.message
        if let credential = error.credential, credential != lastCredential { clearCachedReading() }
        switch error.kind {
        case .auth:
            clearCachedReading(state: needsUsageSetup ? .noToken : .needsAuth)
        case .expired:
            if let expired = error.credential, expired == lastCredential {
                reading.state = .needsAuth
            } else {
                clearCachedReading(state: needsUsageSetup ? .noToken : .needsAuth)
            }
        case .limited:
            reading.state = snapshot == nil ? .failed(error.message) : .limited
        case .other:
            reading.state = snapshot == nil ? .failed(error.message) : .stale(error.message)
        }
    }

    private func clearCachedReading(state: LoadState = .loading) {
        reading = Reading(state: state)
        lastCredential = nil
        notifier.clearThresholdReading()
        useForecastAccount(nil)
    }

    private func cleanUpLegacyStatusLine() {
        guard channel == .development, !defaults.bool(forKey: Self.legacyCleanupPreference) else { return }
        do {
            try removeLegacyStatusLine()
            defaults.set(true, forKey: Self.legacyCleanupPreference)
        } catch {
            // Retry on the next refresh or launch. The usage connection already works.
        }
    }

    private func useForecastAccount(_ account: ClaudeCodeUsageClient.Account?) {
        guard forecastAccount != account else { return }
        forecastAccount = account
        let key = account?.storageKey
        projectionHistory = key.map { ProjectionHistory(directory: historyDirectory, accountKey: $0) }
        notifier.useForecastAccount(key)
    }

    private func backOff(until serverDate: Date?, serverLimited: Bool = false) {
        failures = min(failures + 1, 6)
        let delay = min(1800, 60 * pow(2, Double(failures - 1)))
        let localDeadline = clock().addingTimeInterval(delay)
        if serverLimited || serverDate != nil {
            serverRetryAt = serverDate ?? localDeadline
        }
        retryAt = max(serverDate ?? .distantPast, localDeadline)
    }

    private func record(_ result: ClaudeCodeUsageClient.Reading) {
        let fresh = result.snapshot
        let sameCredential = result.credential != nil && result.credential == lastCredential
        var displayed = fresh
        var cachedUsageCheckedAt: [UsageMeter: Date] = [:]
        if sameCredential, let previous = reading.snapshot {
            for meter in result.unavailableUsage {
                guard let cached = previous[keyPath: meter.keyPath], cached.resetsAt > fresh.fetchedAt else { continue }
                displayed[keyPath: meter.keyPath] = cached
                cachedUsageCheckedAt[meter] = reading.cachedUsageCheckedAt[meter] ?? previous.fetchedAt
            }
        }
        // An empty list is a fresh result. Only unavailable inventory uses the cache.
        let cachedOffers = sameCredential && result.resetOffers == nil ? reading.resetOffers : nil
        let cachedOffersDate = cachedOffers == nil ? nil : reading.resetOffersCheckedAt
        lastCredential = result.credential
        failures = 0
        retryAt = nil
        serverRetryAt = nil
        projectionHistory?.record(fresh)
        let weekly = fresh.weekly.flatMap {
            projectionHistory?.projection(for: $0, kind: .weekly, now: fresh.fetchedAt)
        }
        let session = fresh.session.flatMap {
            projectionHistory?.projection(for: $0, kind: .session, now: fresh.fetchedAt)
        }
        reading = Reading(snapshot: displayed, state: .ok, weeklyProjection: weekly, sessionProjection: session,
                          cachedUsageCheckedAt: cachedUsageCheckedAt, resetOffers: result.resetOffers ?? cachedOffers,
                          resetOffersCheckedAt: result.resetOffers == nil ? cachedOffersDate : fresh.fetchedAt,
                          resetOffersAreCached: cachedOffers != nil)
        if Preferences.shared.writeUsageLog { log?.record(fresh) }
        notifier.evaluate(fresh, credential: result.credential, account: result.account)
        notifier.evaluateWeeklyForecast(weekly, snapshot: fresh)
    }

    nonisolated static func savedSharedSignIn() async throws -> ClaudeSession.SavedSignIn {
        try await ClaudeSession.shared.savedSignIn()
    }

    nonisolated static func signOutOfSharedSession() async throws {
        try await ClaudeSession.shared.signOut()
    }

    func disconnect() async {
        guard isSignedIn, !isSigningOut else { return }
        isSigningOut = true
        signOutMessage = nil
        onChange?()
        defer {
            isSigningOut = false
            onChange?()
        }
        do {
            try await signOutOfClaude()
        } catch {
            signOutMessage = "ClawBar couldn’t remove its sign-in from the Keychain. Try Sign Out again."
            return
        }

        defaults.removeObject(forKey: signInPreference)
        isSignedIn = false
        connectionMessage = nil
        signInExpired = false
        clearConnectionState()
        clearCachedReading(state: .noToken)
    }

    private func clearConnectionState() {
        generation += 1 // An old in-flight response cannot restore a removed/replaced account.
        wakeRefreshPending = false
        needsCLIVersionRecheck = false
        isSigningIn = false
        isRefreshing = false
        retryAt = serverRetryAt.flatMap { $0 > clock() ? $0 : nil }
        failures = 0
        projectionHistory?.clear()
        notifier.reset()
    }

}
