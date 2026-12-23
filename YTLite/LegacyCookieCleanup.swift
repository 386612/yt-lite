import Foundation
import WebKit

/// Cookieログイン削除（第7段階）に伴う、既存Cookieの
/// 消去移行。旧版で保存されたCookie文字列・アカウント用
/// visitorData・dataSyncId・WebView側ログイン状態を、
/// 起動初期（何かがCookieを読む前）に1回だけ消す。
/// OAuthトークン、guestVisitorData、Musicキャッシュ、
/// ダウンロード、リンク追加プレイリストは消さない。
/// 完了フラグはWebView側の非同期消去が終わってから立てる
/// （途中でアプリが終了したら次回起動で再試行する。
/// 同期分は消去済みでもWebView分だけ再実行される）。
enum LegacyCookieCleanup {

    private static let doneKey =
        "ytlite.cookieRemovalMigration.v1"

    /// Appのinitから、他の初期化より先に呼ぶこと
    static func runIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }

        // 保存済みCookie文字列（Keychain／UserDefaults両方）
        let cookie = SecureStore.deleteValue(
            forKey: "ytlite.cookies")
        // アカウント用visitorData／dataSyncId／旧visitorData
        let legacyKeys = [
            "ytlite.accountVisitorData",
            "ytlite.accountDataSyncId",
            "ytlite.visitorData",
        ]
        var hadLegacyAuthData = cookie.existed
        for key in legacyKeys {
            if let value = defaults.string(forKey: key),
               !value.isEmpty {
                hadLegacyAuthData = true
            }
            defaults.removeObject(forKey: key)
        }

        if hadLegacyAuthData {
            // Cookieアカウントで取得したフィード表示を残さない
            FeedCache.clear()
            // OAuthログインが無い場合、アカウントアイコンは
            // Cookieアカウントのものなので消す
            if !OAuth.isLoggedIn {
                Settings.accountAvatarURL = ""
            }
        }

        // 共有CookieストレージのYouTube/Google系分
        clearSharedCookies()

        // WebView側（旧Cookieログイン画面のログイン状態含む）。
        // 非同期消去の完了後にだけ完了フラグを立てる。
        // Keychain消去に失敗していたらフラグを立てず、
        // 次回起動で再試行する
        let keychainOK = cookie.succeeded
        WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast) {
            if keychainOK {
                defaults.set(true, forKey: doneKey)
            }
        }
    }

    private static func clearSharedCookies() {
        let suffixes = [
            "youtube.com", "youtube-nocookie.com",
            "google.com", "googlevideo.com",
            "googleapis.com", "googleusercontent.com",
            "ytimg.com", "ggpht.com",
        ]
        let storage = HTTPCookieStorage.shared
        for cookie in storage.cookies ?? [] {
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                domain.removeFirst()
            }
            if suffixes.contains(where: {
                domain == $0 || domain.hasSuffix("." + $0)
            }) {
                storage.deleteCookie(cookie)
            }
        }
    }
}
