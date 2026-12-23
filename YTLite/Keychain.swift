import Foundation
import Security

/// 認証情報（OAuth トークン）の保存。
/// Keychain を優先し、使えない環境（LiveContainer 等で弾かれる場合）では
/// UserDefaults にフォールバックする。既存の UserDefaults 値があれば
/// 読み取り時に Keychain へ移行して平文を消す。
enum SecureStore {

    private static let service = "com.386612.ytlite"

    /// 読み取りキャッシュ。再生解決のたびにトークンを何度も
    /// 読むため、KeychainへのIPCを初回だけにする（書き込みで更新）
    private static var cache: [String: String] = [:]
    private static let cacheLock = NSLock()

    static func string(forKey key: String) -> String {
        cacheLock.lock()
        let cached = cache[key]
        cacheLock.unlock()
        if let cached { return cached }
        let value: String
        if let stored = keychainRead(key), !stored.isEmpty {
            value = stored
        } else {
            let legacy = UserDefaults.standard.string(forKey: key) ?? ""
            if !legacy.isEmpty, keychainWrite(key, value: legacy) {
                UserDefaults.standard.removeObject(forKey: key)
            }
            value = legacy
        }
        cacheLock.lock()
        cache[key] = value
        cacheLock.unlock()
        return value
    }

    static func setString(_ value: String, forKey key: String) {
        cacheLock.lock()
        cache[key] = value
        cacheLock.unlock()
        if value.isEmpty {
            keychainDelete(key)
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        if keychainWrite(key, value: value) {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    /// キーの値をKeychainとUserDefaultsの両方から消す。
    /// 旧Cookie消去移行用に、存在したかと消去成否を返す。
    /// Keychain側は「項目なし」も消去済みとして成功扱い
    static func deleteValue(
        forKey key: String) -> (existed: Bool, succeeded: Bool) {
        let existedInKeychain = keychainRead(key) != nil
        let existedInDefaults =
            UserDefaults.standard.object(forKey: key) != nil
        let keychainOK = keychainDelete(key)
        UserDefaults.standard.removeObject(forKey: key)
        cacheLock.lock()
        cache[key] = ""
        cacheLock.unlock()
        return (existedInKeychain || existedInDefaults,
                keychainOK)
    }

    // MARK: - Keychain 本体

    private static func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    private static func keychainRead(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private static func keychainWrite(_ key: String, value: String) -> Bool {
        let data = Data(value.utf8)
        let query = baseQuery(key)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    private static func keychainDelete(_ key: String) -> Bool {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        return status == errSecSuccess
            || status == errSecItemNotFound
    }
}
