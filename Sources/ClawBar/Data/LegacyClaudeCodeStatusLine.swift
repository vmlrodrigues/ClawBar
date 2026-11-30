import Foundation

struct LegacyClaudeCodeStatusLine {
    let settings: URL
    let directory: URL
    let executable: URL

    static var local: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configDirectory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            .flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }
            ?? home.appending(path: ".claude", directoryHint: .isDirectory)
        return Self(settings: configDirectory.appending(path: "settings.json"),
                    directory: UsageLog.directory.appending(path: "Claude Code Usage"),
                    executable: Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
    }

    var command: String {
        quote(executable.path) + commandArguments
    }

    private var commandArguments: String { " '--publish-claude-code-usage' \(quote(directory.path))" }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func removeIfInstalled() throws {
        let target = settings.resolvingSymlinksInPath()
        let original: Data
        do { original = try Data(contentsOf: target) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        guard var config = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let statusLine = config["statusLine"], ownsStatusLine(statusLine) else { return }
        config.removeValue(forKey: "statusLine")
        let updated = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard try Data(contentsOf: target) == original else { throw CocoaError(.fileWriteUnknown) }
        try updated.write(to: target, options: .atomic)
    }

    private func ownsStatusLine(_ value: Any) -> Bool {
        guard let entry = value as? [String: Any], entry["type"] as? String == "command",
              let installed = entry["command"] as? String else { return false }
        if installed == command { return true }

        // The previous build wrote exactly three single-quoted arguments. Accept that shape
        // for the Dev bundle at its prior path and reject wrappers or extra shell commands.
        let arguments = commandArguments
        guard installed.hasSuffix(arguments) else { return false }
        let quotedPath = installed.dropLast(arguments.count)
        guard quotedPath.first == "'", quotedPath.last == "'" else { return false }
        let path = quotedPath.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
        return path.hasPrefix("/") && path.hasSuffix("/ClawBar Dev.app/Contents/MacOS/ClawBar")
            && quote(path) == quotedPath
    }
}
