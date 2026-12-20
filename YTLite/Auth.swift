import Foundation
import CryptoKit

/// 認証ヘッダーの組み立て。
/// デバイスコード方式のOAuth Bearerと、Cookie貼り付け方式の
/// SAPISIDHASH認証の2系統。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// OAuthトークンがあればBearerを付ける（期限切れならここで自動更新）。
    /// 無ければCookie認証（SAPISIDHASH）を試す。
    /// 付けられたら true。未ログイン・更新失敗時は false（ゲスト扱い）。
    /// forceRefresh は 401/403 を受けた時の再試行用。
    @discardableResult
    static func applyAsync(to request: inout URLRequest,
                           forceRefresh: Bool = false) async -> Bool {
        if await applyOAuth(to: &request, forceRefresh: forceRefresh) {
            return true
        }
        return applyCookie(to: &request)
    }

    /// OAuth Bearerだけを付ける（Cookieへ落とさない）。
    /// tracking URLを返した応答の認証方式と送信時の認証を
    /// 一致させる必要がある経路用（サーバー履歴）
    @discardableResult
    static func applyOAuth(to request: inout URLRequest,
                           forceRefresh: Bool = false) async -> Bool {
        guard let token = await OAuth.ensureValidToken(
            forceRefresh: forceRefresh) else { return false }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        return true
    }

    /// Cookie文字列からSAPISIDを取り出してSAPISIDHASH認証を付ける。
    /// 形式: Authorization: SAPISIDHASH <unix秒>_<sha1("<秒> <SAPISID> <origin>")>
    /// originは接続先に合わせる（Musicはmusic.youtube.comで
    /// ハッシュを作らないと認証が通らない）
    @discardableResult
    static func applyCookie(to request: inout URLRequest,
                            origin: String? = nil) -> Bool {
        let origin = origin ?? Self.origin
        let cookies = Settings.cookies
        guard !cookies.isEmpty,
              let sapisid = cookieValue(named: "SAPISID", in: cookies)
                ?? cookieValue(named: "__Secure-3PAPISID", in: cookies)
        else { return false }
        let timestamp = Int(Date().timeIntervalSince1970)
        let digest = Insecure.SHA1.hash(
            data: Data("\(timestamp) \(sapisid) \(origin)".utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        request.setValue("SAPISIDHASH \(timestamp)_\(hash)",
                         forHTTPHeaderField: "Authorization")
        request.setValue(cookies, forHTTPHeaderField: "Cookie")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        return true
    }

    private static func cookieValue(named name: String,
                                    in cookies: String) -> String? {
        for part in cookies.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            if pair[0].trimmingCharacters(in: .whitespaces) == name {
                let value = pair[1].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }
}
