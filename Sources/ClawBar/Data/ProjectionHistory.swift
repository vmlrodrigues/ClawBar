import Foundation

struct Projection {
    enum Outlook { case onTrack, mayRunOut, willRunOut }

    let ratePerDay: Double        // percentage points per day
    let projectedPercent: Int     // where the window is heading, at reset
    let daysRemaining: Double
    let outlook: Outlook
    let limitReachedAt: Date?     // nil unless the limit arrives before the reset
    var range: ClosedRange<Int>? = nil
    var usesPriorWeek = false
}

/// Keeps just enough history to project where the weekly window will land.
///
/// Deliberately its own file rather than reading `usage-log.jsonl`: that log is an
/// optional diagnostic toggle, and a feature should not silently stop working because
/// someone turned off logging.
@MainActor
final class ProjectionHistory {
    enum Kind { case session, weekly }

    private struct Sample: Codable {
        let t: Double        // epoch seconds
        let u: Double?       // weekly utilization, 0...1
        let reset: Double?   // weekly reset epoch
        // Session equivalents. Optional so histories written before session projections
        // existed still decode rather than being discarded.
        var su: Double?
        var sr: Double?

        func utilization(_ kind: Kind) -> Double? { kind == .weekly ? u : su }
        func reset(_ kind: Kind) -> Double? { kind == .weekly ? reset : sr }
    }

    private var samples: [Sample] = []
    private var latestObservation: Sample?
    private let url: URL

    private static let retention: TimeInterval = 8 * 86_400
    private static let minimumGap: TimeInterval = 10 * 60
    private static let week: TimeInterval = 7 * 86_400
    private static let maxRolloverGap: TimeInterval = 18 * 3_600
    static let freshnessInterval: TimeInterval = 5 * 60

    /// Below a day of history the estimator is untested and swings wildly — in the
    /// backtest it moved 17 points inside the first 2.5 days. Show nothing until then.
    private static let minimumElapsedDays = 1.0

    /// Measured on real data: the since-reset estimator's mean absolute error grew from
    /// 1.4 points at a two-day horizon to 6.3 points at four days — about 1.5 points per
    /// day projected. The confidence band is sized from that rather than a round number,
    /// so it widens honestly the further ahead it is guessing.
    private static let errorPointsPerDay = 1.5

    init(directory: URL = UsageLog.directory, accountKey: String? = nil) {
        let filename = accountKey.map { "projection-history-\($0).json" } ?? "projection-history.json"
        url = directory.appending(path: filename)
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([Sample].self, from: data) {
            samples = decoded
        }
    }

    func clear() {
        samples.removeAll()
        latestObservation = nil
        try? JSONEncoder().encode(samples).write(to: url, options: .atomic)
    }

    func record(_ snapshot: Snapshot) {
        guard snapshot.weekly != nil || snapshot.session != nil else { return }
        let sample = Sample(t: snapshot.fetchedAt.timeIntervalSince1970,
                            u: snapshot.weekly?.utilization,
                            reset: snapshot.weekly?.resetsAt.timeIntervalSince1970,
                            su: snapshot.session?.utilization,
                            sr: snapshot.session?.resetsAt.timeIntervalSince1970)
        latestObservation = sample

        // Keep every change, plus a heartbeat sample, but do not write on every poll.
        if let last = samples.last,
           last.u == sample.u,
           last.reset == sample.reset,
           last.sr == sample.sr,
           last.su == sample.su,
           sample.t - last.t < Self.minimumGap {
            return
        }

        samples.append(sample)
        let cutoff = sample.t - Self.retention
        samples.removeAll { $0.t < cutoff }
        try? JSONEncoder().encode(samples).write(to: url, options: .atomic)
    }

    /// The point the current total is measured from: the most recent time the counter
    /// went to zero, whether that was the weekly rollover or one of the mid-window
    /// resets Anthropic applies. Anchoring here means those resets need no special
    /// handling — they simply become the new starting line.
    private func readings(reset: Double, kind: Kind, through time: Double) -> [Sample] {
        var inWindow = samples.filter { s in
            guard let r = s.reset(kind), s.utilization(kind) != nil else { return false }
            return s.t < reset && s.t <= time && abs(r - reset) < 1
        }
        if let latestObservation, latestObservation.t == time, latestObservation.t < reset,
           latestObservation.t != inWindow.last?.t, latestObservation.utilization(kind) != nil,
           let latestReset = latestObservation.reset(kind), abs(latestReset - reset) < 1 {
            inWindow.append(latestObservation)
        }
        return inWindow
    }

    private func baselineIndex(in readings: [Sample], kind: Kind) -> Int {
        var index = 0
        for i in readings.indices.dropFirst() {
            guard let a = readings[i].utilization(kind),
                  let b = readings[i - 1].utilization(kind) else { continue }
            if (b - a) * 100 > 2.000_001 { index = i }
        }
        return index
    }

    private func priorWeeklyPace(reset: Double, first: Sample) -> (rate: Double, days: Double)? {
        let priorReset = reset - Self.week
        guard first.t >= priorReset else { return nil }
        let previous = readings(reset: priorReset, kind: .weekly, through: first.t)
        guard let start = previous.first, let end = previous.last,
              first.t - end.t <= Self.maxRolloverGap,
              baselineIndex(in: previous, kind: .weekly) == 0,
              let beginning = start.u, let ending = end.u,
              zip(previous, previous.dropFirst()).allSatisfy({ older, newer in
                  (0...Self.maxRolloverGap).contains(newer.t - older.t)
              }) else { return nil }
        let days = (end.t - start.t) / 86_400
        guard days >= Self.minimumElapsedDays else { return nil }
        // The unobserved time around the reset contributes no evidence.
        return (max(0, (ending - beginning) * 100) / days, days)
    }

    /// A session projection is only worth showing when it has something to say.
    ///
    /// Across 41 logged session windows the median peak was 8% and the highest ever 45%;
    /// none passed 50%. Displaying "projected 9%" every time would be pure furniture. It
    /// also over-predicts — 78% of backtested predictions came in high, mean +3.1 points,
    /// because session usage is front-loaded: a burst at the start, then a taper, so the
    /// early rate does not hold. Both problems disappear if it stays quiet until the
    /// projection is high enough to matter.
    static let sessionDisplayThreshold = 60

    func projection(for window: UsageWindow, kind: Kind = .weekly, now: Date = Date()) -> Projection? {
        guard window.resetsAt > now,
              let latest = latestObservation,
              let latestReset = latest.reset(kind),
              abs(latestReset - window.resetsAt.timeIntervalSince1970) < 1,
              latest.utilization(kind) == window.utilization,
              now.timeIntervalSince1970 - latest.t <= Self.freshnessInterval else { return nil }

        let inWindow = readings(reset: latestReset, kind: kind, through: latest.t)
        guard !inWindow.isEmpty else { return nil }
        let baseIndex = baselineIndex(in: inWindow, kind: kind)
        let base = inWindow[baseIndex]
        guard let baseUtilization = base.utilization(kind) else { return nil }

        let observedAt = Date(timeIntervalSince1970: latest.t)
        let elapsedDays = (latest.t - base.t) / 86_400
        // A five-hour window cannot wait a day for history; an hour is the equivalent
        // share of it.
        let minimumElapsed = kind == .weekly ? Self.minimumElapsedDays : 1.0 / 24
        let current = window.utilization * 100
        let consumed = max(0, current - baseUtilization * 100)
        let rate: Double
        let rateUncertainty: Double
        let usesPriorWeek: Bool
        if elapsedDays >= minimumElapsed {
            guard consumed > 0 else { return nil }
            rate = consumed / elapsedDays
            rateUncertainty = 1 / elapsedDays
            usesPriorWeek = false
        } else if kind == .weekly, baseIndex == 0, elapsedDays >= 0,
                  let prior = priorWeeklyPace(reset: latestReset, first: base) {
            // The new week gains weight over its first observed day.
            rate = prior.rate * (1 - elapsedDays) + consumed
            rateUncertainty = (1 - elapsedDays) / prior.days
                + (elapsedDays > 0 ? 1 + abs(rate - prior.rate) : 0)
            usesPriorWeek = true
        } else {
            return nil
        }
        let remainingDays = max(0, window.resetsAt.timeIntervalSince(observedAt)) / 86_400
        let projected = current + rate * remainingDays

        // Never claim more precision than the horizon supports.
        let margin = max(3, Self.errorPointsPerDay * remainingDays)
            + (kind == .weekly ? rateUncertainty * remainingDays : 0)
        let lower = max(current, projected - margin)
        let upper = projected + margin
        let outlook: Projection.Outlook
        if upper < 100 {
            outlook = .onTrack
        } else if lower > 100 {
            outlook = .willRunOut
        } else {
            outlook = .mayRunOut
        }

        var limitReachedAt: Date?
        if rate > 0, projected > 100, current < 100 {
            limitReachedAt = observedAt.addingTimeInterval((100 - current) / rate * 86_400)
        }

        guard projected.isFinite, lower >= 0, upper.isFinite,
              upper.rounded(.up) < Double(Int.max) else { return nil }
        let percent = Int(projected.rounded())
        if kind == .session, percent < Self.sessionDisplayThreshold { return nil }

        return Projection(ratePerDay: rate,
                          projectedPercent: percent,
                          daysRemaining: remainingDays,
                          outlook: outlook,
                          limitReachedAt: limitReachedAt,
                          range: kind == .weekly ? Int(lower.rounded(.down))...Int(upper.rounded(.up)) : nil,
                          usesPriorWeek: usesPriorWeek)
    }
}
