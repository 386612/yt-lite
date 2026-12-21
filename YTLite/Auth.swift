import Foundation
import CryptoKit

/// 認証ヘッダーの組み立て。
/// デバイスコード方式のOAuth Bearerと、Cookie貼り付け方式の
/// SAPISIDHASH認証の2系統。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// 応答キャッシュをアカウント状態ごとに分けるための識別子。
    /// ログイン／ログアウト／アカウント切替の直後に、切替前の
    /// 応答（アカウント表示・登録チャンネル・履歴等）がTTL内
    /// 残って返らないよう、キャッシュキーへ含める。
    /// 認証情報そのものはキーへ入れずハッシュだけを使う。
    /// OAuthはアクセストークンの定期更新でキャッシュが毎回
    /// 無効化されないよう、リフレッシュトークン側で識別する
    /// （無い場合だけアクセストークン）。Cookieは文字列全体で
    /// 識別するので、再ログインで文字列が変われば取り直す。
    /// ゲスト時はvisitorDataでセッションを区別する
    static var responseCacheScope: String {
        let oauth = Settings.oauthRefreshToken.isEmpty
            ? Settings.oauthAccessToken
            : Settings.oauthRefreshToken
        return "oauth=\(fingerprint(oauth))"
            + "|cookie=\(fingerprint(Settings.cookies))"
            + "|visitor=\(fingerprint(Settings.visitorData))"
    }

    private static func fingerprint(_ value: String) -> String {
        guard !value.isEmpty else { return "-" }
        return SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// OAuth Bearerだけを付ける（Cookieへ落とさない）。
    /// TV発行トークンはTVHTML5文脈とだけ組み合わせる。
    /// WEB/MWEB文脈に付けると400になり、逆にTV文脈へ
    /// Cookie（SAPISIDHASH）を付けても認証が通らないため、
    /// 呼び出し側は文脈ごとにどちらか一方だけを使うこと。
    /// 更新失敗時は false（ゲスト扱い。別方式へ落とさない）。
    /// forceRefresh は 401/403 を受けた時の再試行用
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
    /// WEB/MWEB/WEB_REMIX文脈専用（TVHTML5文脈には付けない）。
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
