import SwiftUI
import Combine

struct WindowRow: View {
    let title: String
    let subtitle: String
    let utilization: Double?
    var projection: Projection?
    var showsRange = false
    @State private var showsForecastDetails = false

    private var percent: Int? { utilization.map { Int(($0 * 100).rounded()) } }
    private var forecastRange: ClosedRange<Int>? { showsRange ? projection?.range : nil }

    /// Enough for "projected 100%" at 9pt. A fixed box means the caret can be positioned
    /// exactly without measuring text.
    private static let labelWidth: CGFloat = 84

    /// Was 5, which read as a hairline — the fill level was hard to judge at a glance,
    /// which is the bar's only job, and the projection ghost at 30% opacity was close to
    /// invisible. 10 is roughly what macOS gives its own Battery and Storage meters and
    /// sits proportionate to the 12pt title beside it.
    ///
    /// Chosen by rendering 5, 6, 7, 8, 10, 12 and 16 at real width in the real colours
    /// rather than by argument. 16 is what a layout bug produced for a release, and it
    /// dominates the row — it looked good only next to 5.
    private static let barHeight: CGFloat = 10

    /// Space the bar gives up so the chevrons have somewhere to live.
    ///
    /// They sit outside the bar's right edge, in the popover's 14pt padding — which was
    /// sized when only one could appear. One needs 8.9pt and two need 12.7pt, so both fit
    /// and nobody noticed; three need 16.6pt and get clipped by the window edge. Widening
    /// the popover does not help, because the bar widens with it and the chevrons still
    /// start 3pt past a longer bar against the same padding.
    ///
    /// So the bar ends 6pt short instead, putting three chevrons 3.4pt inside the window
    /// edge. Applied to every row, projection or not: two bars of different lengths in one
    /// popover would look broken, and 6pt of 280 is not a meaningful loss of scale.
    private static let chevronGutter: CGFloat = 6

    /// Gap between the caret and its label, on whichever side the label lands.
    ///
    /// Named because the flip threshold has to know it. Placing the label at `x + 7` while
    /// testing whether `x + labelWidth` overruns the row makes the test 7pt too generous:
    /// the label then stays unflipped and hangs past the row's right edge instead. With the
    /// current 274pt row that band is a projected 67–69%, which is reachable.
    private static let caretGap: CGFloat = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Uniform weight. A "closest to limit" badge used to mark whichever
                // window had the higher percentage, but percentage cannot answer the
                // question that badge implied: across 845 logged readings it sat on the
                // session window 29% of the time, and that window had a median 1.6 hours
                // left to live while the weekly one it outranked had 5.3 days. Ranking
                // two windows of wildly different lifespans by percentage is backwards
                // exactly when it matters, so both the badge and the emphasis are gone.
                Image(systemName: title == "Current session" ? "clock" : title == "All models" ? "calendar" : "wallet.bifold")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Text(percent.map { "\($0)% used" } ?? "—")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(percent.map { Health.of($0).swiftUIColor } ?? .secondary)
                    .help("""
                          Claude's Usage panel may differ because of reading times or \
                          precision. This shows the percentage reported by Anthropic.
                          """)
            }

            if utilization != nil {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.18))
                        // Where the bar is heading, drawn under the solid fill so the two read
                        // as one continuous quantity rather than two separate marks.
                        if let projection {
                            // Coloured by the *outlook*, not by current health. The solid fill
                            // says where you are; this says where you are going, and those can
                            // disagree — 45% now heading to 90% is a fine present and a bad
                            // future. Inheriting the current colour hid exactly that case.
                            let colour = projectionColour(projection.outlook)
                            let reach = position(projection.projectedPercent, in: geo.size.width)
                            let start = forecastRange.map { position($0.lowerBound, in: geo.size.width) } ?? 0
                            let end = forecastRange.map { position($0.upperBound, in: geo.size.width) } ?? reach
                            Capsule().fill(colour.opacity(0.30)).frame(width: max(0, end - start))
                                .offset(x: start)
                            // A solid cap marking where the projection lands — but only while
                            // it lands somewhere on the bar. Past 100% `reach` is clamped to
                            // the full width, so the cap would sit on the right edge claiming
                            // the projection ends there when it does not. That is the caret's
                            // old bug wearing a different shape, and the caret was dropped for
                            // it; the chevrons already say "past the end", and they say it
                            // without pointing at a number that is not the answer.
                            if projection.projectedPercent <= 100 {
                                Capsule()
                                    .fill(colour.opacity(0.9))
                                    .frame(width: 2)
                                    .offset(x: max(0, reach - 2))
                            }
                        }
                        if let utilization, let percent {
                            Capsule()
                                .fill(Health.of(percent).swiftUIColor)
                                .frame(width: utilization > 0 ? max(3, geo.size.width * min(1, utilization)) : 0)
                        }
                    }
                    // Chevrons as an *overlay*, not a sibling in the ZStack.
                    //
                    // Inside the stack they sized it: 13pt bold glyphs made the ZStack 16pt
                    // tall, and the Capsules — which carry no height of their own — grew to
                    // fill it. `.frame(height: 5)` binds the GeometryReader, not the content,
                    // so the bar silently swelled to 16pt whenever a projection went past 100%
                    // and pressed down into the label beneath it. An overlay is measured
                    // against its parent and cannot resize it, so the glyphs overhang the
                    // bar's band without moving anything.
                    //
                    // Past 100% the fill saturates and stops carrying information — 105% and
                    // 200% drew an identical bar. These sit *outside* the right edge, in the
                    // popover's padding, which reads as "off the end of the scale" and costs
                    // the bar no width. Rescaling instead would make a full bar mean different
                    // things at different times.
                    .overlay(alignment: .leading) {
                        if let projection, let over = overflow(for: projection) {
                            let count = over >= 75 ? 3 : (over >= 25 ? 2 : 1)
                            HStack(spacing: -2) {
                                ForEach(0..<count, id: \.self) { _ in
                                    Text("›").font(.system(size: 13, weight: .bold))
                                }
                            }
                            .foregroundStyle(projectionColour(projection.outlook))
                            .accessibilityHidden(true)
                            .fixedSize()
                            .offset(x: geo.size.width + 3)
                        }
                    }
                }
                .frame(height: Self.barHeight)
                .padding(.trailing, Self.chevronGutter)
                .accessibilityHidden(true)
            }

            // A caret sitting directly under the projected point, so the number is
            // anchored to the place it refers to instead of floating at the margin.
            // Off the scale: the caret would point at the clamped position, indicating
            // 100% while the label says 200%. A pointer that cannot reach its target
            // should not pretend to — the chevrons carry the meaning instead, and the
            // label right-aligns beneath them.
            if let projection, let range = forecastRange {
                forecastSummary(projection, range: range)
            } else if let projection, projection.projectedPercent > 100 {
                Text("projected \(projection.projectedPercent)%")
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(projectionColour(projection.outlook))
                    // Flush right, lining up with the percentage directly above it. It
                    // deliberately does NOT take the chevron gutter: the chevrons are one
                    // row up and this label cannot reach them, so insetting it would only
                    // reintroduce the arbitrary float that flush-right was fixing.
                    .padding(.top, 3)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(projectionDetail(projection))
            } else if let projection {
                GeometryReader { geo in
                    let fraction = min(1, Double(projection.projectedPercent) / 100)
                    let x = geo.size.width * fraction
                    // Near the right edge there is no room for the label, so it moves to
                    // the other side of the caret. Clamping the whole group instead would
                    // slide the caret off the point it exists to indicate — which for a
                    // pointer is worse than useless.
                    let flip = x + Self.caretGap + Self.labelWidth > geo.size.width
                    ZStack(alignment: .topLeading) {
                        Text("▲")
                            .font(.system(size: 7))
                            .accessibilityHidden(true)
                            .offset(x: max(0, x - 3))
                        Text("projected \(projection.projectedPercent)%")
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .frame(width: Self.labelWidth, alignment: flip ? .trailing : .leading)
                            // Symmetric about the caret, which occupies x-3 to x+4. An
                            // earlier 3pt flipped offset put the label's right edge exactly
                            // on the caret's left edge, so the glyph collided with the "%".
                            .offset(x: flip ? x - Self.labelWidth - Self.caretGap
                                            : x + Self.caretGap)
                    }
                    .foregroundStyle(projectionColour(projection.outlook))
                    .help(projectionDetail(projection))
                }
                .frame(height: 12)
                .padding(.trailing, Self.chevronGutter)
            }

            if projection?.usesPriorWeek == true {
                Text("Based on recent history")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private func position(_ percent: Int, in width: CGFloat) -> CGFloat {
        width * min(1, max(0, Double(percent) / 100))
    }

    private func overflow(for projection: Projection) -> Int? {
        let endpoint = forecastRange?.upperBound ?? projection.projectedPercent
        return endpoint > 100 ? endpoint - 100 : nil
    }

    private func forecastSummary(_ projection: Projection, range: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Projected \(projection.projectedPercent)%")
                    .fontWeight(.medium)
                    .foregroundStyle(projectionColour(projection.outlook))
                Spacer(minLength: 4)
                Text("Range \(range.lowerBound)–\(range.upperBound)%")
                    .foregroundStyle(.secondary)
                Button {
                    showsForecastDetails.toggle()
                } label: {
                    Image(systemName: showsForecastDetails ? "info.circle.fill" : "info.circle")
                        .frame(minWidth: 20, minHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsForecastDetails ? "Hide forecast explanation" : "Show forecast explanation")
                .help("About this forecast")
            }
            .font(.system(size: 11))
            .monospacedDigit()
            if showsForecastDetails {
                Text(projectionDetail(projection))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The date the limit arrives is the actionable fact, but it does not fit the slot —
    /// so it lives in the tooltip alongside the rate the projection was built from.
    private func projectionDetail(_ p: Projection) -> String {
        var lines = [String(format: p.usesPriorWeek
                            ? "Estimated pace of %.1f points/day using recent weekly history."
                            : "Projected from %.1f points/day since the counter last reset.", p.ratePerDay)]
        if p.range != nil {
            lines.append("The range allows for changes in pace and measurement precision.")
        }
        if let at = p.limitReachedAt {
            let f = DateFormatter()
            // The template supplies the connector too — "at" in English, "à" in French, none
            // in Japanese. The literal `'at'` this replaces stayed English in every locale.
            f.dateFormat = DateFormatter.dateFormat(
                fromTemplate: "EEEdMMMjm", options: 0, locale: .current)
            lines.append("At this rate the limit arrives \(f.string(from: at)).")
        }
        switch p.outlook {
        case .onTrack:    lines.append("On track to finish the window under the limit.")
        case .mayRunOut:  lines.append("Close enough to the limit that it could go either way.")
        case .willRunOut: lines.append("Heading over the limit before the window resets.")
        }
        lines.append("An estimate assuming similar usage, not a guaranteed outcome.")
        return lines.joined(separator: "\n")
    }

    private func projectionColour(_ outlook: Projection.Outlook) -> Color {
        switch outlook {
        case .onTrack:    return .secondary
        case .mayRunOut:  return .orange
        case .willRunOut: return .red
        }
    }
}

struct PopoverView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var prefs = Preferences.shared

    var openSettings: () -> Void
    var openOnboarding: () -> Void
    var showsRangeOverride: Bool?
    var showsVersion = true

    /// Ticks the countdown labels without doing any network work.
    @State private var now = Date()
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// Both halves earn their place: the named time answers "when can I plan for", the
    /// countdown answers "how long must I wait". Neither substitutes for the other.
    private func resetLine(_ window: UsageWindow?, cachedAt: Date?) -> String {
        guard let window else { return "Unavailable in the latest reading" }
        guard window.resetsAt > now else { return "Window ended · awaiting a new reading" }
        let reset = "Resets \(resetDescription(window.resetsAt, relativeTo: now))"
                  + " · in \(shortDuration(window.resetsAt.timeIntervalSince(now)))"
        if let cachedAt { return "\(reset)\nLast checked \(resetDescription(cachedAt, relativeTo: now))" }
        return reset
    }

    /// Old enough that it could visibly disagree with Claude's own panel — usage from
    /// claude.ai or the desktop app is invisible until the next refresh.
    private var isStale: Bool {
        guard let fetched = model.snapshot?.fetchedAt else { return false }
        return now.timeIntervalSince(fetched) > ProjectionHistory.freshnessInterval || windowEnded
    }

    private var windowEnded: Bool {
        [model.snapshot?.session, model.snapshot?.weekly].compactMap { $0 }
            .contains { $0.resetsAt <= now }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                if model.needsUsageSetup || model.state == .noToken {
                    setupPrompt
                } else {
                    banners
                    if model.snapshot != nil {
                        windows
                    } else if model.state == .loading {
                        Text("Checking Claude usage…")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            if model.snapshot != nil {
                Divider()
                LimitResetRow(offers: model.resetOffers, now: now,
                              lastCheckedAt: model.staleResetOffersCheckedAt)
            }
            // Always reachable. Previously this sat inside the `else`, which left
            // Settings — and therefore the keyboard shortcut — completely unreachable
            // until a token had been entered.
            Divider()
            footer
        }
        .frame(width: 330)
        .onReceive(ticker) { now = $0 }
    }

    private var header: some View {
        HStack(spacing: 9) {
            ClawBarMark()
            VStack(alignment: .leading, spacing: 1) {
                Text(CurrentBuild.displayName).font(.system(size: 14, weight: .semibold))
                Text("Claude usage").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button { Task { await model.refresh(onDemand: true) } } label: {
                Group {
                    if model.isRefreshing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Refresh usage")
            .accessibilityValue(model.isRefreshing ? "Refreshing" : "")
            .disabled(model.isRefreshing || model.isSigningIn || model.isSigningOut || !model.hasConnection
                      || (model.manualRefreshAt.map { $0 > now } ?? false))
            .help("Refresh usage")
        }
        .padding(14)
    }

    private var setupPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in through your browser to show your Claude usage.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Sign In with Claude…", action: openOnboarding)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private var banners: some View {
        switch model.state {
        case .needsAuth:
            banner(model.connectionMessage ?? ClaudeSession.endedMessage, "exclamationmark.triangle.fill", .orange)
        case .limited:
            banner("Claude is limiting refreshes. Showing the last reading.", "hand.raised.fill", .orange)
        case .stale(let why):
            banner(why, "wifi.exclamationmark", .orange)
                .help(why)
        case .failed(let why):
            banner(model.connectionMessage ?? why,
                   "xmark.octagon.fill", .red)
                .help(why)
        default:
            if isStale {
                banner(windowEnded ? "A usage window ended. Refresh for current usage."
                       : "Reading is over 5 minutes old. Refresh for current usage.",
                       "clock.badge.exclamationmark", .orange)
            }
        }
        if model.needsReconnect {
            Button("Sign In Again…", action: openOnboarding)
                .controlSize(.small)
                .disabled(model.isSigningOut)
        }
        if model.state != .needsAuth, let retry = model.retryAt, retry > now {
            Text("Next attempt after \(clockTime(retry))")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    private func banner(_ text: String, _ symbol: String, _ colour: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 11))
            .foregroundStyle(colour)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var windows: some View {
        let snapshot = model.snapshot
        return VStack(alignment: .leading, spacing: 14) {
            // The session projection is usually nil by design — it appears only when
            // heading somewhere worth knowing about. See sessionDisplayThreshold.
            WindowRow(title: "Current session",
                      subtitle: snapshot?.sessionNotStarted == true
                          ? "Starts with your first message"
                          : resetLine(snapshot?.session, cachedAt: model.staleUsageCheckedAt(.session)),
                      utilization: snapshot?.sessionUtilization,
                      projection: model.sessionProjection)
            Divider()
            WindowRow(title: "All models",
                      subtitle: resetLine(snapshot?.weekly, cachedAt: model.staleUsageCheckedAt(.weekly)),
                      utilization: snapshot?.weekly?.utilization,
                      projection: model.weeklyProjection,
                      showsRange: showsRangeOverride ?? prefs.showsWeeklyForecastRange)

            // Only meaningful once credits are actually being consumed; the official
            // panel shows no meter at zero either.
            if let credits = snapshot?.credits, credits.utilization > 0 {
                Divider()
                WindowRow(title: "Usage credits",
                          subtitle: credits.resetsAt.map { "Resets \(resetDescription($0, relativeTo: now))" } ?? "Extra usage",
                          utilization: credits.utilization)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // Low-value but zero-cost: worth having to hand when reporting a bug, or to
            // confirm an update actually landed.
            if showsVersion {
                Text(bundleVersionString())
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("Version and build number. The build number is what Sparkle compares when checking for updates.")
            }
            Spacer()
            if let snapshot = model.snapshot {
                HStack(spacing: 5) {
                    let fresh = model.state == .ok && !isStale && !model.hasCachedUsage && model.staleResetOffersCheckedAt == nil
                    Circle().fill(fresh ? Color.green : Color.orange)
                        .frame(width: 5, height: 5)
                    Text(now.timeIntervalSince(snapshot.fetchedAt) < 60 ? "Updated just now" : "Updated \(shortDuration(now.timeIntervalSince(snapshot.fetchedAt))) ago")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }

            Button { openSettings() } label: {
                Image(systemName: "gearshape")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Settings").help("Settings")

            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "power")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Quit ClawBar").help("Quit ClawBar")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}
