import Foundation
import Security

enum Keychain {
    private static let sessionService = "dev.m4n.vrcapp.session"
    private static let settingsService = "dev.m4n.vrcapp.settings"

    private static func load(_ service: String, _ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func save(_ data: Data?, _ service: String, _ account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let data else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func loadCookies() -> [String: String] {
        load(sessionService, "cookies").flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    static func saveCookies(_ cookies: [String: String]) {
        save(try? (cookies.isEmpty ? nil : JSONEncoder().encode(cookies)), sessionService, "cookies")
    }

    static func loadString(_ account: String) -> String? {
        load(settingsService, account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func saveString(_ value: String, account: String) {
        save(value.isEmpty ? nil : Data(value.utf8), settingsService, account)
    }

    struct Credentials: Codable {
        let username: String
        let password: String
    }

    static func loadCredentials() -> Credentials? {
        load(settingsService, "credentials").flatMap { try? JSONDecoder().decode(Credentials.self, from: $0) }
    }

    static func saveCredentials(_ credentials: Credentials?) {
        save(credentials.flatMap { try? JSONEncoder().encode($0) }, settingsService, "credentials")
    }
}
