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
    /// UserDefaults書き込みの直列化用。cacheLock保持下で
    /// UserDefaultsを書くと、変更通知を受けたSwiftUI側が
    /// 描画ロック待ちになり、描画中のメイン側がcacheLock
    /// 待ちになる循環デッドロックが起きる（実機ログで確認）。
    /// 書き込み順序はこのロックで保ち、cacheLockは
    /// UserDefaults操作の前に離す
    private static let defaultsLock = NSLock()

    static func string(forKey key: String) -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cache[key] { return cached }
        let (stored, status) = keychainRead(key)
        // UserDefaults側に値がある場合は、Keychain書き込み
        // 失敗時のフォールバック（新しい値）か、削除失敗時の
        // 空文字マーカー（消したはずの値）のどちらか。
        // Keychain側の古い値を優先すると、更新前のトークンや
        // ログアウト済みトークンが再起動後に復活するため、
        // 両方ある時はUserDefaults側を正として移行を試みる
        if UserDefaults.standard.object(forKey: key) != nil {
            let fallback =
                UserDefaults.standard.string(forKey: key) ?? ""
            if fallback.isEmpty {
                // 削除マーカー。Keychain側の削除を再試行し、
                // 消せたらマーカーも消す
                if keychainDelete(key) {
                    // cacheLock保持下で書くとSwiftUI側と
                    // 循環待ちになるためメインへ逃がす
                    DispatchQueue.main.async {
                        UserDefaults.standard
                            .removeObject(forKey: key)
                    }
                }
                keychainPersisted.remove(key)
                cache[key] = ""
                return ""
            }
            if keychainWrite(key, value: fallback) {
                DispatchQueue.main.async {
                    UserDefaults.standard
                        .removeObject(forKey: key)
                }
                keychainPersisted.insert(key)
            } else {
                keychainPersisted.remove(key)
            }
            cache[key] = fallback
            return fallback
        }
        if let stored, !stored.isEmpty {
            keychainPersisted.insert(key)
            cache[key] = stored
            return stored
        }
        // 「無い」以外の読み取り失敗（初回ロック解除前等）は
        // 空文字をキャッシュしない。キャッシュすると、その
        // セッション中ずっと未ログイン扱いになってしまう
        if status != errSecItemNotFound, status != errSecSuccess {
            return ""
        }
        cache[key] = ""
        return ""
    }

    static func setString(_ value: String, forKey key: String) {
        defaultsLock.lock()
        defer { defaultsLock.unlock() }
        cacheLock.lock()
        // 同じ値がKeychainに保存済みなら書き直さない
        // （refresh tokenが更新応答で同値のまま返る場合等）
        if !value.isEmpty, cache[key] == value,
           keychainPersisted.contains(key) {
            cacheLock.unlock()
            return
        }
        cache[key] = value
        if value.isEmpty {
            keychainPersisted.remove(key)
            let deleted = keychainDelete(key)
            cacheLock.unlock()
            if deleted {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                // 削除できなかった分が再起動後に復活しない
                // よう、空文字マーカーを残す（読み取り時に
                // 削除を再試行する）
                UserDefaults.standard.set("", forKey: key)
            }
            return
        }
        if keychainWrite(key, value: value) {
            keychainPersisted.insert(key)
            cacheLock.unlock()
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            keychainPersisted.remove(key)
            cacheLock.unlock()
            UserDefaults.standard.set(value, forKey: key)
            // Keychain側に古い値が残っていると、再起動後に
            // そちらが読まれて旧トークンが復活し得るため、
            // 消せる分は消しておく（消せなくても読み取り側が
            // UserDefaults側を優先する）
            keychainDelete(key)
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

    /// 値とステータスを返す。「無い」（errSecItemNotFound）と
    /// その他の失敗を区別するため（失敗を空文字として
    /// キャッシュしない）
    private static func keychainRead(
        _ key: String) -> (value: String?, status: OSStatus) {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return (nil, status)
        }
        return (String(data: data, encoding: .utf8), status)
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
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess { return true }
        // 更新と追加の間に他経路が入れた場合は更新で上書きする
        // （追加失敗のまま古い値が残るのを防ぐ）
        if addStatus == errSecDuplicateItem {
            return SecItemUpdate(query as CFDictionary,
                                 update as CFDictionary)
                == errSecSuccess
        }
        return false
    }

    @discardableResult
    private static func keychainDelete(_ key: String) -> Bool {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        return status == errSecSuccess
            || status == errSecItemNotFound
    }
}
