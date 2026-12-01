import AppKit
import Combine
import SwiftUI
import UserNotifications

/// A window Escape closes.
///
/// Escape arrives as `cancelOperation(_:)` on the responder chain, and if nothing
/// implements it the key simply does nothing. Third instance of the same theme: macOS
/// hands ordinary apps a main menu and a set of standard behaviours, and an LSUIElement
/// app gets none of them — Cmd+V, then Cmd+W, now this.
///
/// The shortcut recorder in Settings also uses Escape, to abandon recording. That keeps
/// working: its local NSEvent monitor runs inside `sendEvent` and swallows the key before
/// it ever reaches the responder chain.
final class EscapeClosableWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private let updater = UpdaterController()
    private var statusItem: StatusItemController!
    private var scheduler: PollScheduler!
    private var activityMonitor: ActivityMonitor?
    private var popover: NSPopover?
    private var pendingPopoverTeardown: DispatchWorkItem?
    private var onboardingWindow: NSWindow?
    private var onboardingTask: Task<Void, Never>?
    private var settingsWindow: NSWindow?
    private var displayTimer: DispatchSourceTimer?
    private var debugSignalSource: DispatchSourceSignal?
    private var debugCycleSource: DispatchSourceSignal?
    private var debugSettingsSource: DispatchSourceSignal?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        Task {
            _ = try? await model.restoreSavedSignIn()
            finishLaunching()
            await model.refresh()
            if ProcessInfo.processInfo.environment["CLAWBAR_DEBUG"] == "1" {
                let result = "ClawBar: startup refresh usage=\(model.state == .ok) resetOffers=\(model.resetOffers != nil)\n"
                FileHandle.standardError.write(Data(result.utf8))
            }
        }
    }

    private func finishLaunching() {
        statusItem = StatusItemController(model: model)
        statusItem.onClick = { [weak self] in self?.togglePopover() }

        scheduler = PollScheduler { [weak self] in await self?.model.refresh() }
        scheduler.worstPercent = { [weak self] in self?.model.worstPercent ?? 0 }
        scheduler.retryAt = { [weak self] in self?.model.retryAt }
        scheduler.canPoll = { [weak self] in self?.model.canPoll ?? false }
        if ProcessInfo.processInfo.environment["CLAWBAR_DEBUG"] == "1" {
            scheduler.onPoll = { interval in
                let stamp = DateFormatter()
                // Hardcoded 24-hour on purpose, unlike everything user-facing. This goes to
                // stderr for reading poll intervals off a log; am/pm would make gaps across
                // noon harder to eyeball, and a locale-dependent log is worse to compare
                // between machines. Not the bug that `clockTime` had.
                stamp.dateFormat = "HH:mm:ss"
                FileHandle.standardError.write(Data(
                    "ClawBar: poll at \(stamp.string(from: Date())) (interval \(Int(interval))s)\n".utf8))
            }
        }

        activityMonitor = ActivityMonitor { [weak self] in
            Task { @MainActor in self?.scheduler.reschedule() }
        }
        scheduler.idleFor = { [weak self] in self?.activityMonitor?.idleFor ?? .infinity }

        model.onChange = { [weak self] in
            self?.statusItem.update()
            self?.scheduler.reschedule()
        }

        // Preference changes must repaint the bar (mode/format) and can change the poll
        // cadence (idle behaviour). objectWillChange fires *before* the value updates,
        // so hop a runloop pass to read the new one.
        Preferences.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.statusItem.update()
                self?.scheduler.reschedule()
                self?.applyHotKeys()
            }
            .store(in: &cancellables)

        HotKeyCenter.shared.setHandler(.cycleBarMode) { Preferences.shared.cycleBarMode() }
        HotKeyCenter.shared.setHandler(.showPopover) { [weak self] in self?.togglePopoverFromHotKey() }
        applyHotKeys()

        registerSleepWake()
        registerAppearanceChanges()
        startDisplayTicker()
        installDebugSignalHandler()
        statusItem.update()

        let opensSettings = CurrentBuild.isDevelopment && CommandLine.arguments.contains("--show-settings")
        if model.needsUsageSetup || (CurrentBuild.isDevelopment && CommandLine.arguments.contains("--show-usage-setup")) {
            showOnboarding()
        }
        if !model.needsUsageSetup { model.notifier.requestAuthorization() }
        if opensSettings { showSettings() }
    }

    // MARK: - Menu

    /// An LSUIElement app has no main menu, and without an Edit menu the standard
    /// editing commands never reach the responder chain — so Cmd+V would not work in the
    /// one field that exists to receive a pasted token.
    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit ClawBar",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        // Cmd+W and Cmd+M exist only because this menu does. Without a Window menu there
        // is no item carrying those key equivalents, so the shortcuts silently do
        // nothing and every window has to be closed with the mouse. Same root cause as
        // the missing Edit menu: an LSUIElement app is handed no main menu at all, and
        // every standard shortcut you would take for granted has to be built.
        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close",
                           action: #selector(NSWindow.performClose(_:)),
                           keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimise",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowItem.submenu = windowMenu
        // Lets AppKit manage the window list and keep the menu in step.
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    /// Dumps the main menu and its key equivalents. This is the second shortcut to have
    /// silently gone missing — Cmd+V, then Cmd+W — and there is no other way to inspect
    /// what an LSUIElement app actually installed.
    private func dumpMainMenu() {
        // stderr, not print: stdout is block-buffered when redirected, so the output is
        // lost if the process is killed before it flushes.
        func emit(_ line: String) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        guard let main = NSApp.mainMenu else { emit("no main menu"); return }
        for item in main.items {
            guard let submenu = item.submenu else { continue }
            emit("\(submenu.title.isEmpty ? "App" : submenu.title):")
            for entry in submenu.items where !entry.isSeparatorItem {
                var key = ""
                if entry.keyEquivalent.isEmpty {
                    key = "—"
                } else {
                    let mods = entry.keyEquivalentModifierMask
                    if mods.contains(.control) { key += "⌃" }
                    if mods.contains(.option)  { key += "⌥" }
                    if mods.contains(.shift)   { key += "⇧" }
                    if mods.contains(.command) { key += "⌘" }
                    key += entry.keyEquivalent.uppercased()
                }
                emit(String(format: "  %-5@ %@", key as NSString, entry.title as NSString))
            }
        }
    }

    // MARK: - Popover

    private func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        pendingPopoverTeardown?.cancel()
        pendingPopoverTeardown = nil

        // Reused while warm. Rebuilding per open fixed the detached-popover bug but cost
        // a fresh SwiftUI view graph each time — six quick opens peaked at 238 MB. The
        // actual cause of the detachment was a *stale* content size, so re-measuring
        // immediately before each show fixes it without the churn.
        let popover = self.popover ?? makePopover()
        self.popover = popover
        if let hosting = popover.contentViewController {
            hosting.view.layoutSubtreeIfNeeded()
            let fitting = hosting.view.fittingSize
            if fitting.width > 0, fitting.height > 0 { popover.contentSize = fitting }
        }

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            // Start without highlighting a control. Tab can still enter the key-view loop.
            window.makeFirstResponder(nil)
        }
        // The popover acknowledges alerts covered by the reading it displays.
        model.notifier.acknowledgeAlerts(in: model.snapshot, weeklyProjection: model.weeklyProjection)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        Task { await model.refresh() }
    }

    private func makePopover() -> NSPopover {
        let view = PopoverView(
            model: model,
            openSettings: { [weak self] in
                self?.popover?.performClose(nil)
                self?.showSettings()
            },
            openOnboarding: { [weak self] in
                self?.popover?.performClose(nil)
                self?.showOnboarding()
            }
        )
        let hosting = NSHostingController(rootView: view)
        // Keeps preferredContentSize in step with SwiftUI's ideal size. Without it the
        // popover sizes itself from whatever the hosting controller last reported.
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.layoutSubtreeIfNeeded()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = hosting
        popover.contentSize = hosting.view.fittingSize
        return popover
    }

    // MARK: - Windows

    private func showOnboarding() {
        if let existing = onboardingWindow {
            raise(existing)
            return
        }
        let view = ClaudeSignInView(model: model,
                                    onSignIn: { [weak self] in self?.signInFromOnboarding() },
                                    onCancel: { [weak self] in self?.cancelSignIn() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        onboardingWindow = presentWindow(title: "\(CurrentBuild.displayName) Sign In", content: host)
    }

    private func signInFromOnboarding() {
        guard let window = onboardingWindow, onboardingTask == nil else { return }
        onboardingTask = Task { [weak self, weak window] in
            guard let self, let window, self.onboardingWindow === window, !Task.isCancelled else { return }
            let signedIn: Bool
            do {
                if try await self.model.restoreSavedSignIn() {
                    signedIn = true
                } else {
                    signedIn = await self.model.signIn()
                }
            } catch {
                signedIn = false
            }
            if self.onboardingWindow === window {
                if !Task.isCancelled { self.onboardingTask = nil }
                if signedIn { window.close() }
            }
            if signedIn, self.model.isSignedIn {
                self.model.notifier.requestAuthorization()
                Task { [model = self.model] in await model.refresh(queueIfBusy: true, recheckCLIVersion: true) }
            }
        }
    }

    /// Stops waiting for the browser. Cancelling the task closes the loopback listener.
    private func cancelSignIn() {
        onboardingTask?.cancel()
        onboardingTask = nil
    }

    private func showSettings() {
        if let existing = settingsWindow {
            raise(existing)
            return
        }
        let view = SettingsView(model: model, updater: updater, onConnect: { [weak self] in
            self?.settingsWindow?.close()
            self?.settingsWindow = nil
            self?.showOnboarding()
        })
        settingsWindow = presentWindow(title: "\(CurrentBuild.displayName) Settings",
                                       content: NSHostingController(rootView: view))
    }

    private func presentWindow(title: String, content: NSViewController) -> NSWindow {
        // Force SwiftUI to lay out and adopt its real size *before* the window is
        // positioned. Centring against a not-yet-laid-out frame is what left the setup
        // dialog parked at an arbitrary height.
        content.view.layoutSubtreeIfNeeded()
        let fitting = content.view.fittingSize

        let window = EscapeClosableWindow(contentViewController: content)
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        if fitting.width > 0, fitting.height > 0 {
            window.setContentSize(fitting)
        }

        // A menu bar app cannot reliably raise its own windows.
        // `NSApp.activate(ignoringOtherApps:)` is deprecated on macOS 14+ and was
        // observed leaving this window at rank 4 in the z-order — mapped, on screen,
        // and completely invisible behind other applications. Floating level plus
        // orderFrontRegardless is what actually brings it to the user.
        // Floating *only until it has been seen*, then demoted to normal in
        // `windowDidBecomeKey`.
        //
        // Permanently floating was a real bug: Settings then outranked Sparkle's update
        // dialog, which uses the normal level, so the dialog was unreachable and the
        // update could not be installed. But plain normal is not the answer either —
        // macOS refuses focus-stealing to background apps, so an accessory app's window
        // can open behind everything and never be noticed.
        //
        // This gets both. If activation succeeds the window becomes key immediately and
        // drops to normal, outranking nothing. If macOS denies activation, it never
        // becomes key and stays floating — which is exactly the case where floating is
        // the only thing making it visible.
        window.level = .floating
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.hidesOnDeactivate = false
        // Without this, closing via the red button leaves the window (and its whole
        // SwiftUI view graph) resident forever, because isReleasedWhenClosed is false
        // and we hold a strong reference.
        window.delegate = self

        raise(window)
        return window
    }

    /// Centre on the screen the menu bar item lives on, and force to the front.
    ///
    /// `NSWindow.center()` put the window hard against the top of the screen, and
    /// `NSScreen.main` is unreliable for an accessory app with no key window — it can
    /// name a different display entirely. The status item's own window is the
    /// authoritative answer to "which screen is the user looking at".
    private func raise(_ window: NSWindow) {
        let screen = statusItem?.button?.window?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let screen {
            let visible = screen.visibleFrame
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            ))
        } else {
            window.center()
        }

        NSApp.activate()                  // macOS 14+ replacement for the deprecated call
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    // MARK: - Lifecycle

    private func registerSleepWake() {
        let centre = NSWorkspace.shared.notificationCenter
        centre.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduler.suspend() }
        }
        centre.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduler.resume()
                Task { await self.model.refresh(queueIfBusy: true) }
            }
        }
    }

    /// The glyph colours are baked into cached images at draw time, so a light/dark
    /// switch has to drop them — otherwise the menu bar keeps its old-theme colour.
    private func registerAppearanceChanges() {
        DistributedNotificationCenter.default.addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                SymbolCache.invalidate()
                self?.statusItem.forceRedraw()
            }
        }
    }

    /// Re-registers the global hotkey from current preferences. Cheap enough to call on
    /// every preference change — unregister/register is a couple of Carbon calls.
    /// The bindings last handed to Carbon, so an unrelated preference change does not tear
    /// down and rebuild working registrations.
    ///
    /// This runs off `objectWillChange`, which fires for *every* preference — including
    /// `barMode`, which the cycle hotkey itself changes. Without the guard, pressing that
    /// hotkey unregisters and re-registers the very hotkey being pressed, twice over now
    /// that there are two. Cheap, but it is the same shape as the scheduler starvation in
    /// §2: re-arming from a high-frequency event source, where "already correct" is the
    /// common case.
    /// Disabled actions are simply absent, which makes the whole comparison one `!=`.
    private var appliedHotKeys: [HotKeyAction: HotKeyBinding] = [:]

    private func applyHotKeys() {
        let prefs = Preferences.shared
        let centre = HotKeyCenter.shared

        var wanted: [HotKeyAction: HotKeyBinding] = [:]
        if prefs.hotKeyEnabled {
            wanted[.cycleBarMode] = HotKeyBinding(keyCode: prefs.hotKeyCode,
                                                  modifiers: prefs.hotKeyModifiers)
        }
        if prefs.popoverHotKeyEnabled {
            wanted[.showPopover] = HotKeyBinding(keyCode: prefs.popoverHotKeyCode,
                                                 modifiers: prefs.popoverHotKeyModifiers)
        }

        guard wanted != appliedHotKeys else { return }
        appliedHotKeys = wanted

        for action in HotKeyAction.allCases {
            if let binding = wanted[action] {
                centre.register(action,
                                keyCode: binding.keyCode,
                                carbonModifiers: binding.modifiers)
            } else {
                centre.unregister(action)
            }
        }
    }

    /// The hotkey path into the popover, which is not quite the click path.
    ///
    /// Clicking the status item activates ClawBar as a side effect; a global hotkey pressed
    /// while another app is frontmost does not. An accessory app cannot raise its own UI
    /// without activating (§9) — the popover would appear behind, or open without taking
    /// key so the first click landed in whatever was underneath. `NSApp.activate()` first,
    /// and only when opening: activating in order to close would steal focus to dismiss
    /// something, which is worse than leaving it alone.
    private func togglePopoverFromHotKey() {
        if popover?.isShown != true { NSApp.activate() }
        togglePopover()
    }

    /// `kill -USR1 <pid>` toggles the popover, so its geometry can be verified without
    /// Accessibility permissions. Inert unless CLAWBAR_DEBUG=1 is set in the
    /// environment, so it costs nothing in normal use.
    private func installDebugSignalHandler() {
        guard ProcessInfo.processInfo.environment["CLAWBAR_DEBUG"] == "1" else { return }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.togglePopover() }
        }
        source.resume()
        debugSignalSource = source

        // SIGUSR2 fires the same action the global hotkey does, so the cycle can be
        // exercised without synthesising key events.
        signal(SIGUSR2, SIG_IGN)
        let cycle = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        cycle.setEventHandler {
            MainActor.assumeIsolated {
                Preferences.shared.cycleBarMode()
                FileHandle.standardError.write(Data(
                    "ClawBar: barMode -> \(Preferences.shared.barMode.rawValue)\n".utf8))
            }
        }
        cycle.resume()
        debugCycleSource = cycle

        // Dump the menu on SIGUSR1 too? No — keep it on launch, where it is visible
        // in the log without needing a signal at all.
        if ProcessInfo.processInfo.environment["CLAWBAR_DUMP_MENU"] == "1" { dumpMainMenu() }

        // SIGINFO opens Settings, so the window can be inspected without clicking.
        signal(SIGINFO, SIG_IGN)
        let settings = DispatchSource.makeSignalSource(signal: SIGINFO, queue: .main)
        settings.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.showSettings() }
        }
        settings.resume()
        debugSettingsSource = settings
    }

    /// Ticks the countdown between polls. No network; `update()` is change-gated, so
    /// this costs one attributed-string assignment per minute at most.
    private func startDisplayTicker() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 20, repeating: 20, leeway: .seconds(10))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.statusItem.update() }
        }
        timer.resume()
        displayTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        displayTimer?.cancel()
        scheduler?.suspend()
    }
}

extension AppDelegate: NSPopoverDelegate {
    /// Tear the popover down on close. Combined with rebuilding it on open, this keeps
    /// sizing correct and stops a SwiftUI view graph sitting resident between glances.
    /// Held warm for a minute so repeated glances are instant, then torn down so the
    /// SwiftUI view graph is not resident for the 99% of the time nobody is looking.
    func popoverDidClose(_ notification: Notification) {
        pendingPopoverTeardown?.cancel()
        let teardown = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.popover?.isShown != true else { return }
                self.popover?.contentViewController = nil
                self.popover = nil
                // Hand the freed pages back rather than letting the malloc zones sit on
                // them — vmmap showed ~27 MB parked in empty MALLOC_SMALL regions.
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        pendingPopoverTeardown = teardown
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: teardown)
    }
}

extension AppDelegate: NSWindowDelegate {
    /// Once the window has actually reached the user, it has no further need to outrank
    /// anything — and staying above the normal level would trap Sparkle's update dialog
    /// behind it, as it did until 0.4.5.
    func windowDidBecomeKey(_ notification: Notification) {
        (notification.object as? NSWindow)?.level = .normal
    }

    /// Settings closes when you click away from it, like the popover it is reached from.
    ///
    /// It is a small panel belonging to a menu bar app, not a document. Every control
    /// writes straight through to `UserDefaults` as it is changed, so dismissing it can
    /// never lose anything, and making someone aim for the red button to put away a panel
    /// they opened from the menu bar is friction for its own sake.
    ///
    /// **Settings only.** Onboarding is deliberately excluded: someone is part-way through
    /// pasting a token into it, and a mis-click that discarded that would mean going back to
    /// the terminal for a fresh one.
    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }

        // Deferred by one runloop pass. Closing a window from inside its own resign-key
        // notification mutates the window list while AppKit is still walking it. The
        // re-check covers the window regaining focus in between — clicking the title bar of
        // a window that is about to close should not close it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.settingsWindow === window, !window.isKeyWindow else { return }

            // "Outside" means outside ClawBar, or the popover. Focus moving to another of
            // our own windows is not a dismissal: Sparkle's update dialog is opened by a
            // button *inside* Settings, and having Settings disappear the instant you press
            // it reads as a crash rather than a tidy-up. Onboarding, reached the same way
            // via "Replace token…", is the other case.
            let popoverWindow = self.popover?.contentViewController?.view.window
            if let key = NSApp.keyWindow, key !== popoverWindow { return }

            window.close()
        }
    }

    /// Drop our strong reference so ARC can free the window and, with it, the
    /// NSHostingController and SwiftUI view graph it owns.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === onboardingWindow {
            onboardingTask?.cancel()
            onboardingTask = nil
            onboardingWindow = nil
        }
        if closing === settingsWindow { settingsWindow = nil }
    }
}
