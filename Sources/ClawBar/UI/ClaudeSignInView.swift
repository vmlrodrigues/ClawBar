import SwiftUI

/// First run, and whenever the sign-in has ended. One button: sign in with the browser.
struct ClaudeSignInView: View {
    @ObservedObject var model: AppModel
    let onSignIn: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ClawBarMark(size: 38)
            Text(model.needsReconnect ? "Sign in to Claude again" : "Sign in to Claude")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("ClawBar shows your Claude subscription usage: the 5-hour session, the weekly limit and any reset offers. Sign in once in your browser and ClawBar keeps itself signed in.")
            VStack(alignment: .leading, spacing: 6) {
                Text("What ClawBar can see")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text("Read-only usage and account details. It can’t send messages, read your conversations or use your plan.")
                Text("Claude’s approval page names **Claude Code**. ClawBar signs in the same way Claude Code does, because Anthropic doesn’t offer a sign-in for other apps.")
                    .foregroundStyle(.secondary)
                Text("The sign-in is kept in ClawBar’s own Keychain item. Claude asks you to sign in again about once a month.")
                    .foregroundStyle(.secondary)
            }
            if let error = model.connectionMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if let deadline = model.serverRetryAt, deadline > Date() {
                TimelineView(.explicit([.now, deadline])) { context in
                    actions(blockedUntil: context.date < deadline ? deadline : nil)
                }
            } else {
                actions(blockedUntil: nil)
            }
        }
        .padding(24)
        .frame(width: 465, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func actions(blockedUntil deadline: Date?) -> some View {
        HStack {
            if let deadline {
                Text("Try again at \(clockTime(deadline)).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isSigningIn {
                ProgressView().controlSize(.small)
                Text("Waiting for your browser…").foregroundStyle(.secondary)
                Button("Cancel", action: onCancel)
            } else {
                Button("Sign In with Claude…", action: onSignIn)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(deadline != nil || model.isRefreshing || model.isSigningOut)
            }
        }
    }
}
