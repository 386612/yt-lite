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
    /// visitorDataはゲスト用・アカウント用を分けて含める。
    /// どちらかを取得・移行した直後に、旧文脈の応答を
    /// 返さないため
    static var responseCacheScope: String {
        return "oauth=\(fingerprint(oauthIdentity))"
            + "|cookie=\(fingerprint(Settings.cookies))"
            + "|guestVisitor="
            + fingerprint(Settings.guestVisitorData)
            + "|accountVisitor="
            + fingerprint(Settings.accountVisitorData)
    }

    /// ログイン状態そのものの識別子。設定シートを開いた時と
    /// 閉じた時で比べ、ログイン／ログアウト／アカウント切替が
    /// あった時だけ個人向け表示を取り直すために使う。
    /// visitorData（ゲスト用・アカウント用とも）はログインと
    /// 無関係に取得され得るため含めない。
    /// Cookieは文字列全体ではなく認証に使うSAPISIDで識別し、
    /// 同じアカウントで他のCookieだけ変わった場合は含めない
    static var loginScope: String {
        let sapisid = cookieSAPISID(in: Settings.cookies) ?? ""
        return "oauth=\(fingerprint(oauthIdentity))"
            + "|cookie=\(fingerprint(sapisid))"
    }

    /// OAuthアカウント同一性の識別子（トークンのハッシュ）。
    /// アカウント単位で覚えた記録（共有プレイリストが返る
    /// 文脈等）が別アカウントへ引き継がれないよう、
    /// 保存時と使用時で比べるために使う
    static var oauthScope: String {
        fingerprint(oauthIdentity)
    }

    /// Cookieアカウント同一性の識別子（SAPISIDのハッシュ）。
    /// visitorData取得・player応答保存の開始時と完了時で比べ、
    /// アカウント切替を跨いだ値を新しいアカウント側へ
    /// 保存しないために使う
    static var cookieScope: String {
        fingerprint(cookieSAPISID(in: Settings.cookies) ?? "")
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
              let sapisid = cookieSAPISID(in: cookies)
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

    /// Cookie文字列中のSAPISID（無ければ__Secure-3PAPISID）。
    /// アカウント同一性の判定と、認証を実際に付けられるかの
    /// 事前判定（visitorDataの文脈選択）に使う
    static func cookieSAPISID(in cookies: String) -> String? {
        cookieValue(named: "SAPISID", in: cookies)
            ?? cookieValue(named: "__Secure-3PAPISID", in: cookies)
    }

    /// 保存済みCookieで実際にSAPISIDHASH認証を付けられるか。
    /// Cookie文字列があってもSAPISIDが無ければゲスト扱い
    static var hasCookieAuth: Bool {
        cookieSAPISID(in: Settings.cookies) != nil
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
