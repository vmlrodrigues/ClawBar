import Foundation

/// Locates Claude Code when ClawBar is launched from the menu bar or at login.
enum ClaudeCode {
    static let usagePage = URL(string: "https://claude.ai/settings/usage")!
    static let setupGuide = URL(string: "https://code.claude.com/docs/en/quickstart#step-1-install-claude-code")!

    /// PATH is near-useless from a GUI app — it inherits launchd's, not the shell's — so
    /// the known install locations are probed directly.
    private static let candidates = [
        "/opt/homebrew/bin/claude",                                   // Homebrew, Apple silicon
        "/usr/local/bin/claude",                                      // Homebrew, Intel; npm prefix
        NSHomeDirectory() + "/.local/bin/claude",                     // official installer
        NSHomeDirectory() + "/.claude/local/claude",                  // local install
        NSHomeDirectory() + "/.bun/bin/claude",
    ]

    static var installedPath: String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

}
