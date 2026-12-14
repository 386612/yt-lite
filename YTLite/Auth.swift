import Foundation
import CryptoKit

/// 認証ヘッダーの組み立て。
/// 優先順位: OAuth Bearer トークン（デバイスコード方式、OAuth.swift）
/// → Cookie + SAPISIDHASH → ゲスト（何も付けない）。
enum Auth {

    static let origin = "https://www.youtube.com"

    /// Cookie 文字列から指定名の値を取り出す
    static func cookieValue(_ name: String, in cookieString: String) -> String? {
        for part in cookieString.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[pair.startIndex..<eq])
            if key == name {
                return String(pair[pair.index(after: eq)...])
            }
        }
        return nil
    }

    /// "SAPISIDHASH <ts>_<sha1(ts + ' ' + SAPISID + ' ' + origin)>"
    static func sapisidHash(cookieString: String) -> String? {
        let sapisid = cookieValue("SAPISID", in: cookieString)
            ?? cookieValue("__Secure-3PAPISID", in: cookieString)
            ?? cookieValue("__Secure-1PAPISID", in: cookieString)
        guard let sapisid, !sapisid.isEmpty else { return nil }
        let timestamp = Int(Date().timeIntervalSince1970)
        let input = "\(timestamp) \(sapisid) \(origin)"
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "SAPISIDHASH \(timestamp)_\(hex)"
    }

    /// 認証ヘッダーを付ける。OAuth トークンがあれば Bearer を優先し
    /// （期限切れならここで自動更新）、無ければ Cookie 経路に落ちる。
    static func applyAsync(to request: inout URLRequest) async {
        if let token = await OAuth.ensureValidToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
            request.setValue(origin, forHTTPHeaderField: "X-Origin")
            return
        }
        apply(to: &request)
    }

    /// Cookie 認証ヘッダーを付ける（Cookie 未設定なら何もしない）
    static func apply(to request: inout URLRequest) {
        let cookies = Settings.cookies.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookies.isEmpty else { return }
        request.setValue(cookies, forHTTPHeaderField: "Cookie")
        if let hash = sapisidHash(cookieString: cookies) {
            request.setValue(hash, forHTTPHeaderField: "Authorization")
        }
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
    }
}
