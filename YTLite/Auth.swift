import Foundation

/// 認証ヘッダーの組み立て。デバイスコード方式のOAuth Bearerのみ
/// （Cookie貼り付けログインは廃止。保存値は起動時に掃除する）。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// OAuthトークンがあればBearerを付ける（期限切れならここで自動更新）。
    /// 付けられたら true。未ログイン・更新失敗時は false（ゲスト扱い）。
    /// forceRefresh は 401/403 を受けた時の再試行用。
    @discardableResult
    static func applyAsync(to request: inout URLRequest,
                           forceRefresh: Bool = false) async -> Bool {
        guard let token = await OAuth.ensureValidToken(
            forceRefresh: forceRefresh) else { return false }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        return true
    }
}
