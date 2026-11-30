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
    @Published private(set) var retryAt: Date?
    @Published private(set) var serverRetryAt: Date?
    @Published private var signInExpired = false
    @Published private(set) var usesClaudeCodeCredential: Bool
    @Published private(set) var connectionMessage: String?
    @Published private(set) var waitingForKeychainAccess = false
    @Published private(set) var needsClaudeCodeProfile = false
    private let defaults: UserDefaults
    private let historyDirectory: URL
    private let fetchClaudeCode: (Bool, String?) async throws -> ClaudeCodeUsageClient.Reading
    private let removeLegacyStatusLine: () throws -> Void
    private let clock: () -> Date
    private let channel: BuildChannel
    private let credentialPreference: String
    private var profilePreference: String { "\(credentialPreference).service" }
    // Retry the migration for builds that only checked their current executable path.
    private static let legacyCleanupPreference = "devRemovedLegacyStatusLineFromPriorLocations"

    init(channel: BuildChannel = CurrentBuild.channel, defaults: UserDefaults = .standard,
         historyDirectory: URL = UsageLog.directory,
         fetchClaudeCode: @escaping (Bool, String?) async throws -> ClaudeCodeUsageClient.Reading = ClaudeCodeUsageClient.fetch,
         removeLegacyStatusLine: @escaping () throws -> Void = { try LegacyClaudeCodeStatusLine.local.removeIfInstalled() },
         clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.channel = channel
        credentialPreference = channel == .development ? "devUsesClaudeCodeCredential" : "usesClaudeCodeCredential"
        self.historyDirectory = historyDirectory
        self.fetchClaudeCode = fetchClaudeCode
        self.removeLegacyStatusLine = removeLegacyStatusLine
        self.clock = clock
        notifier = Notifier(defaults: defaults)
        log = UsageLog(directory: historyDirectory)
        usesClaudeCodeCredential = defaults.bool(forKey: credentialPreference)
        if !usesClaudeCodeCredential {
            reading = Reading(state: .noToken)
        }
    }

    var resetOffers: [LimitResetOffer]? { reading.resetOffers }
    var staleResetOffersCheckedAt: Date? {
        state == .ok && !reading.resetOffersAreCached ? nil : reading.resetOffersCheckedAt
    }
    var hasCachedUsage: Bool { reading.cachedUsageCheckedAt.keys.contains { staleUsageCheckedAt($0) != nil } }
    var manualRefreshAt: Date? { signInExpired ? serverRetryAt : retryAt }
    var needsReconnect: Bool { state == .needsAuth || waitingForKeychainAccess }
    var needsUsageSetup: Bool { !hasConnection }
    private var failures = 0
    private var generation = 0
    private var wakeRefreshPending = false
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

    var hasConnection: Bool { previewHasConnection ?? usesClaudeCodeCredential }

    var canPoll: Bool { usesClaudeCodeCredential }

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

    func refresh(queueIfBusy: Bool = false, onDemand: Bool = false) async {
        if isRefreshing {
            if queueIfBusy { wakeRefreshPending = true }
            return
        }
        let requestGeneration = generation
        var ignoreLocalBackoff = onDemand && signInExpired
        repeat {
            wakeRefreshPending = false
            await refreshOnce(ignoreLocalBackoff: ignoreLocalBackoff)
            ignoreLocalBackoff = false
        } while generation == requestGeneration && wakeRefreshPending
    }

    func connectClaudeCode(profile: ClaudeCodeUsageClient.Profile? = nil) async -> Bool {
        guard !Task.isCancelled, !isRefreshing, (serverRetryAt ?? .distantPast) <= clock() else { return false }
        let requestGeneration = generation
        await refreshOnce(allowInteraction: true, profile: profile)
        guard generation == requestGeneration else { return false }
        if wakeRefreshPending {
            wakeRefreshPending = false
            // A wake refresh belongs to the app, even if the setup window cancelled Connect.
            Task { [weak self] in
                guard let self, self.generation == requestGeneration else { return }
                await self.refresh(queueIfBusy: true)
            }
        }
        return !Task.isCancelled && state == .ok
    }

    private func refreshOnce(allowInteraction: Bool = false, profile: ClaudeCodeUsageClient.Profile? = nil,
                             ignoreLocalBackoff: Bool = false) async {
        let deadline = allowInteraction || ignoreLocalBackoff ? serverRetryAt : retryAt
        guard !Task.isCancelled, (deadline ?? .distantPast) <= clock() else { return }
        guard allowInteraction || usesClaudeCodeCredential else { return }

        if let selected = profile?.service, let current = lastCredential, selected != current.service {
            clearCachedReading()
        }
        isRefreshing = true
        if allowInteraction { connectionMessage = nil }
        let requestGeneration = generation
        onChange?()
        defer {
            if generation == requestGeneration {
                isRefreshing = false
                onChange?()
            }
        }

        do {
            if usesClaudeCodeCredential { cleanUpLegacyStatusLine() }
            // Before profile selection existed, approval was for the default service only.
            let saved = usesClaudeCodeCredential
                ? defaults.string(forKey: profilePreference) ?? ClaudeCodeUsageClient.keychainService
                : nil
            let service = profile?.service ?? saved
            let fresh = try await fetchClaudeCode(allowInteraction, service)
            guard !Task.isCancelled, generation == requestGeneration else { return }
            if let credential = fresh.credential, defaults.string(forKey: profilePreference) != credential.service {
                defaults.set(credential.service, forKey: profilePreference)
            }
            if !usesClaudeCodeCredential {
                defaults.set(true, forKey: credentialPreference)
                usesClaudeCodeCredential = true
                cleanUpLegacyStatusLine()
            }
            useForecastAccount(fresh.account)
            connectionMessage = nil
            waitingForKeychainAccess = false
            needsClaudeCodeProfile = false
            signInExpired = false
            record(fresh)
        } catch is CancellationError {
            return
        } catch is ClaudeCodeUsageClient.KeychainAccessError {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            backOff(until: nil)
            signInExpired = false
            waitingForKeychainAccess = usesClaudeCodeCredential
            let message = allowInteraction
                ? "Keychain access wasn’t granted. Choose Always Allow if macOS asks when you connect again."
                : "ClawBar can’t access your Claude Code sign-in. Reconnect if Keychain access doesn’t resume."
            connectionMessage = message
            if snapshot != nil {
                // Keep the entire last successful reading, including the offer inventory.
                reading.state = .stale(message)
            } else {
                reading.state = usesClaudeCodeCredential ? .needsAuth : .noToken
            }
        } catch let error as FetchError {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            backOff(until: error.retryAt, serverLimited: error.kind == .limited)
            signInExpired = error.kind == .expired
            connectionMessage = error.message
            waitingForKeychainAccess = false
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
            case .chooseProfile:
                needsClaudeCodeProfile = true
                clearCachedReading(state: needsUsageSetup ? .noToken : .needsAuth)
            case .limited:
                reading.state = snapshot == nil ? .failed(error.message) : .limited
            case .other:
                reading.state = snapshot == nil ? .failed(error.message) : .stale(error.message)
            }
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            backOff(until: nil)
            signInExpired = false
            let message = "ClawBar couldn’t reach Anthropic. Try again."
            connectionMessage = message
            waitingForKeychainAccess = false
            reading.state = snapshot == nil ? .failed(message) : .stale(message)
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

    func disconnect() {
        defaults.removeObject(forKey: credentialPreference)
        defaults.removeObject(forKey: profilePreference)
        usesClaudeCodeCredential = false
        connectionMessage = nil
        waitingForKeychainAccess = false
        needsClaudeCodeProfile = false
        signInExpired = false
        clearConnectionState()
        clearCachedReading(state: .noToken)
        onChange?()
    }

    private func clearConnectionState() {
        generation += 1 // An old in-flight response cannot restore a removed/replaced account.
        wakeRefreshPending = false
        isRefreshing = false
        retryAt = serverRetryAt.flatMap { $0 > clock() ? $0 : nil }
        failures = 0
        projectionHistory?.clear()
        notifier.reset()
    }

}
