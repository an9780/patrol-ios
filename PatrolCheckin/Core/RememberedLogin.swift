import Foundation
import Security

struct PersistedSession: Codable {
    let server: String
    let user: String
    let password: String
    let token: String
    let userid: String
    let caption: String
    let bizid: String
    let roleIDs: [String]
    let unit: String
    let totalLoginHours: String
    let lastLogin: String

    private static let service = "com.patrol.checkin.session"
    private static let account = "active"
    private static let fallbackDefaultsKey = "com.patrol.checkin.session.fallback"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func load() -> PersistedSession? {
        var request = baseQuery
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
           session.server == Net.server,
           !session.token.isEmpty,
           !session.userid.isEmpty {
            return session
        }
        if let data = UserDefaults.standard.data(forKey: fallbackDefaultsKey),
           let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
           session.server == Net.server,
           !session.token.isEmpty,
           !session.userid.isEmpty {
            return session
        }
        return nil
    }

    @discardableResult
    static func save(_ session: PersistedSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        var keychainOK = (status == errSecSuccess)
        if !keychainOK {
            if status != errSecItemNotFound {
                SecItemDelete(baseQuery as CFDictionary)
            }
            var item = baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            keychainOK = (SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        }
        if keychainOK {
            UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
            return true
        }
        // Fallback when a re-signed IPA lacks Keychain entitlements: remove any stale Keychain item
        // so load() reads the fresh UserDefaults fallback instead of stale Keychain bytes.
        SecItemDelete(baseQuery as CFDictionary)
        let tokenOnly = PersistedSession(
            server: session.server, user: session.user, password: "",
            token: session.token, userid: session.userid, caption: session.caption,
            bizid: session.bizid, roleIDs: session.roleIDs, unit: session.unit,
            totalLoginHours: session.totalLoginHours, lastLogin: session.lastLogin
        )
        if let fallbackData = try? JSONEncoder().encode(tokenOnly) {
            UserDefaults.standard.set(fallbackData, forKey: fallbackDefaultsKey)
            return true
        }
        return false
    }

    static func updateToken(_ token: String, userid: String) {
        guard let existing = load(), existing.userid == userid else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: existing.password,
            token: token, userid: existing.userid, caption: existing.caption,
            bizid: existing.bizid, roleIDs: existing.roleIDs, unit: existing.unit,
            totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
        ))
    }

    static func updateUnit(_ unit: String) {
        guard !unit.isEmpty, let existing = load(), existing.unit != unit else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: existing.password,
            token: existing.token, userid: existing.userid, caption: existing.caption,
            bizid: existing.bizid, roleIDs: existing.roleIDs, unit: unit,
            totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
        ))
    }

    static func updatePassword(_ password: String, for user: String) {
        guard let existing = load(), existing.user == user else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: password,
            token: existing.token, userid: existing.userid, caption: existing.caption,
            bizid: existing.bizid, roleIDs: existing.roleIDs, unit: existing.unit,
            totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
        ))
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
    }
}

enum RememberedLogin {
    private struct Credential: Codable {
        let user: String
        let password: String
    }

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.patrol.checkin.login",
            kSecAttrAccount as String: account
        ]
    }

    static func password(for user: String) -> String? {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let credential = read(account: key(for: trimmed)) ?? read(account: Net.server)
        return credential?.user == trimmed ? credential?.password : nil
    }

    private static func key(for user: String) -> String { Net.server + "\n" + user }

    private static func read(account: String) -> Credential? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Credential.self, from: data)
    }

    @discardableResult
    static func save(user: String, password: String) -> Bool {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = try? JSONEncoder().encode(Credential(user: trimmed, password: password))
        else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let request = query(key(for: trimmed))
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status != errSecItemNotFound {
            SecItemDelete(request as CFDictionary)
        }
        var item = request
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func clear(user: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        SecItemDelete(query(key(for: trimmed)) as CFDictionary)
        if read(account: Net.server)?.user == trimmed {
            SecItemDelete(query(Net.server) as CFDictionary)
        }
    }
}
