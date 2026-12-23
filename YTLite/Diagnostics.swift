import Foundation

/// 診断の中央ストア（設定→診断）。
///
/// 以前は項目ごとに UserDefaults キーが散らばり、時刻・版・
/// 認証形態が無いため「古い成功が今回の結果に見える」
/// 「未取得と失敗が区別できない」問題があった。
/// ここへ一本化し、記録時に時刻・アプリ版・認証形態を
/// 前置する。タイトル・ID・トークン値・Cookie値は
/// 呼び出し側でも含めないこと。
enum Diag {
    // 既存項目
    static let home = "home"
    static let playback = "playback"
    static let account = "account"
    static let playlist = "playlist"
    static let musicLiked = "musicLiked"
    static let musicArtists = "musicArtists"
    static let musicCheck = "musicCheck"
    static let musicTracks = "musicTracks"
    static let musicStream = "musicStream"
    static let musicCache = "musicCache"
    // 追加項目（無言失敗の切り分け用）
    static let resolve = "resolve"
    static let cacheReserve = "cacheReserve"
    static let download = "download"
    static let token = "token"
    static let history = "history"
    static let auth = "auth"
    static let data = "data"
    static let write = "write"
    static let stall = "stall"
    static let liveChat = "liveChat"
    static let lyrics = "lyrics"
    static let subtitle = "subtitle"
    static let sponsor = "sponsor"
    static let dearrow = "dearrow"
    static let shorts = "shorts"
    static let shortcut = "shortcut"
    static let storage = "storage"

    /// 診断ページの表示順（キー, ラベル）
    static let entries: [(key: String, label: String)] = [
        (auth, "認証状態"),
        (token, "pot／visitorData／抑制"),
        (home, "ホーム取得診断"),
        (data, "データ取得診断"),
        (account, "アカウント取得診断"),
        (playlist, "プレイリスト取得診断"),
        (musicLiked, "いいねした曲取得診断"),
        (musicArtists, "登録アーティスト取得診断"),
        (musicCheck, "曲なし判定診断"),
        (musicTracks, "曲一覧取得診断"),
        (playback, "再生開始診断"),
        (resolve, "再生解決診断"),
        (musicStream, "Music再生候補診断"),
        (stall, "stall／停止診断"),
        (cacheReserve, "自動キャッシュ予約診断"),
        (musicCache, "Musicキャッシュ取得診断"),
        (download, "ダウンロード診断"),
        (history, "サーバー履歴診断"),
        (write, "書き込み診断"),
        (liveChat, "ライブチャット診断"),
        (lyrics, "歌詞取得診断"),
        (subtitle, "字幕取得診断"),
        (sponsor, "SponsorBlock診断"),
        (dearrow, "DeArrow／画像診断"),
        (shorts, "ショート先読み診断"),
        (shortcut, "ショートカット診断"),
        (storage, "ストレージ診断"),
    ]

    private static func storageKey(_ key: String) -> String {
        "ytlite.diag.\(key)"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// 認証形態（値は含めない）
    static var authForm: String {
        let oauth = OAuth.isLoggedIn
        let cookieAuth = Auth.hasCookieAuth
        switch (oauth, cookieAuth, Settings.hasCookies) {
        case (true, true, _): return "oauth+cookie"
        case (true, false, true): return "oauth+cookie(no-sapisid)"
        case (true, false, false): return "oauth"
        case (false, true, _): return "cookie"
        case (false, false, true): return "cookie(no-sapisid)"
        case (false, false, false): return "guest"
        }
    }

    /// 診断を記録する。時刻・版・認証形態を前置し、
    /// 古い値と今回の結果を取り違えないようにする
    /// DateFormatterはスレッド安全でないため、記録全体を
    /// ロックで直列化する（バックグラウンド経路からも呼ばれる）
    private static let recordLock = NSLock()

    static func record(_ key: String, _ value: String) {
        recordLock.lock()
        defer { recordLock.unlock() }
        let stamp = timeFormatter.string(from: Date())
        let text = "[\(stamp) v\(appVersion) auth=\(authForm)] "
            + value
        UserDefaults.standard.set(text, forKey: storageKey(key))
    }

    /// 記録済みの値。未記録は「未取得」と明示する
    /// （行ごと消すと未実行・対象外・失敗が区別できない）
    static func value(_ key: String) -> String {
        UserDefaults.standard.string(forKey: storageKey(key))
            ?? "未取得"
    }

    /// 現在状態のスナップショット（記録ではなく表示時に生成）。
    /// 抑制・クールダウンの残り時間など、記録時点では
    /// 分からない現在値を出す
    static func liveSnapshot() -> String {
        var lines: [String] = []
        lines.append("版: \(appVersion) 認証形態: \(authForm)")
        lines.append("OAuth: \(OAuth.diagnostic)")
        lines.append(
            "Cookie: 文字列=\(Settings.hasCookies)"
                + " SAPISID=\(Auth.hasCookieAuth)")
        lines.append(
            "visitorData: guest="
                + "\(Settings.guestVisitorData.isEmpty ? "無" : "有")"
                + " account="
                + "\(Settings.accountVisitorData.isEmpty ? "無" : "有")")
        lines.append(
            "PO設定=\(Settings.poTokenEnabled)"
                + " クールダウン残り="
                + "\(InnerTube.cooldownRemainingMinutes)分"
                + " レート制限=\(Settings.rateLimitEnabled)"
                + " 先読み抑制="
                + "\(Settings.prefetchSuppressionEnabled)")
        lines.append(PoTokenGenerator.snapshotText())
        let direct = Player.directBlockedRemainingSeconds
        if direct > 0 {
            lines.append("直接取得ブロック残り=\(direct)秒")
        }
        return lines.joined(separator: "\n")
    }

    /// 全項目をコピー用テキストにする
    static func allText() -> String {
        var lines = ["[現在状態]", liveSnapshot(), ""]
        for entry in entries {
            lines.append("\(entry.label): \(value(entry.key))")
        }
        return lines.joined(separator: "\n")
    }
}
