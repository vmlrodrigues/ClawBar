import SwiftUI
import UniformTypeIdentifiers

struct ClaudeCodeConnectionSetupView: View {
    @ObservedObject var model: AppModel
    let onConnect: (ClaudeCodeUsageClient.Profile?) -> Void
    @State private var choosingProfile = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ClawBarMark(size: 38)
            Text("Connect to Claude Code")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("ClawBar uses your Claude Code CLI sign-in to show usage, reset counts, and expiry dates.")
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up Claude Code in Terminal")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text("Install the Claude Code CLI even if you already use Claude Desktop. Run `claude` in Terminal and finish signing in with your Claude subscription before connecting here.")
                Link("Install the Claude Code CLI", destination: ClaudeCode.setupGuide)
            }
            Text("**Why Keychain access is needed**")
            Text("Claude Code stores your sign-in in the macOS Keychain. ClawBar reads its access token to check usage and reset offers with Anthropic. The checks are read-only and ClawBar saves no copy of your token.")
                .foregroundStyle(.secondary)
            Text("After you connect, macOS may ask for access to the “Claude Code-credentials” item for your profile. Choose **Always Allow** to keep the connection after restarting ClawBar.")
            if let error = model.connectionMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if let deadline = model.serverRetryAt, deadline > Date() {
                TimelineView(.explicit([.now, deadline])) { context in
                    connectButton(blockedUntil: context.date < deadline ? deadline : nil)
                }
            } else {
                connectButton(blockedUntil: nil)
            }
        }
        .padding(24)
        .frame(width: 465, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .fileImporter(isPresented: $choosingProfile, allowedContentTypes: [.folder]) { result in
            if case .success(let folder) = result { onConnect(.directory(folder.path)) }
        }
    }

    private func connectButton(blockedUntil deadline: Date?) -> some View {
        HStack {
            if let deadline {
                Text("Try again at \(clockTime(deadline)).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Group {
                if model.isRefreshing {
                    Text("Connecting…").foregroundStyle(.secondary)
                } else if model.needsClaudeCodeProfile {
                    Button("Use Default Profile") { onConnect(.standard) }
                    Button("Choose Profile Folder…") { choosingProfile = true }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Connect Claude Code") { onConnect(nil) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .disabled(deadline != nil)
        }
    }
}
