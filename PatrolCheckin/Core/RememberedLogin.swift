import Foundation
import Security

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
        guard !user.isEmpty else { return nil }
        let credential = read(account: key(for: user)) ?? read(account: Net.server)
        return credential?.user == user ? credential?.password : nil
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
        guard let data = try? JSONEncoder().encode(Credential(user: user, password: password))
        else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let request = query(key(for: user))
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = request
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func clear(user: String) {
        guard !user.isEmpty else { return }
        SecItemDelete(query(key(for: user)) as CFDictionary)
        if read(account: Net.server)?.user == user {
            SecItemDelete(query(Net.server) as CFDictionary)
        }
    }
}
