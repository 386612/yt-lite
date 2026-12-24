import Foundation
import Security

/// 認証情報（OAuth トークン）の保存。
/// Keychain を優先し、使えない環境（LiveContainer 等で弾かれる場合）では
/// UserDefaults にフォールバックする。既存の UserDefaults 値があれば
/// 読み取り時に Keychain へ移行して平文を消す。
enum SecureStore {

    private static let service = "com.386612.ytlite"

    /// 読み取りキャッシュ。再生解決のたびにトークンを何度も
    /// 読むため、KeychainへのIPCを初回だけにする（書き込みで更新）。
    /// 初回読み取りと書き込みはロック保持下で行い、並行した
    /// 初回読み取りでKeychain読みが重複しないようにする
    /// （書き込みはトークン更新時だけのため、読み取りを
    /// 待たせるのはその短時間だけ）
    private static var cache: [String: String] = [:]
    /// Keychainへ保存済みと分かっているキー（同一値の
    /// 再書き込みでKeychain IPCを省くため。フォールバックで
    /// UserDefaultsにしか無いキーは含めず、次回書き込みで
    /// 従来通りKeychainへの移行を試す）
    private static var keychainPersisted: Set<String> = []
    private static let cacheLock = NSLock()

    static func string(forKey key: String) -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cache[key] { return cached }
        let value: String
        if let stored = keychainRead(key), !stored.isEmpty {
            value = stored
            keychainPersisted.insert(key)
        } else {
            let legacy = UserDefaults.standard.string(forKey: key) ?? ""
            if !legacy.isEmpty, keychainWrite(key, value: legacy) {
                UserDefaults.standard.removeObject(forKey: key)
                keychainPersisted.insert(key)
            }
            value = legacy
        }
        cache[key] = value
        return value
    }

    static func setString(_ value: String, forKey key: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // 同じ値がKeychainに保存済みなら書き直さない
        // （refresh tokenが更新応答で同値のまま返る場合等）
        if !value.isEmpty, cache[key] == value,
           keychainPersisted.contains(key) {
            return
        }
        cache[key] = value
        if value.isEmpty {
            keychainDelete(key)
            keychainPersisted.remove(key)
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        if keychainWrite(key, value: value) {
            keychainPersisted.insert(key)
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            keychainPersisted.remove(key)
            UserDefaults.standard.set(value, forKey: key)
        }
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
