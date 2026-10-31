import ServiceManagement
import SwiftUI

struct SettingsView: View {
  enum Pane: String, CaseIterable {
    case general = "General"
    case menuBar = "Menu Bar"
    case alerts = "Alerts"
    case privacy = "Data & Privacy"
    case about = "About"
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
  @State private var selected: Pane = .general
  @ObservedObject var model: AppModel
  @ObservedObject var prefs = Preferences.shared
  // Observed, not just read: registration completes a runloop pass after the preference
  // changes, so without this the shortcut warnings render from stale state and never
  // correct themselves.
  @ObservedObject var hotKeys = HotKeyCenter.shared
  @ObservedObject var updater: UpdaterController
  var onReplaceToken: () -> Void

  @State private var launchAtLogin = !CurrentBuild.isDevelopment && SMAppService.mainApp.status == .enabled
  @State private var launchError: String?
  @State private var notificationWarning: String?
  @State private var confirmDisconnect = false

  init(
    model: AppModel, updater: UpdaterController, initialPane: Pane = .general,
    onReplaceToken: @escaping () -> Void
  ) {
    self.model = model
    self.updater = updater
    self.onReplaceToken = onReplaceToken
    _selected = State(initialValue: initialPane)
  }

  var body: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        Text(CurrentBuild.displayName).font(.system(size: 16, weight: .semibold))
          .padding(.horizontal, 11).padding(.bottom, 10)
        ForEach(Pane.allCases, id: \.self) { pane in
          Button {
            selected = pane
          } label: {
            Label(pane.rawValue, systemImage: pane.symbol)
              .font(.system(size: 15, weight: selected == pane ? .semibold : .regular))
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 10).padding(.vertical, 8)
              .background(
                selected == pane ? Color.accentColor.opacity(0.15) : .clear,
                in: RoundedRectangle(cornerRadius: 6)
              )
              .contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
        Spacer()
      }.padding(12).frame(width: 184).background(.ultraThinMaterial)
      Divider()
      if CommandLine.arguments.contains("--render-settings") {
        paneContent
      } else {
        ScrollView { paneContent }
      }
    }
    .task {
      switch await updater.notificationAuthorization() {
      case .denied:
        notificationWarning = "Notifications are turned off for ClawBar in System Settings."
      case .notDetermined:
        notificationWarning = "macOS has not been asked for permission yet."
      default:
        notificationWarning = nil
      }
    }
    .frame(width: 650, height: 520)
    .alert("Remove your Claude token?", isPresented: $confirmDisconnect) {
      Button("Cancel", role: .cancel) {}
      Button("Remove Token", role: .destructive) { model.disconnect() }
    } message: {
      Text(
        "ClawBar will disconnect and clear its current readings and projection history. You can reconnect with a token later."
      )
    }
  }

  private var paneContent: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text(selected.rawValue).font(.title2.weight(.semibold))

      if selected == .menuBar {
        section("Display") {
          Picker("Show in bar", selection: $prefs.barMode) {
            ForEach(BarMode.allCases) { Text($0.label).tag($0) }
          }
          Picker("Format", selection: $prefs.barFormat) {
            Text("7% · 28m").tag(BarFormat.percentTime)
            Text("28m · 7%").tag(BarFormat.timePercent)
            Text("7%").tag(BarFormat.percent)
            Text("28m").tag(BarFormat.time)
          }.disabled(prefs.barMode == .both)
          if prefs.barMode == .both {
            Text("Both windows show percentages to keep the menu bar compact.")
              .font(.system(size: 12)).foregroundStyle(.secondary)
          }
        }
        section("Keyboard shortcuts") {
          Toggle("Cycle session → weekly → both", isOn: $prefs.hotKeyEnabled)
          ShortcutRecorder(
            keyCode: $prefs.hotKeyCode,
            modifiers: $prefs.hotKeyModifiers,
            isEnabled: prefs.hotKeyEnabled,
            otherKeyCode: prefs.popoverHotKeyCode,
            otherModifiers: prefs.popoverHotKeyModifiers)
          shortcutStatus(
            enabled: prefs.hotKeyEnabled,
            modifiers: prefs.hotKeyModifiers,
            registered: hotKeys.isRegistered(.cycleBarMode))

          Divider().padding(.vertical, 2)

          Toggle("Show the popover", isOn: $prefs.popoverHotKeyEnabled)
          ShortcutRecorder(
            keyCode: $prefs.popoverHotKeyCode,
            modifiers: $prefs.popoverHotKeyModifiers,
            isEnabled: prefs.popoverHotKeyEnabled,
            otherKeyCode: prefs.hotKeyCode,
            otherModifiers: prefs.hotKeyModifiers)
          shortcutStatus(
            enabled: prefs.popoverHotKeyEnabled,
            modifiers: prefs.popoverHotKeyModifiers,
            registered: hotKeys.isRegistered(.showPopover))

          Text("Both work from any app. No Accessibility permission needed.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
        }
      }

      if selected == .alerts {
        section("Alerts") {
          Toggle("Notify at 80% and 95%", isOn: $prefs.notificationsEnabled)
          // Without this the toggle can sit on while macOS silently drops every
          // alert, and there is nothing in the app to suggest why.
          if prefs.notificationsEnabled, let warning = notificationWarning {
            HStack(spacing: 6) {
              Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12)).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
              Button("Open Settings") {
                if let url = URL(
                  string: "x-apple.systempreferences:com.apple.preference.notifications")
                {
                  NSWorkspace.shared.open(url)
                }
              }
              .controlSize(.small)
            }
          }
        }
        Text("Warnings clear from Notification Centre when you open the popover.")
          .font(.system(size: 12)).foregroundStyle(.secondary)
      }

      if selected == .privacy {
        section("Diagnostics") {
          Toggle("Keep a usage log", isOn: $prefs.writeUsageLog)
          Text("Appends a line whenever a reading changes. No token, no conversation content.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
          Button("Show in Finder") {
            NSWorkspace.shared.selectFile(
              UsageLog.directory.appending(path: "usage-log.jsonl").path,
              inFileViewerRootedAtPath: UsageLog.directory.path)
          }
          .controlSize(.small)
        }
        Text(
          "Your token is stored in macOS Keychain. Usage checks send a tiny request to Anthropic; ClawBar does not read your conversations."
        )
        .font(.system(size: 12)).foregroundStyle(.secondary)
        Text("Usage is read from undocumented response headers and may break without notice.")
          .font(.system(size: 12)).foregroundStyle(.secondary)
      }

      if selected == .general {
        section("Startup") {
          Toggle("Launch at login", isOn: $launchAtLogin)
            .onChange(of: launchAtLogin) { _, wanted in
              guard !CurrentBuild.isDevelopment else { return }
              do {
                if wanted {
                  try SMAppService.mainApp.register()
                } else {
                  try SMAppService.mainApp.unregister()
                }
                launchError = nil
              } catch {
                launchError = error.localizedDescription
                launchAtLogin = SMAppService.mainApp.status == .enabled
              }
            }
            .disabled(CurrentBuild.isDevelopment)
          if CurrentBuild.isDevelopment {
            Text("Login-item changes are disabled in development builds.")
              .font(.system(size: 12)).foregroundStyle(.secondary)
          }
          if let launchError {
            Text(launchError).font(.system(size: 12)).foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        section("Connection") {
          Label(
            connectionLabel,
            systemImage: model.hasToken && model.state == .ok
              ? "checkmark.circle" : "person.crop.circle.badge.exclamationmark"
          )
          .foregroundStyle(model.hasToken && model.state == .ok ? Color.primary : Color.orange)
          HStack {
            Button("Replace token…") { onReplaceToken() }.controlSize(.small)
            Button("Remove token…") { confirmDisconnect = true }.controlSize(.small)
              .disabled(!model.hasToken)
          }
        }

        section("Updates") {
          if CurrentBuild.isDevelopment {
            Text("Updates are disabled in development builds.")
              .font(.system(size: 12)).foregroundStyle(.secondary)
          } else {
          Toggle("Check automatically", isOn: $updater.automaticallyChecks)
          HStack(spacing: 8) {
            Button("Check Now") { updater.checkForUpdates() }
              .controlSize(.small)
              .disabled(!updater.canCheck)
            Text(
              updater.lastCheck.map {
                "Last checked \(shortDuration(Date().timeIntervalSince($0))) ago"
              } ?? "Never checked"
            )
            .font(.system(size: 12)).foregroundStyle(.secondary)
          }
          }
        }
      }

      if selected == .about {
        ClawBarMark(size: 58)
        VStack(alignment: .leading, spacing: 3) {
          Text("\(CurrentBuild.displayName) \(updater.version)")
            .font(.system(size: 14, weight: .medium))
          Text("Your Claude allowance, at a glance.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
          Text("Independent and unofficial. Not made or endorsed by Anthropic.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }.font(.system(size: 14))
      .frame(maxWidth: .infinity, alignment: .topLeading).padding(24)
  }

  private var connectionLabel: String {
    guard model.hasToken else { return "Not connected" }
    switch model.state {
    case .ok: return "Connected to Claude"
    case .needsAuth: return "Reconnect required"
    case .loading: return "Checking connection…"
    case .limited: return "Connected · rate limited"
    default: return "Token stored · usage unavailable"
    }
  }

  /// Why a shortcut is not working, when it is not.
  ///
  /// The two causes need separating. An unbound shortcut also fails to register, and
  /// reporting that as "another app already owns that combination" accuses something
  /// innocent of a problem the user has not created yet.
  @ViewBuilder
  private func shortcutStatus(enabled: Bool, modifiers: Int, registered: Bool) -> some View {
    if enabled && modifiers == 0 {
      Text("Click the button, then press the combination you want.")
        .font(.system(size: 12)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } else if enabled && !registered {
      Label(
        "Another app already owns that combination — pick a different one.",
        systemImage: "exclamationmark.triangle.fill"
      )
      .font(.system(size: 12)).foregroundStyle(.orange)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func section<Content: View>(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
      content()
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
  }
}
