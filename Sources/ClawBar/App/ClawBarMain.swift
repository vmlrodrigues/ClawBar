import AppKit
import SwiftUI
import Carbon.HIToolbox
import UserNotifications

enum Retainer {
    @MainActor static var delegate: AppDelegate?
}

/// Completion flag for the --projection probe's runloop pump.
final class Finished: @unchecked Sendable {
    var flag = false
}

@main
enum ClawBarMain {
    static func main() {
        // `--render-onboarding` draws the first-run window. Pair with
        // CLAWBAR_FAKE_NO_CLAUDE=1 to see the branch for someone who only uses Claude
        // Desktop, which is otherwise unreachable on a development machine.
        if let i = CommandLine.arguments.firstIndex(of: "--render-onboarding") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-onboarding.png"
            MainActor.assumeIsolated {
                let renderer = ImageRenderer(
                    content: OnboardingView(onStored: {}, onCancel: {})
                        .environment(\.colorScheme, .dark)
                        .background(Color.black)
                )
                renderer.scale = 2
                if let image = renderer.nsImage,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else { print("render failed") }
            }
            exit(0)
        }

        // Escape cannot be synthesised without Accessibility permission, but
        // `cancelOperation(_:)` is exactly what the key invokes — so calling it directly
        // exercises the real override rather than a reimplementation.
        if CommandLine.arguments.contains("--test-escape") {
            MainActor.assumeIsolated {
                let window = EscapeClosableWindow(contentViewController: NSViewController())
                window.styleMask = [.titled, .closable]
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
                let before = window.isVisible
                window.cancelOperation(nil)          // what pressing Escape does
                let after = window.isVisible
                print("  visible before : \(before)")
                print("  visible after  : \(after)")
                print(before && !after
                      ? "  PASS — Escape closes the window"
                      : "  FAIL — window did not close")

                // A plain NSWindow must be unaffected, or the result above proves nothing.
                let plain = NSWindow(contentViewController: NSViewController())
                plain.styleMask = [.titled, .closable]
                plain.isReleasedWhenClosed = false
                plain.makeKeyAndOrderFront(nil)
                plain.cancelOperation(nil)
                print(plain.isVisible
                      ? "  PASS — a plain NSWindow ignores it, so the subclass is doing the work"
                      : "  FAIL — plain window closed too; the test proves nothing")
            }
            exit(0)
        }

        // Reset labels change shape by distance, and only one branch is reachable at any
        // given moment. This exercises all of them.
        if CommandLine.arguments.contains("--dates") {
            let now = Date()
            let cases: [(String, TimeInterval)] = [
                ("in 2 hours", 7_200),
                ("later today", 28_800),
                ("after midnight", 50_400),
                ("in 3 days", 259_200),
                ("in 6 days", 518_400),
                ("in 9 days", 777_600),
            ]
            for (label, offset) in cases {
                let date = now.addingTimeInterval(offset)
                let when = resetDescription(date, relativeTo: now)
                let howLong = shortDuration(offset)
                print("  \(label.padding(toLength: 15, withPad: " ", startingAt: 0))-> resets \(when) · in \(howLong)")
            }
            exit(0)
        }

        // Host the real Settings view offscreen so AppKit controls render.
        if let i = CommandLine.arguments.firstIndex(of: "--render-settings") {
            let args = CommandLine.arguments
            let path = i + 1 < args.count ? args[i + 1] : "/tmp/clawbar-settings.png"
            MainActor.assumeIsolated {
                let pane: SettingsView.Pane
                if args.contains("--menu-bar") { pane = .menuBar }
                else if args.contains("--alerts") { pane = .alerts }
                else if args.contains("--privacy") { pane = .privacy }
                else if args.contains("--about") { pane = .about }
                else { pane = .general }
                NSApplication.shared.setActivationPolicy(.prohibited)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: SettingsView.preferredSize),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
                let body = SettingsView(model: .preview(snapshot: nil, state: .ok),
                                        resetConnection: LimitResetConnection(), updater: UpdaterController(),
                                        initialPane: pane, rendersPreview: true, onReplaceToken: {})
                    .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: body)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    print("render failed")
                    exit(1)
                }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]),
                      (try? png.write(to: URL(fileURLWithPath: path))) != nil else {
                    print("render failed")
                    exit(1)
                }
                print("wrote \(path)")
            }
            exit(0)
        }

        // `--test-hotkeys` proves two global shortcuts can be registered at once — the whole
        // point of HotKeyCenter holding a dictionary rather than one ref. Otherwise this is
        // only checkable by pressing the keys, and synthesising a keypress needs the
        // Accessibility permission the Carbon route exists to avoid.
        //
        // Uses throwaway combinations, not the real defaults: an installed ClawBar already
        // owns ⌃⌥⌘U and ⌃⌥⌘P, so testing with those would report a failure that is really
        // the feature working in the other process.
        if CommandLine.arguments.contains("--test-hotkeys") {
            MainActor.assumeIsolated {
                let centre = HotKeyCenter.shared
                let one = (code: kVK_ANSI_1, mods: Int(controlKey | optionKey | shiftKey | cmdKey))
                let two = (code: kVK_ANSI_2, mods: Int(controlKey | optionKey | shiftKey | cmdKey))

                let a = centre.register(.cycleBarMode, keyCode: one.code, carbonModifiers: one.mods)
                let b = centre.register(.showPopover, keyCode: two.code, carbonModifiers: two.mods)
                print("  \(HotKeyFormatting.display(keyCode: one.code, carbonModifiers: one.mods)) -> cycleBarMode   registered: \(a)")
                print("  \(HotKeyFormatting.display(keyCode: two.code, carbonModifiers: two.mods)) -> showPopover    registered: \(b)")
                print(a && b && centre.isRegistered(.cycleBarMode) && centre.isRegistered(.showPopover)
                      ? "  PASS — both live at once"
                      : "  FAIL — registering the second evicted the first")

                // Disabling one must leave the other alone.
                centre.unregister(.cycleBarMode)
                print(!centre.isRegistered(.cycleBarMode) && centre.isRegistered(.showPopover)
                      ? "  PASS — unregistering one leaves the other"
                      : "  FAIL — unregister hit the wrong hotkey")

                // The duplicate the recorder must refuse. Carbon rejects it, but only with
                // an OSStatus that Settings would otherwise attribute to another app.
                let dup = centre.register(.cycleBarMode, keyCode: two.code, carbonModifiers: two.mods)
                print(dup
                      ? "  NOTE — Carbon allowed the same combination twice"
                      : "  PASS — Carbon refuses a duplicate, so ShortcutRecorder rejects it first")

                // Clear, then bind the *same* combination again. Reported as failing in the
                // UI, which turned out to be a stale label rather than a failed
                // registration — but the underlying release-and-reclaim is worth asserting,
                // because if Carbon did hold the combination the message would be right.
                centre.unregister(.showPopover)
                let reclaimed = centre.register(.showPopover, keyCode: two.code, carbonModifiers: two.mods)
                print(reclaimed
                      ? "  PASS — a cleared combination can be bound again immediately"
                      : "  FAIL — Carbon still holds it after unregister")
            }
            exit(0)
        }

        // Same string Settings shows, so it can be checked without opening the window.
        if CommandLine.arguments.contains("--version") {
            print("ClawBar \(bundleVersionString())")
            exit(0)
        }

        // `--test-notifications` drives the real Notifier through a scripted sequence of
        // utilisations. Threshold alerts are otherwise untestable: you cannot burn to 80%
        // of a weekly window on demand, and waiting for it exercises exactly one path
        // once. This walks every branch — first crossing, latch, hysteresis release,
        // re-fire, higher thresholds, and the window reset that clears the latches.
        if CommandLine.arguments.contains("--test-notifications") {
            let done = Finished()
            Task { @MainActor in
                let notifier = Notifier()
                let status = await notifier.authorizationStatus()
                let name: String
                switch status {
                case .authorized:    name = "authorized"
                case .denied:        name = "DENIED — nothing will appear"
                case .notDetermined: name = "notDetermined — never prompted"
                case .provisional:   name = "provisional (quiet delivery)"
                case .ephemeral:     name = "ephemeral"
                @unknown default:    name = "unknown"
                }
                print("authorisation: \(name)\n")

                let weekA = Date().addingTimeInterval(3 * 86_400)
                let weekB = Date().addingTimeInterval(10 * 86_400)   // a different window
                // (weekly %, reset, what should fire, why)
                let script: [(Int, Date, [String], String)] = [
                    (60, weekA, [],              "below every threshold — 60% is now silent"),
                    (85, weekA, ["weekly/80"],   "crosses 80"),
                    (90, weekA, [],              "still above 80 — latched, must not repeat"),
                    (77, weekA, [],              "dipped but within hysteresis (>75) — still latched"),
                    (74, weekA, [],              "dropped >5 below 80 — releases the latch"),
                    (85, weekA, ["weekly/80"],   "crosses 80 again after release"),
                    (96, weekA, ["weekly/95"],   "crosses 95; 80 stays latched"),
                    (85, weekB, ["weekly/80"],   "new window — latches cleared, 80 fires again"),
                ]

                var failures = 0
                for (percent, reset, expected, why) in script {
                    let snapshot = Snapshot(
                        session: nil,
                        weekly: UsageWindow(utilization: Double(percent) / 100,
                                            resetsAt: reset, status: "allowed"),
                        overage: nil, representative: "", fallbackPercentage: nil,
                        fetchedAt: Date())
                    let fired = notifier.evaluate(snapshot)
                    let ok = fired == expected
                    if !ok { failures += 1 }
                    print(String(format: "  %@ %3d%%  fired %-14@ expected %-14@ %@",
                                 ok ? "PASS" : "FAIL", percent,
                                 (fired.isEmpty ? "—" : fired.joined(separator: ",")) as NSString,
                                 (expected.isEmpty ? "—" : expected.joined(separator: ",")) as NSString,
                                 why as NSString))
                }
                print("\n\(script.count - failures)/\(script.count) passed")
                if status == .authorized {
                    print("4 notifications should have appeared in Notification Centre.")

                    // Exercise the clear that opening the popover performs. Worth asserting
                    // rather than assuming: the alternative is opening Notification Centre
                    // and counting by eye, which is how a silently broken clear survives.
                    // Poll rather than sleep a fixed interval. Delivery is asynchronous and
                    // not quick: a flat 700ms caught one of four notifications on the first
                    // run and none on the next two, so the check reported INCONCLUSIVE and
                    // asserted nothing. A test that usually declines to test is not a gate.
                    let centre = UNUserNotificationCenter.current()
                    var before = 0
                    for _ in 0..<25 {                       // up to ~5s
                        before = await centre.deliveredNotifications().count
                        if before > 0 { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    centre.removeAllDeliveredNotifications()
                    var after = before
                    for _ in 0..<15 {                       // removal is async too
                        after = await centre.deliveredNotifications().count
                        if after == 0 { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    print("\ndelivered before clear: \(before)   after: \(after)")
                    print(before > 0 && after == 0
                          ? "PASS — opening the popover clears them"
                          : (before == 0 ? "INCONCLUSIVE — nothing was delivered to clear"
                                         : "FAIL — \(after) still present"))
                }
                done.flag = true
            }
            while !done.flag { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            exit(0)
        }

        // `--render-bands` draws the health bands at their boundaries, so the colour
        // spec can be seen rather than read off constants.
        if let i = CommandLine.arguments.firstIndex(of: "--render-bands") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-bands.png"
            MainActor.assumeIsolated {
                let reset = Date().addingTimeInterval(3 * 3600)
                let points: [(Int, String)] = [
                    (51, "normal — was orange before 0.5.0"),
                    (79, "normal — last point"),
                    (80, "warning begins; also the poll-interval floor"),
                    (94, "warning — last point"),
                    (95, "critical begins; notification fires"),
                    (99, "critical"),
                ]
                let sheet = VStack(alignment: .leading, spacing: 18) {
                    ForEach(points, id: \.0) { percent, note in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(percent)%  \(note)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tint)
                            WindowRow(title: "Current session",
                                      subtitle: "resets 22:30 · in 3h",
                                      window: UsageWindow(utilization: Double(percent) / 100,
                                                          resetsAt: reset, status: "allowed"))
                        }
                    }
                }
                .padding(20)
                .frame(width: 308)
                .environment(\.colorScheme, .dark)
                .background(Color.black)

                let renderer = ImageRenderer(content: sheet)
                renderer.scale = 2
                if let image = renderer.nsImage,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else { print("render failed") }
            }
            exit(0)
        }

        // `--render-menubar` draws the status item for the README, through the *real*
        // rendering path — `barSegments` + `attributedBar`, the same two functions the
        // live app calls. The README used to depict the bar as `🕐 7% · 28m`, and an
        // emoji clock face is not what an SF Symbol looks like: wrong colour, wrong
        // weight, wrong shape, and it renders differently on every platform reading the
        // page. Drawing it from the app's own code is the only version that cannot drift.
        if let i = CommandLine.arguments.firstIndex(of: "--render-menubar") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-menubar.png"
            let dark = CommandLine.arguments.contains("--dark")
            MainActor.assumeIsolated {
                let now = Date()
                func window(_ percent: Int, _ resetIn: TimeInterval) -> UsageWindow {
                    UsageWindow(utilization: Double(percent) / 100,
                                resetsAt: now.addingTimeInterval(resetIn), status: "allowed")
                }
                func shot(session: Int, weekly: Int) -> Snapshot {
                    Snapshot(session: window(session, 28 * 60),
                             weekly: window(weekly, 6 * 86_400 + 4 * 3_600),
                             overage: nil, representative: "", fallbackPercentage: nil,
                             fetchedAt: now)
                }

                let rows: [(Snapshot, BarMode, BarFormat, String)] = [
                    (shot(session:  7, weekly: 20), .session, .percentTime, "Session — the default"),
                    (shot(session:  7, weekly: 20), .weekly,  .percentTime, "Weekly"),
                    (shot(session:  7, weekly: 20), .both,    .percent,     "Both windows at once"),
                    (shot(session: 82, weekly: 20), .session, .percentTime, "80% — warning"),
                    (shot(session: 96, weekly: 20), .session, .percentTime, "95% — critical"),
                ]

                let captionFont = NSFont.systemFont(ofSize: 11.5)
                let pad: CGFloat = 20, rowH: CGFloat = 32, pillH: CGFloat = 22, gap: CGFloat = 16
                var png: Data?

                // labelColor resolves at draw time, and SymbolCache bakes it into the glyph
                // image — so measuring and drawing must both happen under the appearance
                // being rendered, or the light sheet gets dark-mode glyphs.
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                appearance?.performAsCurrentDrawingAppearance {
                    let bars = rows.map {
                        attributedBar(barSegments($0.0, mode: $0.1, format: $0.2, now: now), suffix: "")
                    }
                    let pillW = (bars.map { $0.size().width }.max() ?? 80) + 26
                    let capW = rows.map {
                        ($0.3 as NSString).size(withAttributes: [.font: captionFont]).width
                    }.max() ?? 120
                    let width = (pad * 2 + pillW + gap + capW).rounded(.up)
                    let height = pad * 2 + CGFloat(rows.count) * rowH

                    // 3×, not the usual 2×: this is displayed in a README at roughly twice
                    // its logical size, so 2× would land under retina density and look soft.
                    let scale: CGFloat = 3
                    guard let rep = NSBitmapImageRep(
                        bitmapDataPlanes: nil,
                        pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                    ) else { return }
                    rep.size = NSSize(width: width, height: height)

                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

                    (dark ? NSColor(white: 0.11, alpha: 1) : NSColor.white).setFill()
                    NSRect(x: 0, y: 0, width: width, height: height).fill()

                    for (index, bar) in bars.enumerated() {
                        let top = height - pad - CGFloat(index) * rowH
                        let pill = NSRect(x: pad, y: top - (rowH + pillH) / 2, width: pillW, height: pillH)
                        // Approximates the menu bar's own plate, so the item is seen in
                        // something like its real surroundings rather than floating.
                        (dark ? NSColor(white: 0.22, alpha: 1) : NSColor(white: 0.90, alpha: 1)).setFill()
                        NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()

                        let size = bar.size()
                        bar.draw(at: NSPoint(x: pill.minX + 13, y: pill.midY - size.height / 2))

                        let caption = rows[index].3 as NSString
                        let cs = caption.size(withAttributes: [.font: captionFont])
                        caption.draw(at: NSPoint(x: pill.maxX + gap, y: pill.midY - cs.height / 2),
                                     withAttributes: [.font: captionFont,
                                                      .foregroundColor: NSColor.secondaryLabelColor])
                    }

                    NSGraphicsContext.restoreGraphicsState()
                    png = rep.representation(using: .png, properties: [:])
                }

                if let png {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else { print("render failed") }
            }
            exit(0)
        }

        // `--render-windows` draws the two popover rows as a user actually sees them, for
        // the README. Distinct from `--render-states`, which is a diagnostic sheet covering
        // every projection case at once and is far too much for a front page.
        //
        // It stops short of the whole popover because `--render-popover` cannot draw the
        // segmented controls (ImageRenderer will not render AppKit-backed Pickers — they
        // come out as yellow blocks). The rows are the part worth showing anyway.
        if let i = CommandLine.arguments.firstIndex(of: "--render-windows") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-windows.png"
            let dark = CommandLine.arguments.contains("--dark")
            MainActor.assumeIsolated {
                let now = Date()
                // Deliberately the ordinary case, not a dramatic one: a quiet session
                // window with no projection (it is suppressed below 60%, see §10) and a
                // weekly window heading somewhere worth knowing about.
                let sheet = VStack(alignment: .leading, spacing: 18) {
                    WindowRow(title: "Current session",
                              subtitle: "resets \(clockTime(now.addingTimeInterval(28 * 60))) · in 28m",
                              window: UsageWindow(utilization: 0.07,
                                                  resetsAt: now.addingTimeInterval(28 * 60),
                                                  status: "allowed"))
                    WindowRow(title: "All models",
                              subtitle: "resets \(clockTime(now.addingTimeInterval(4.7 * 86_400))) · in 4d 16h",
                              window: UsageWindow(utilization: 0.45,
                                                  resetsAt: now.addingTimeInterval(4.7 * 86_400),
                                                  status: "allowed"),
                              projection: Projection(ratePerDay: 9.6,
                                                     projectedPercent: 90,
                                                     daysRemaining: 4.7,
                                                     outlook: .mayRunOut,
                                                     limitReachedAt: nil))
                }
                .padding(20)
                .frame(width: 308)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color.black : Color.white)

                let renderer = ImageRenderer(content: sheet)
                renderer.scale = 3
                if let image = renderer.nsImage,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else { print("render failed") }
            }
            exit(0)
        }

        // `--render-states` draws the projection across its range, including the cases
        // real data will not produce on demand: near the limit, and over it.
        if let i = CommandLine.arguments.firstIndex(of: "--render-states") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-states.png"
            let done = Finished()
            MainActor.assumeIsolated {
                let reset = Date().addingTimeInterval(4.7 * 86_400)
                // (current, projected, label) — chosen to exercise each health colour
                // and each outlook.
                let cases: [(Int, Int, String)] = [
                    (20, 61, "on track"),
                    (45, 90, "may run out"),
                    (60, 99, "right on the line"),
                    (85, 110, "over the limit — one chevron"),
                    (85, 140, "well over — two"),
                    (85, 200, "double — three"),
                ]
                let sheet = VStack(alignment: .leading, spacing: 26) {
                    ForEach(cases, id: \.1) { current, projected, note in
                        VStack(alignment: .leading, spacing: 7) {
                            Text("\(current)% now → \(projected)% projected — \(note)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.tint)
                            WindowRow(
                                title: "All models",
                                subtitle: "resets 05:00 · in 4d 16h",
                                window: UsageWindow(utilization: Double(current) / 100,
                                                    resetsAt: reset, status: "allowed"),
                                projection: Projection(
                                    ratePerDay: 8.3,
                                    projectedPercent: projected,
                                    daysRemaining: 4.7,
                                    outlook: projected > 105 ? .willRunOut
                                           : (projected > 85 ? .mayRunOut : .onTrack),
                                    limitReachedAt: projected > 100 ? reset.addingTimeInterval(-86_400) : nil))
                        }
                    }
                }
                .padding(20)
                .frame(width: 308)
                .environment(\.colorScheme, .dark)
                .background(Color.black)

                let renderer = ImageRenderer(content: sheet)
                renderer.scale = 2
                if let image = renderer.nsImage,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else { print("render failed") }
                done.flag = true
            }
            exit(0)
        }

        // `--render-popover` draws the real popover offscreen, so UI can be checked
        // without Screen Recording permission — which a headless build machine also
        // lacks. Run it from dist/ClawBar.app, never .build (see DESIGN.md §10).
        if let i = CommandLine.arguments.firstIndex(of: "--render-popover") {
            let path = i + 1 < CommandLine.arguments.count
                ? CommandLine.arguments[i + 1] : "/tmp/clawbar-popover.png"
            let done = Finished()
            Task { @MainActor in
                let args = CommandLine.arguments
                let model: AppModel
                if args.contains("--sample-error") {
                    model = .preview(snapshot: nil, state: .failed("Usage unavailable — missing or invalid usage headers."))
                } else if args.contains("--sample-rollover") || args.contains("--sample-standard") {
                    let now = Date()
                    let reset = now.addingTimeInterval(6.8 * 86400)
                    let weekly = UsageWindow(utilization: 0.14, resetsAt: reset, status: "allowed")
                    let session = args.contains("--sample-standard")
                        ? UsageWindow(utilization: 0.22, resetsAt: now.addingTimeInterval(31 * 60), status: "allowed")
                        : nil
                    model = .preview(snapshot: Snapshot(session: session, weekly: weekly, overage: nil,
                                      representative: "", fallbackPercentage: nil, fetchedAt: now),
                                    state: .ok,
                                    weeklyProjection: Projection(ratePerDay: 11, projectedPercent: 89,
                                        daysRemaining: 6.8, outlook: .mayRunOut, limitReachedAt: nil,
                                        range: 64...115, usesPriorWeek: session == nil))
                } else {
                    model = AppModel()
                    await model.refresh()
                }
                let dark = CommandLine.arguments.contains("--dark")
                let exampleOffers: [LimitResetOffer]? = args.contains("--sample-reset-offers") ? [
                    LimitResetOffer(remaining: 1, startsAt: .distantPast, expiresAt: Date().addingTimeInterval(10 * 86_400)),
                    LimitResetOffer(remaining: 2, startsAt: .distantPast, expiresAt: Date().addingTimeInterval(12 * 86_400)),
                ] : nil
                let renderer = ImageRenderer(
                    content: PopoverView(model: model, resetConnection: LimitResetConnection(previewOffers: exampleOffers),
                                         openSettings: {}, openOnboarding: {},
                                         showsRangeOverride: args.contains("--forecast-range") ? true : nil,
                                         expandsResetOffersInPreview: args.contains("--expand-reset-offers"))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .background(dark ? Color.black : Color.white)
                )
                renderer.scale = 2
                if let image = renderer.nsImage,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } else {
                    print("render failed")
                }
                done.flag = true
            }
            while !done.flag { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            exit(0)
        }

        // `ClawBar --projection` prints what the popover would show and exits. Exercises
        // the real code path rather than a reimplementation of the arithmetic.
        if CommandLine.arguments.contains("--projection") {
            // Spin the runloop rather than blocking on a semaphore: ProjectionHistory is
            // MainActor-isolated, and a blocked main thread can never run it.
            let done = Finished()
            Task {
                do {
                    let snapshot = try await AnthropicUsageClient.fetch()
                    await MainActor.run {
                        let history = ProjectionHistory()
                        history.record(snapshot)
                        guard let weekly = snapshot.weekly else {
                            print("no weekly window in the response")
                            return
                        }
                        print(String(format: "weekly now      : %d%%  (resets %@)",
                                     weekly.percent, clockTime(weekly.resetsAt)))
                        guard let p = history.projection(for: weekly) else {
                            print("projection      : none — under a day of history since the last reset")
                            return
                        }
                        print(String(format: "rate            : %.1f points/day", p.ratePerDay))
                        print(String(format: "days remaining  : %.2f", p.daysRemaining))
                        print(String(format: "projected       : %d%% at reset", p.projectedPercent))
                        print("outlook         : \(p.outlook)")
                        if let at = p.limitReachedAt {
                            print("limit reached   : \(at)")
                        }
                    }
                } catch {
                    print("failed: \(error.localizedDescription)")
                }
                done.flag = true
            }
            while !done.flag {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            exit(0)
        }

        // Top-level entry is nonisolated but does run on the main thread.
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            Retainer.delegate = delegate      // NSApplication.delegate is weak
            app.delegate = delegate
            app.setActivationPolicy(.accessory)   // no dock icon
            app.run()
        }
    }
}
