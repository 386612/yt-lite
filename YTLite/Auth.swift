import Foundation

/// 認証ヘッダーの組み立て。デバイスコード方式のOAuth Bearerのみ
/// （Cookie貼り付けログインは廃止。保存値は起動時に掃除する）。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// OAuthトークンがあればBearerを付ける（期限切れならここで自動更新）。
    /// 無ければ何も付けない（ゲスト）。
    static func applyAsync(to request: inout URLRequest) async {
        guard let token = await OAuth.ensureValidToken() else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
    }
}
