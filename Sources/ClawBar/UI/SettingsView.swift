import ServiceManagement
import SwiftUI

struct SettingsView: View {
    enum Pane: String, CaseIterable {
        case general = "General", menuBar = "Menu Bar", alerts = "Alerts"
        case privacy = "Data & Privacy", about = "About"

        var symbol: String {
            switch self {
            case .general: return "slider.horizontal.3"
            case .menuBar: return "menubar.rectangle"
            case .alerts: return "bell"
            case .privacy: return "checkmark.shield"
            case .about: return "info.circle"
            }
        }
    }

    static let preferredSize = CGSize(width: 620, height: 472)

    @ObservedObject var model: AppModel
    @ObservedObject var resetConnection: LimitResetConnection
    @ObservedObject var prefs = Preferences.shared
    @ObservedObject var hotKeys = HotKeyCenter.shared
    @ObservedObject var updater: UpdaterController
    let onReplaceToken: () -> Void
    let rendersPreview: Bool

    @State private var selected: Pane
    @State private var launchAtLogin = !CurrentBuild.isDevelopment && SMAppService.mainApp.status == .enabled
    @State private var launchError: String?
    @State private var notificationWarning: String?
    @State private var confirmDisconnect = false

    init(model: AppModel, resetConnection: LimitResetConnection, updater: UpdaterController, initialPane: Pane = .general,
         rendersPreview: Bool = false, onReplaceToken: @escaping () -> Void) {
        self.model = model
        self.resetConnection = resetConnection
        self.updater = updater
        self.rendersPreview = rendersPreview
        self.onReplaceToken = onReplaceToken
        _selected = State(initialValue: initialPane)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(selected.rawValue).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    pane
                }
                .font(.system(size: 14))
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(selected)
        }
        .frame(width: Self.preferredSize.width, height: Self.preferredSize.height)
        .task {
            if !rendersPreview { await updateNotificationWarning() }
        }
        .alert("Remove your Claude token?", isPresented: $confirmDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Token", role: .destructive) { model.disconnect() }
        } message: {
            Text("ClawBar will disconnect and clear its current readings and projection history. You can reconnect with a token later.")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(CurrentBuild.displayName)
                .font(.system(size: 16, weight: .semibold))
                .padding(.horizontal, 11)
                .padding(.bottom, 10)
            ForEach(Pane.allCases, id: \.self) { pane in
                Button { selected = pane } label: {
                    HStack(spacing: 8) {
                        Image(systemName: pane.symbol)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        Text(pane.rawValue)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                        .font(.system(size: 15, weight: selected == pane ? .semibold : .regular))
                        .imageScale(.large)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(selected == pane ? Color.accentColor.opacity(0.15) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected == pane ? .isSelected : [])
            }
            Spacer()
        }
        .padding(12)
        .frame(width: 184)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder private var pane: some View {
        switch selected {
        case .general: general
        case .menuBar: menuBar
        case .alerts: alerts
        case .privacy: privacy
        case .about: about
        }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 14) {
            group {
                if CurrentBuild.isDevelopment {
                    settingsRow("Launch at login", detail: "Managed by the installed release.") {
                        Text("Disabled").foregroundStyle(.secondary)
                    }
                } else {
                    settingsRow("Launch at login") {
                        Toggle("Launch at login", isOn: $launchAtLogin)
                            .labelsHidden()
                            .onChange(of: launchAtLogin) { _, wanted in
                                do {
                                    if wanted { try SMAppService.mainApp.register() }
                                    else { try SMAppService.mainApp.unregister() }
                                    launchError = nil
                                } catch {
                                    launchError = error.localizedDescription
                                    launchAtLogin = SMAppService.mainApp.status == .enabled
                                }
                            }
                    }
                    if let launchError { warning(launchError) }
                }
            }

            group {
                settingsRow("Claude connection", detail: "Uses a Claude Code setup token.") {
                    Label {
                        Text(connectionLabel)
                    } icon: {
                        Image(systemName: connectionSymbol)
                            .foregroundStyle(connectionColor)
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    Button(model.hasToken ? "Replace token…" : "Connect…", action: onReplaceToken)
                    if model.hasToken {
                        Button("Remove token…") { confirmDisconnect = true }
                    }
                }
                .controlSize(.small)
                Link("Open Claude Usage", destination: ClaudeCode.usagePage)
                    .font(.system(size: 12))
                if CurrentBuild.isDevelopment {
                    Divider()
                    resetOffersSettings
                }
            }

            group {
                if CurrentBuild.isDevelopment {
                    settingsRow("Software updates", detail: "Available in the installed release.") {
                        Text("Disabled").foregroundStyle(.secondary)
                    }
                } else {
                    settingsRow("Software updates", detail: updater.lastCheck.map {
                        "Last checked \(shortDuration(Date().timeIntervalSince($0))) ago."
                    } ?? "Never checked.") {
                        Button("Check Now") { updater.checkForUpdates() }
                            .controlSize(.small)
                            .disabled(!updater.canCheck)
                    }
                    Divider()
                    settingsRow("Check automatically") {
                        Toggle("Check automatically", isOn: $updater.automaticallyChecks)
                            .labelsHidden()
                    }
                }
            }
        }
    }

    private var resetOffersSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            settingsRow("Show Claude Code reset offers",
                        detail: "Read reset offers for the Claude Code account signed in on this Mac.") {
                Toggle("Show Claude Code reset offers", isOn: Binding(
                    get: { resetConnection.isEnabled },
                    set: { resetConnection.setEnabled($0) }
                ))
                .labelsHidden()
            }
            if resetConnection.isEnabled {
                HStack(spacing: 8) {
                    Button("Check Now") { resetConnection.refresh() }
                        .controlSize(.small)
                    switch resetConnection.status {
                    case .idle: EmptyView()
                    case .checking: Text("Checking…").foregroundStyle(.secondary)
                    case .loaded: Text("Connected").foregroundStyle(.secondary)
                    case .failed(let message): Text(message).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
            }
        }
    }

    private var menuBar: some View {
        VStack(alignment: .leading, spacing: 14) {
            group {
                settingsRow("Show in menu bar") {
                    Picker("Show in menu bar", selection: $prefs.barMode) {
                        ForEach(BarMode.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 138)
                }
                Divider()
                if prefs.barMode == .both {
                    settingsRow("Format", detail: "Both windows show percentages.") {
                        Text("Percent only").foregroundStyle(.secondary)
                    }
                } else {
                    settingsRow("Format") {
                        Picker("Format", selection: $prefs.barFormat) {
                            Text("7% · 28m").tag(BarFormat.percentTime)
                            Text("28m · 7%").tag(BarFormat.timePercent)
                            Text("7%").tag(BarFormat.percent)
                            Text("28m").tag(BarFormat.time)
                        }
                        .labelsHidden()
                        .frame(width: 138)
                    }
                }
                Divider()
                settingsRow("Show weekly forecast range", detail: "Add low and high estimates to the popover.") {
                    Toggle("Show weekly forecast range", isOn: $prefs.showsWeeklyForecastRange)
                        .labelsHidden()
                }
            }

            group {
                Text("Keyboard shortcuts").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                shortcutRow("Open the popover", enabled: $prefs.popoverHotKeyEnabled,
                            code: $prefs.popoverHotKeyCode, modifiers: $prefs.popoverHotKeyModifiers,
                            otherCode: prefs.hotKeyCode, otherModifiers: prefs.hotKeyModifiers,
                            action: .showPopover)
                Divider()
                shortcutRow("Cycle display mode", enabled: $prefs.hotKeyEnabled,
                            code: $prefs.hotKeyCode, modifiers: $prefs.hotKeyModifiers,
                            otherCode: prefs.popoverHotKeyCode, otherModifiers: prefs.popoverHotKeyModifiers,
                            action: .cycleBarMode)
            }
        }
    }

    private func shortcutRow(_ label: String, enabled: Binding<Bool>, code: Binding<Int>,
                             modifiers: Binding<Int>, otherCode: Int, otherModifiers: Int,
                             action: HotKeyAction) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            settingsRow(label) {
                Toggle(label, isOn: enabled).labelsHidden()
            }
            if enabled.wrappedValue {
                ShortcutRecorder(keyCode: code, modifiers: modifiers, isEnabled: true,
                                 otherKeyCode: otherCode, otherModifiers: otherModifiers)
                if modifiers.wrappedValue == 0 {
                    Text("Select the shortcut field, then press your keys.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else if !rendersPreview && !hotKeys.isRegistered(action) {
                    warning("This shortcut is unavailable. Try a different combination.")
                }
            }
        }
    }

    private var alerts: some View {
        group {
            settingsRow("Usage thresholds", detail: "Notify at 80% and 95% of either limit.") {
                Toggle("Usage thresholds", isOn: $prefs.notificationsEnabled).labelsHidden()
            }
            Divider()
            settingsRow("Weekly forecast", detail: "Notify when the forecast reaches 100%, once per window after 24 hours of readings.") {
                Toggle("Weekly forecast", isOn: $prefs.weeklyForecastAlerts).labelsHidden()
            }
            if let notificationWarning, prefs.notificationsEnabled || prefs.weeklyForecastAlerts {
                Divider()
                warning(notificationWarning)
                Link("Open Notification Settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!)
                    .font(.system(size: 12))
            }
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 14) {
            group {
                settingsRow("Usage checks", detail: "ClawBar sends a small request to Anthropic. It never reads your conversations.") {
                    EmptyView()
                }
                Divider()
                settingsRow("Credential storage", detail: "Your setup token is kept in macOS Keychain.") {
                    EmptyView()
                }
            }
            group {
                settingsRow("Keep a usage log", detail: "Save changes in usage and reset times locally for diagnostics.") {
                    Toggle("Keep a usage log", isOn: $prefs.writeUsageLog).labelsHidden()
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.selectFile(
                        UsageLog.directory.appending(path: "usage-log.jsonl").path,
                        inFileViewerRootedAtPath: UsageLog.directory.path
                    )
                }
                .controlSize(.small)
            }
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ClawBarMark(size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(CurrentBuild.displayName).font(.headline)
                    Text(updater.version).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            group {
                Text("ClawBar is an independent utility for tracking your Claude allowance.")
                Text("Usage readings rely on undocumented Anthropic response headers that can change.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }

    private var connectionLabel: String {
        guard model.hasToken else { return "Not connected" }
        switch model.state {
        case .ok: return "Connected"
        case .needsAuth: return "Reconnect required"
        case .loading: return "Checking…"
        case .limited: return "Rate limited"
        default: return "Usage unavailable"
        }
    }

    private var connectionSymbol: String {
        if !model.hasToken { return "circle" }
        switch model.state {
        case .ok: return "checkmark.circle.fill"
        case .loading: return "clock"
        default: return "exclamationmark.circle"
        }
    }

    private var connectionColor: Color {
        if !model.hasToken || model.state == .loading { return .secondary }
        return model.state == .ok ? .green : .orange
    }

    private func updateNotificationWarning() async {
        switch await updater.notificationAuthorization() {
        case .denied: notificationWarning = "ClawBar notifications are turned off in System Settings."
        case .notDetermined: notificationWarning = "Allow notifications in System Settings to receive alerts."
        default: notificationWarning = nil
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func settingsRow<Trailing: View>(
        _ title: String, detail: String? = nil, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let detail {
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            trailing().font(.system(size: 12, weight: .medium))
        }
    }

    private func group<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
    }
}
