import Foundation

enum BuildChannel: String {
    case development, release

    init(plistValue: Any?) {
        self = (plistValue as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "release" ? .release : .development
    }

    var menuBarBadgeSymbol: String? { self == .development ? "wrench.fill" : nil }
}

enum CurrentBuild {
    static let channel = BuildChannel(plistValue: Bundle.main.object(forInfoDictionaryKey: "ClawBarBuildChannel"))
    static var isDevelopment: Bool { channel == .development }
    static var displayName: String { isDevelopment ? "ClawBar Dev" : "ClawBar" }
}
