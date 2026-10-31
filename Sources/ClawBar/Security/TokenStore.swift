import Foundation
import Security

/// The app's own Keychain item, holding a setup-token from `claude setup-token`.
///
/// Deliberately *not* Claude Code's `Claude Code-credentials` item: that one holds an
/// access token on a ~6 hour lease, so an always-on app reading it goes blind whenever
/// the CLI has not refreshed recently. It also belongs to another application, and a
/// differently-signed binary reading it triggers a Keychain access prompt.
enum TokenStore {
    static let service = CurrentBuild.isDevelopment ? "com.victorrodrigues.ClawBar.dev" : "com.victorrodrigues.ClawBar"
    static let account = "setup-token"

    static func read() -> String? {
        read(service: service)
    }

    private static func read(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty
        else { return nil }
        return token
    }

    /// One-time copy into the isolated development Keychain item. Never changes release credentials.
    static func prepareDevelopmentToken() {
        guard CurrentBuild.isDevelopment,
              !UserDefaults.standard.bool(forKey: "developmentTokenPrepared") else { return }
        if read() != nil {
            UserDefaults.standard.set(true, forKey: "developmentTokenPrepared")
        } else if let existing = read(service: "com.victorrodrigues.ClawBar"), write(existing) {
            UserDefaults.standard.set(true, forKey: "developmentTokenPrepared")
        }
    }

    @discardableResult
    static func write(_ token: String) -> Bool {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            kSecAttrLabel as String: "\(CurrentBuild.displayName) — Claude usage token",
        ]
        // Update in place so a failed write cannot erase the working token or its ACL.
        let updated = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        let item = identity.merging(attributes) { _, new in new }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let result = SecItemDelete(identity as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }

    /// Cheap sanity check so onboarding can reject an obvious paste error before
    /// spending a network round trip on it.
    static func looksPlausible(_ token: String) -> Bool {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("sk-ant-") && t.count >= 40
    }
}
