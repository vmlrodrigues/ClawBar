import Foundation

@MainActor
final class LimitResetConnection: ObservableObject {
    enum Status {
        case idle
        case checking
        case loaded([LimitResetOffer])
        case failed(String)
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var status: Status = .idle
    private var check: Task<Void, Never>?
    private var serverRetryAt = Date.distantPast

    init(previewOffers: [LimitResetOffer]? = nil) {
        isEnabled = CurrentBuild.isDevelopment && Preferences.shared.showsLimitResetOffers
        if let previewOffers {
            isEnabled = true
            status = .loaded(previewOffers)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard CurrentBuild.isDevelopment, isEnabled != enabled else { return }
        Preferences.shared.showsLimitResetOffers = enabled
        isEnabled = enabled
        if enabled {
            refresh()
        } else {
            check?.cancel()
            check = nil
            status = .idle
        }
    }

    // Called only by the opt-in toggle and explicit checks. The login Keychain item
    // can require permission each time, depending on what the user grants macOS.
    func refresh() {
        guard CurrentBuild.isDevelopment, isEnabled, check == nil else { return }
        guard Date() >= serverRetryAt else {
            status = .failed("Try again after \(clockTime(serverRetryAt)).")
            return
        }
        status = .checking
        check = Task {
            defer { if !Task.isCancelled { check = nil } }
            do {
                let grants = try await LimitResetClient.fetch()
                try Task.checkCancellation()
                status = .loaded(grants)
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? LimitResetClient.Failure
                status = .failed(failure?.message ?? "Couldn’t check Claude Code reset offers.")
                if let retry = failure?.retryAt { serverRetryAt = retry }
            }
        }
    }
}
