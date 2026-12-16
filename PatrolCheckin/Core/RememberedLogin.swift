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
    private static let activeHintDefaultsKey = "com.patrol.checkin.session.hasActive"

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

    private static let cacheLock = NSLock()
    private static var hasLoadedCache = false
    private static var cachedValue: PersistedSession?
    private static var fallbackCleaned = false
    private static var writeGeneration: UInt64 = 0
    static let ioQueue = DispatchQueue(label: "com.patrol.checkin.session.keychain", qos: .utility)

    @discardableResult
    private static func setCached(_ value: PersistedSession?, bumpGeneration: Bool = false) -> UInt64 {
        cacheLock.lock()
        cachedValue = value
        hasLoadedCache = true
        if bumpGeneration { writeGeneration &+= 1 }
        let gen = writeGeneration
        cacheLock.unlock()
        return gen
    }

    private static func currentWriteGeneration() -> UInt64 {
        cacheLock.lock()
        let gen = writeGeneration
        cacheLock.unlock()
        return gen
    }

    static func load() -> PersistedSession? {
        cacheLock.lock()
        if hasLoadedCache {
            let hit = cachedValue
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        // Fast-path: skip Keychain IPC on cold launch when app explicitly knows user is logged out
        if UserDefaults.standard.object(forKey: activeHintDefaultsKey) != nil,
           !UserDefaults.standard.bool(forKey: activeHintDefaultsKey) {
            setCached(nil)
            return nil
        }
        var request = baseQuery
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecSuccess,
           let data = result as? Data,
           let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
           session.server == Net.server,
           !session.token.isEmpty,
           !session.userid.isEmpty {
            setCached(session)
            return session
        }
        if status == errSecInteractionNotAllowed {
            // Do not permanently cache `nil` while Keychain is locked (e.g. background launch before first unlock)
            return nil
        }
        if let fileURL = fallbackFileURL,
           let data = try? Data(contentsOf: fileURL),
           let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
           session.server == Net.server,
           !session.token.isEmpty,
           !session.userid.isEmpty {
            setCached(session)
            return session
        }
        if let data = UserDefaults.standard.data(forKey: fallbackDefaultsKey),
           let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
           session.server == Net.server,
           !session.token.isEmpty,
           !session.userid.isEmpty {
            setCached(session)
            return session
        }
        setCached(nil)
        return nil
    }

    private static func sanitize(_ session: PersistedSession) -> PersistedSession {
        // 永不在 PersistedSession 中重复保存明文密码（记住密码统一由 RememberedLogin 钥匙串独立保管）
        PersistedSession(
            server: session.server, user: session.user, password: "",
            token: session.token, userid: session.userid, caption: session.caption,
            bizid: session.bizid, roleIDs: session.roleIDs, unit: session.unit,
            totalLoginHours: session.totalLoginHours, lastLogin: session.lastLogin
        )
    }

    @discardableResult
    private static func writeKeychain(_ sanitized: PersistedSession) -> Bool {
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
            cacheLock.lock()
            let shouldClean = !fallbackCleaned
            fallbackCleaned = true
            cacheLock.unlock()
            if shouldClean {
                UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
                if let fileURL = fallbackFileURL { try? FileManager.default.removeItem(at: fileURL) }
            }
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
                cacheLock.lock()
                fallbackCleaned = false
                cacheLock.unlock()
                return true
            } catch {
                return false
            }
        }
        return false
    }

    @discardableResult
    static func save(_ session: PersistedSession) -> Bool {
        let sanitized = sanitize(session)
        UserDefaults.standard.set(true, forKey: activeHintDefaultsKey)
        let gen = setCached(sanitized, bumpGeneration: true)
        return ioQueue.sync {
            guard currentWriteGeneration() == gen else { return true }
            return writeKeychain(sanitized)
        }
    }

    static func saveAsync(_ session: PersistedSession) {
        let sanitized = sanitize(session)
        UserDefaults.standard.set(true, forKey: activeHintDefaultsKey)
        let gen = setCached(sanitized, bumpGeneration: true)
        ioQueue.async {
            guard currentWriteGeneration() == gen else { return }
            _ = writeKeychain(sanitized)
        }
    }

    private static func mutateCachedSession(_ transform: (PersistedSession) -> PersistedSession?) {
        _ = load()
        cacheLock.lock()
        guard let existing = cachedValue, let updated = transform(existing) else {
            cacheLock.unlock()
            return
        }
        let sanitized = sanitize(updated)
        cachedValue = sanitized
        hasLoadedCache = true
        writeGeneration &+= 1
        let gen = writeGeneration
        cacheLock.unlock()
        UserDefaults.standard.set(true, forKey: activeHintDefaultsKey)
        ioQueue.async {
            guard currentWriteGeneration() == gen else { return }
            _ = writeKeychain(sanitized)
        }
    }

    static func updateToken(_ token: String, userid: String) {
        mutateCachedSession { existing in
            guard existing.userid == userid else { return nil }
            return PersistedSession(
                server: existing.server, user: existing.user, password: "",
                token: token, userid: existing.userid, caption: existing.caption,
                bizid: existing.bizid, roleIDs: existing.roleIDs, unit: existing.unit,
                totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
            )
        }
    }

    static func updateFromLogin(_ resp: LoginResp) {
        mutateCachedSession { existing in
            guard existing.userid == resp.userid else { return nil }
            return PersistedSession(
                server: existing.server, user: existing.user, password: "",
                token: resp.token, userid: resp.userid,
                caption: resp.caption.isEmpty ? existing.caption : resp.caption,
                bizid: resp.bizid.isEmpty ? existing.bizid : resp.bizid,
                roleIDs: resp.roleIDs.isEmpty ? existing.roleIDs : resp.roleIDs,
                unit: existing.unit,
                totalLoginHours: resp.totalLoginHours.isEmpty ? existing.totalLoginHours : resp.totalLoginHours,
                lastLogin: resp.lastLogin.isEmpty ? existing.lastLogin : resp.lastLogin
            )
        }
    }

    static func updateUnit(_ unit: String) {
        guard !unit.isEmpty else { return }
        mutateCachedSession { existing in
            guard existing.unit != unit else { return nil }
            return PersistedSession(
                server: existing.server, user: existing.user, password: "",
                token: existing.token, userid: existing.userid, caption: existing.caption,
                bizid: existing.bizid, roleIDs: existing.roleIDs, unit: unit,
                totalLoginHours: existing.totalLoginHours, lastLogin: existing.lastLogin
            )
        }
    }

    static func updatePassword(_ password: String, for user: String) {
        // 密码不再存入 PersistedSession，保持签名兼容
        _ = password
        _ = user
    }

    static func clear() {
        UserDefaults.standard.set(false, forKey: activeHintDefaultsKey)
        cacheLock.lock()
        cachedValue = nil
        hasLoadedCache = true
        fallbackCleaned = false
        writeGeneration &+= 1
        let gen = writeGeneration
        cacheLock.unlock()
        ioQueue.async {
            guard currentWriteGeneration() == gen else { return }
            SecItemDelete(baseQuery as CFDictionary)
            UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
            if let fileURL = fallbackFileURL { try? FileManager.default.removeItem(at: fileURL) }
        }
    }

    /// 彻底卸载重装时同步清理系统钥匙串中残留的会话（iOS 卸载 App 默认不删除钥匙串项）。
    static func purgeAllKeychainItemsSynchronously() {
        cacheLock.lock()
        cachedValue = nil
        hasLoadedCache = true
        fallbackCleaned = false
        writeGeneration &+= 1
        cacheLock.unlock()
        UserDefaults.standard.removeObject(forKey: activeHintDefaultsKey)
        UserDefaults.standard.removeObject(forKey: fallbackDefaultsKey)
        ioQueue.sync {
            let serviceQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service
            ]
            SecItemDelete(serviceQuery as CFDictionary)
            if let fileURL = fallbackFileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }
}

enum RememberedLogin {
    private struct Credential: Codable {
        let user: String
        let password: String
    }

    private static let cacheLock = NSLock()
    private static var cachedPasswords: [String: String?] = [:]
    private static var writeGenerations: [String: UInt64] = [:]
    private static var legacyChecked = false
    private static let ioQueue = DispatchQueue(label: "com.patrol.checkin.login.keychain", qos: .utility)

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
        let k = key(for: trimmed)
        cacheLock.lock()
        if let hit = cachedPasswords[k] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        let (primaryCred, primaryLocked) = readWithStatus(account: k)
        let (legacyCred, legacyLocked) = primaryCred == nil ? readWithStatus(account: Net.server) : (nil, false)
        if primaryLocked || legacyLocked {
            // Keychain locked: do not permanently cache `nil`
            return nil
        }
        let credential = primaryCred ?? legacyCred
        let resolved = credential?.user == trimmed ? credential?.password : nil
        cacheLock.lock()
        if cachedPasswords[k] == nil {
            cachedPasswords.updateValue(resolved, forKey: k)
        }
        let result = cachedPasswords[k] ?? resolved
        cacheLock.unlock()
        return result
    }

    private static func withCacheLock<T>(_ body: () -> T) -> T {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return body()
    }

    /// Off-main-thread Keychain read so LoginView & account switch never stall @MainActor.
    static func passwordAsync(for user: String) async -> String? {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let k = key(for: trimmed)
        if let hit = withCacheLock({ cachedPasswords[k] }) {
            return hit
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let value = password(for: trimmed)
                continuation.resume(returning: value)
            }
        }
    }

    static func saveAsyncResult(user: String, password: String) async -> Bool {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let k = key(for: trimmed)
        let gen: UInt64 = withCacheLock {
            cachedPasswords.updateValue(password, forKey: k)
            writeGenerations[k, default: 0] &+= 1
            return writeGenerations[k, default: 0]
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let current = withCacheLock { writeGenerations[k, default: 0] }
                guard current == gen else {
                    continuation.resume(returning: true)
                    return
                }
                let ok = writeKeychain(trimmed: trimmed, key: k, password: password)
                continuation.resume(returning: ok)
            }
        }
    }

    private static func key(for user: String) -> String { Net.server + "\n" + user }

    private static func read(account: String) -> Credential? {
        readWithStatus(account: account).credential
    }

    private static func readWithStatus(account: String) -> (credential: Credential?, locked: Bool) {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecInteractionNotAllowed {
            return (nil, true)
        }
        guard status == errSecSuccess,
              let data = result as? Data else { return (nil, false) }
        return (try? JSONDecoder().decode(Credential.self, from: data), false)
    }

    @discardableResult
    private static func writeKeychain(trimmed: String, key k: String, password: String) -> Bool {
        guard let data = try? JSONEncoder().encode(Credential(user: trimmed, password: password)) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let request = query(k)
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        let saved: Bool
        if status == errSecSuccess {
            saved = true
        } else if status == errSecInteractionNotAllowed {
            saved = false
        } else {
            if status != errSecItemNotFound && status != errSecMissingEntitlement {
                SecItemDelete(request as CFDictionary)
            }
            var item = request
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            saved = (SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        }
        cacheLock.lock()
        let checkLegacy = saved && !legacyChecked
        if checkLegacy { legacyChecked = true }
        cacheLock.unlock()
        if checkLegacy, read(account: Net.server)?.user == trimmed {
            SecItemDelete(query(Net.server) as CFDictionary)
        }
        return saved
    }

    @discardableResult
    static func save(user: String, password: String) -> Bool {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let k = key(for: trimmed)
        let gen: UInt64 = withCacheLock {
            cachedPasswords.updateValue(password, forKey: k)
            writeGenerations[k, default: 0] &+= 1
            return writeGenerations[k, default: 0]
        }
        return ioQueue.sync {
            let current = withCacheLock { writeGenerations[k, default: 0] }
            guard current == gen else { return true }
            return writeKeychain(trimmed: trimmed, key: k, password: password)
        }
    }

    static func saveAsync(user: String, password: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let k = key(for: trimmed)
        cacheLock.lock()
        cachedPasswords.updateValue(password, forKey: k)
        writeGenerations[k, default: 0] &+= 1
        let gen = writeGenerations[k, default: 0]
        cacheLock.unlock()
        ioQueue.async {
            cacheLock.lock()
            let current = writeGenerations[k, default: 0]
            cacheLock.unlock()
            guard current == gen else { return }
            _ = writeKeychain(trimmed: trimmed, key: k, password: password)
        }
    }

    static func clear(user: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let k = key(for: trimmed)
        cacheLock.lock()
        cachedPasswords.updateValue(nil, forKey: k)
        writeGenerations[k, default: 0] &+= 1
        let gen = writeGenerations[k, default: 0]
        cacheLock.unlock()
        ioQueue.async {
            cacheLock.lock()
            let current = writeGenerations[k, default: 0]
            cacheLock.unlock()
            guard current == gen else { return }
            SecItemDelete(query(k) as CFDictionary)
            if read(account: Net.server)?.user == trimmed {
                SecItemDelete(query(Net.server) as CFDictionary)
            }
        }
    }

    /// 彻底卸载重装时同步清理系统钥匙串中残留的记住密码。
    static func purgeAllKeychainItemsSynchronously() {
        cacheLock.lock()
        cachedPasswords.removeAll()
        writeGenerations.removeAll()
        legacyChecked = false
        cacheLock.unlock()
        ioQueue.sync {
            let serviceQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.patrol.checkin.login"
            ]
            SecItemDelete(serviceQuery as CFDictionary)
        }
    }
}

/// 区分「覆盖安装更新」与「彻底卸载后重装」：
/// - iOS 覆盖更新会保留 `UserDefaults`，登录态与厂区保持无缝延续；
/// - iOS 卸载 App 会清空 `UserDefaults`，但系统钥匙串（Keychain）默认仍残留在该设备本机。
/// 启动首帧检测若 `UserDefaults` 无任何历史安装标记，说明是全新安装或卸载重装，立即同步清空本机残留钥匙串。
enum AppInstallGuard {
    static let installMarkerKey = "com.patrol.checkin.installMarker.v1"

    private static let legacyInstallationKeys: [String] = [
        "com.patrol.checkin.session.hasActive",
        "com.patrol.checkin.session.fallback",
        "user",
        "recentAccounts",
        "rememberPassword",
        "autoLogin",
        "appAppearanceMode"
    ]

    @discardableResult
    static func purgeKeychainIfFreshInstall(
        defaults: UserDefaults = .standard,
        purgeAction: () -> Void = {
            PersistedSession.purgeAllKeychainItemsSynchronously()
            RememberedLogin.purgeAllKeychainItemsSynchronously()
        }
    ) -> Bool {
        if defaults.bool(forKey: installMarkerKey) {
            return false
        }
        let hasLegacyState = legacyInstallationKeys.contains { defaults.object(forKey: $0) != nil }
        if hasLegacyState {
            defaults.set(true, forKey: installMarkerKey)
            return false
        }
        purgeAction()
        defaults.set(true, forKey: installMarkerKey)
        return true
    }
}
