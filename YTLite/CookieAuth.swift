import Foundation
import CryptoKit

/// Cookieログイン（第1段階）。
/// 最終形は「TVログインだけでもCookieログインだけでも
/// 全部使える」こと。第1段階では使い道をWEB guideの
/// 赤バッジ取得だけに絞り、他の経路は変えない。
/// CookieはKeychain（SecureStore）に保存する
enum CookieAuth {

    private static let storageKey = "ytlite.cookieAuth"
    private static let expiryKey = "ytlite.cookieAuthExpiry"

    /// 保存済みCookie（名前→値）
    static var cookies: [String: String] {
        let raw = SecureStore.string(forKey: storageKey)
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(
                with: data) as? [String: String]
        else { return [:] }
        return dict
    }

    static var isLoggedIn: Bool {
        // SAPISIDは未ログインでも付くため、ログイン済みを
        // 示すCookieと両方ある時だけログイン扱いにする
        let dict = cookies
        return !(dict["SAPISID"] ?? "").isEmpty
            && ["LOGIN_INFO", "SID", "SSID"].contains {
                !(dict[$0] ?? "").isEmpty
            }
    }

    /// WebViewのCookieストアからyoutube/google分を保存する。
    /// SAPISIDが無ければログイン未完了として保存しない
    @discardableResult
    static func save(from allCookies: [HTTPCookie]) -> Bool {
        var dict: [String: String] = [:]
        // 同名Cookieがyoutube/google両方にある場合は
        // youtube.com側を優先する（上書き順でSAPISIDが
        // google側の値になると認証が通らない）
        for cookie in allCookies
        where cookie.domain.contains("google.com") {
            dict[cookie.name] = cookie.value
        }
        for cookie in allCookies
        where cookie.domain.contains("youtube.com") {
            dict[cookie.name] = cookie.value
        }
        // 失敗時は名前だけ診断へ残す（値は出さない）
        Diag.record(
            Diag.data,
            "cookieSave: names="
                + dict.keys.sorted().joined(separator: ","))
        guard !(dict["SAPISID"] ?? "").isEmpty,
              ["LOGIN_INFO", "SID", "SSID"].contains(
                where: { !(dict[$0] ?? "").isEmpty }),
              let data = try? JSONSerialization.data(
                withJSONObject: dict),
              let raw = String(data: data, encoding: .utf8)
        else { return false }
        SecureStore.setString(raw, forKey: storageKey)
        // SAPISID系の期限を表示用に残す（無ければ空）
        let expiry = allCookies
            .filter { ["SAPISID", "__Secure-1PSID",
                       "__Secure-3PSID"].contains($0.name) }
            .compactMap(\.expiresDate).max()
        SecureStore.setString(
            expiry.map { String($0.timeIntervalSince1970) }
                ?? "",
            forKey: expiryKey)
        return true
    }

    static func logout() {
        SecureStore.setString("", forKey: storageKey)
        SecureStore.setString("", forKey: expiryKey)
    }

    /// Cookieの期限（保存時に取れた場合だけ）
    static var expiryDate: Date? {
        let raw = SecureStore.string(forKey: expiryKey)
        guard let seconds = Double(raw), seconds > 0
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// WEB文脈リクエストへCookie認証を付ける。
    /// SAPISIDHASHは「時刻 SAPISID origin」のSHA1
    @discardableResult
    static func apply(to request: inout URLRequest) -> Bool {
        let dict = cookies
        guard let sapisid = dict["SAPISID"],
              !sapisid.isEmpty else { return false }
        let cookieHeader = dict
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
        request.setValue(cookieHeader,
                         forHTTPHeaderField: "Cookie")
        let timestamp = Int(Date().timeIntervalSince1970)
        func hash(_ value: String) -> String {
            Insecure.SHA1.hash(
                data: Data(
                    "\(timestamp) \(value) \(Auth.origin)"
                        .utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        var authorization =
            "SAPISIDHASH \(timestamp)_\(hash(sapisid))"
        if let value = dict["__Secure-1PAPISID"],
           !value.isEmpty {
            authorization +=
                " SAPISID1PHASH \(timestamp)_\(hash(value))"
        }
        if let value = dict["__Secure-3PAPISID"],
           !value.isEmpty {
            authorization +=
                " SAPISID3PHASH \(timestamp)_\(hash(value))"
        }
        request.setValue(authorization,
                         forHTTPHeaderField: "Authorization")
        request.setValue("0",
                         forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(Auth.origin,
                         forHTTPHeaderField: "X-Origin")
        request.setValue(Auth.origin,
                         forHTTPHeaderField: "Origin")
        return true
    }
}
