import Foundation

/// アプリ内の全URLSession取得で共有する、Cookie自動処理を
/// しないセッション。認証は手動ヘッダー（Cookie文字列／
/// SAPISIDHASH／Bearer）だけで付ける。
///
/// 以前はURLSession.shared（共有Cookieストレージ付き）を
/// 使っていたため、認証応答のSet-Cookieが保存され、後の
/// ゲストリクエストへ自動送信されてゲスト活動とアカウントが
/// 結び付き得た。ここではephemeral設定を土台にCookie
/// ストレージ自体を持たせず、保存も送信も自動では行わない。
/// 手動で付けたCookieヘッダーはそのまま送れる。
/// 代わりに、応答でCookieが更新されても保存済み手動Cookieは
/// 自動更新されない（古くなったら再ログインが必要）。
enum AppNetwork {

    /// 通常取得用（player／データ／Music／ダウンロード等）。
    /// 接続プールを全経路で共有し、事前接続もこのプールへ
    /// 効かせる（再生開始速度を落とさないため）
    static let session: URLSession = {
        clearLegacySharedCookiesIfNeeded()
        return makeSession()
    }()

    /// 起動時に呼ぶ。共有セッション生成と、旧共有Cookie
    /// ストレージに溜まったYouTube/Google系Cookieの削除を
    /// 最初の取得より前に済ませる
    static func prepare() {
        _ = session
    }

    /// Cookie自動処理をしない設定。プロキシローダー等、
    /// デリゲートが要るセッションも同じ設定から作る
    static func configuration(
        timeoutIntervalForRequest: TimeInterval? = nil,
        httpMaximumConnectionsPerHost: Int? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // HTTPキャッシュは従来通り共有する（画像の
        // returnCacheDataElseLoad等）。Cookieとは別物で、
        // 認証応答はCache-Controlに従って扱われる
        configuration.urlCache = URLCache.shared
        if let timeoutIntervalForRequest {
            configuration.timeoutIntervalForRequest =
                timeoutIntervalForRequest
        }
        if let httpMaximumConnectionsPerHost {
            configuration.httpMaximumConnectionsPerHost =
                httpMaximumConnectionsPerHost
        }
        return configuration
    }

    static func makeSession(
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil,
        timeoutIntervalForRequest: TimeInterval? = nil,
        httpMaximumConnectionsPerHost: Int? = nil
    ) -> URLSession {
        URLSession(
            configuration: configuration(
                timeoutIntervalForRequest:
                    timeoutIntervalForRequest,
                httpMaximumConnectionsPerHost:
                    httpMaximumConnectionsPerHost),
            delegate: delegate,
            delegateQueue: delegateQueue)
    }

    /// Cookie自動処理をしないリクエストを作る。
    /// セッション側の設定と二重に対策する（手動Cookie
    /// ヘッダーはこの設定でも送れる）
    static func request(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        return request
    }

    /// 移行時に1回だけ、旧URLSession.sharedの共有Cookie
    /// ストレージへ溜まったYouTube/Google系Cookieを消す。
    /// 保存済み手動Cookie（Keychain/UserDefaults）は消さない。
    /// WKWebView側の保存領域は対象外（埋め込み・報告画面は
    /// 非永続ストアを使う）
    private static func clearLegacySharedCookiesIfNeeded() {
        let key = "ytlite.cookieAutoHandlingDisabled.v2"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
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
        defaults.set(true, forKey: key)
    }
}
