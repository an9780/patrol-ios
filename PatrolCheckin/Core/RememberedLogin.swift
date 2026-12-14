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

    private static var fallbackFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport.appendingPathComponent("PatrolSession", isDirectory: true)
            .appendingPathComponent("active.json")
    }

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
        if let fileURL = fallbackFileURL,
           let data = try? Data(contentsOf: fileURL),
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
        // 永不在 PersistedSession 中重复保存明文密码（记住密码统一由 RememberedLogin 钥匙串独立保管）
        let sanitized = PersistedSession(
            server: session.server, user: session.user, password: "",
            token: session.token, userid: session.userid, caption: session.caption,
            bizid: session.bizid, roleIDs: session.roleIDs, unit: session.unit,
            totalLoginHours: session.totalLoginHours, lastLogin: session.lastLogin
        )
        guard let data = try? JSONEncoder().encode(sanitized) else { return false }
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        var addStatus: OSStatus = status
        var keychainOK = (status == errSecSuccess)
        if !keychainOK {
            if status != errSecItemNotFound && status != errSecInteractionNotAllowed && status != errSecMissingEntitlement {
                SecItemDelete(baseQuery as CFDictionary)
            }
            if status != errSecInteractionNotAllowed {
                var item = baseQuery
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                addStatus = SecItemAdd(item as CFDictionary, nil)
                keychainOK = (addStatus == errSecSuccess)
            }
        }
        if keychainOK {
            UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
            if let fileURL = fallbackFileURL { try? FileManager.default.removeItem(at: fileURL) }
            return true
        }
        // 仅在重签名 IPA 缺少钥匙串权限 (-34018) 时才回退到受保护且排除备份的本地文件，不因瞬时错误删除已有钥匙串项
        guard addStatus == errSecMissingEntitlement || status == errSecMissingEntitlement else {
            return false
        }
        UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
        if let fileURL = fallbackFileURL {
            do {
                let dir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var dirValues = URLResourceValues()
                dirValues.isExcludedFromBackup = true
                var mutableDir = dir
                try? mutableDir.setResourceValues(dirValues)
                try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var fileValues = URLResourceValues()
                fileValues.isExcludedFromBackup = true
                var mutableFile = fileURL
                try? mutableFile.setResourceValues(fileValues)
                return true
            } catch {
                return false
            }
        }
        return false
    }

    static func updateToken(_ token: String, userid: String) {
        guard let existing = load(), existing.userid == userid else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: "",
            token: token, userid: existing.userid, caption: existing.caption,
            bizid: existing.bizid, roleIDs: existing.roleIDs, unit: existing.unit,
            totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
        ))
    }

    static func updateFromLogin(_ resp: LoginResp) {
        guard let existing = load(), existing.userid == resp.userid else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: "",
            token: resp.token, userid: resp.userid,
            caption: resp.caption.isEmpty ? existing.caption : resp.caption,
            bizid: resp.bizid.isEmpty ? existing.bizid : resp.bizid,
            roleIDs: resp.roleIDs.isEmpty ? existing.roleIDs : resp.roleIDs,
            unit: existing.unit,
            totalLoginHours: resp.totalLoginHours.isEmpty ? existing.totalLoginHours : resp.totalLoginHours,
            lastLogin: resp.lastLogin.isEmpty ? existing.lastLogin : resp.lastLogin
        ))
    }

    static func updateUnit(_ unit: String) {
        guard !unit.isEmpty, let existing = load(), existing.unit != unit else { return }
        save(PersistedSession(
            server: existing.server, user: existing.user, password: "",
            token: existing.token, userid: existing.userid, caption: existing.caption,
            bizid: existing.bizid, roleIDs: existing.roleIDs, unit: unit,
            totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
        ))
    }

    static func updatePassword(_ password: String, for user: String) {
        // 密码不再存入 PersistedSession，保持签名兼容
        _ = password
        _ = user
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
        if let fileURL = fallbackFileURL { try? FileManager.default.removeItem(at: fileURL) }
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
        let saved: Bool
        if status == errSecSuccess {
            saved = true
        } else {
            if status != errSecItemNotFound {
                SecItemDelete(request as CFDictionary)
            }
            var item = request
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            saved = (SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        }
        if saved, read(account: Net.server)?.user == trimmed {
            SecItemDelete(query(Net.server) as CFDictionary)
        }
        return saved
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
