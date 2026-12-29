import Foundation
import CryptoKit

/// 認証ヘッダーの組み立て。
/// ログインはデバイスコード方式のOAuth Bearerと
/// Cookieログイン（CookieAuth）の2方式。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// 応答キャッシュをアカウント状態ごとに分けるための識別子。
    /// ログイン／ログアウト／アカウント切替の直後に、切替前の
    /// 応答（アカウント表示・登録チャンネル・履歴等）がTTL内
    /// 残って返らないよう、キャッシュキーへ含める。
    /// 認証情報そのものはキーへ入れずハッシュだけを使う。
    /// OAuthはアクセストークンの定期更新でキャッシュが毎回
    /// 無効化されないよう、リフレッシュトークン側で識別する
    /// （無い場合だけアクセストークン）。
    /// visitorDataはゲスト用を含める。取得した直後に、
    /// 旧文脈の応答を返さないため
    static var responseCacheScope: String {
        return "oauth=\(fingerprint(oauthIdentity))"
            + "|cookie=\(fingerprint(cookieIdentity))"
            + "|guestVisitor="
            + fingerprint(Settings.guestVisitorData)
    }

    /// ログイン状態そのものの識別子。設定シートを開いた時と
    /// 閉じた時で比べ、ログイン／ログアウト／アカウント切替が
    /// あった時だけ個人向け表示を取り直すために使う。
    /// visitorDataはログインと無関係に取得され得るため含めない
    static var loginScope: String {
        "oauth=\(fingerprint(oauthIdentity))"
            + "|cookie=\(fingerprint(cookieIdentity))"
    }

    private static var cookieIdentity: String {
        CookieAuth.cookies["SAPISID"] ?? ""
    }

    private static var oauthIdentity: String {
        Settings.oauthRefreshToken.isEmpty
            ? Settings.oauthAccessToken
            : Settings.oauthRefreshToken
    }

    private static func fingerprint(_ value: String) -> String {
        guard !value.isEmpty else { return "-" }
        return SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// OAuth Bearerだけを付ける。
    /// TV発行トークンはTVHTML5文脈とだけ組み合わせる。
    /// WEB/MWEB文脈に付けると400になるため、呼び出し側は
    /// TV文脈でのみ使うこと。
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
}
