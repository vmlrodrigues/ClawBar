import Foundation

/// Decides *when* to poll. See DESIGN.md §2 — polling is gated on evidence of existing
/// Claude Code activity rather than a wall clock, because polls create usage.
@MainActor
final class PollScheduler {
    private var timer: DispatchSourceTimer?
    private(set) var scheduledDeadline: DispatchTime?
    private var timerGeneration = 0
    private var isSuspended = false
    private var scheduledRetryAt: Date?

    private let poll: () async -> Void
    var idleFor: () -> TimeInterval = { .infinity }
    var worstPercent: () -> Int = { 0 }
    var retryAt: () -> Date? = { nil }
    var canPoll: () -> Bool = { true }

    init(poll: @escaping () async -> Void) {
        self.poll = poll
    }

    /// `nil` means paused entirely — refresh on demand only.
    static func interval(idleFor: TimeInterval,
                         worstPercent: Int,
                         idleBehaviour: IdleBehaviour) -> TimeInterval? {
        if worstPercent >= 80 { return 60 }        // near a limit, stay current regardless
        if idleFor < 5 * 60 { return 60 }          // actively working
        if idleFor < 30 * 60 { return 5 * 60 }     // recently working
        return idleBehaviour.interval              // idle — user's call
    }

    var currentInterval: TimeInterval? {
        Self.interval(idleFor: idleFor(),
                      worstPercent: worstPercent(),
                      idleBehaviour: Preferences.shared.idleBehaviour)
    }

    /// Re-arms a one-shot timer at the currently appropriate interval. Called after each
    /// poll and whenever the inputs change (activity, preference, utilization).
    func reschedule(now: DispatchTime = .now(), wallTime: Date = Date()) {
        guard !isSuspended, canPoll(), let interval = currentInterval else {
            cancelTimer()
            return
        }
        let retry = retryAt()
        let deadline = now + max(interval, retry?.timeIntervalSince(wallTime) ?? 0)
        // Activity may advance a pending poll. A quieter tier must not keep pushing
        // it out. A changed retry deadline is different and can require a later poll.
        if let scheduledDeadline, scheduledRetryAt == retry, scheduledDeadline <= deadline { return }

        cancelTimer()
        scheduledRetryAt = retry
        let generation = timerGeneration

        let t = DispatchSource.makeTimerSource(queue: .main)
        // Generous leeway lets the OS coalesce this with other timers — the single
        // biggest power win available to a background menu bar app.
        t.schedule(deadline: deadline, leeway: .seconds(max(1, Int(interval / 4))))
        t.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.timerGeneration == generation else { return }
                self.cancelTimer()
                if let debug = self.onPoll { debug(interval) }
                await self.poll()
                self.reschedule()
            }
        }
        t.resume()
        timer = t
        scheduledDeadline = deadline
    }

    /// Set under CLAWBAR_DEBUG to observe the real cadence; nil otherwise.
    var onPoll: ((TimeInterval) -> Void)?

    func suspend() {
        isSuspended = true
        cancelTimer()
    }

    private func cancelTimer() {
        timerGeneration &+= 1
        timer?.cancel()
        timer = nil
        scheduledDeadline = nil
        scheduledRetryAt = nil
    }

    func resume() {
        isSuspended = false
        reschedule()
    }
}
