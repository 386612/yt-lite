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
        (home, "ホーム取得"),
        (data, "データ取得"),
        (account, "アカウント取得"),
        (playlist, "プレイリスト取得"),
        (musicLiked, "いいねした曲"),
        (musicArtists, "登録アーティスト"),
        (musicCheck, "曲なし判定"),
        (musicTracks, "曲一覧"),
        (playback, "再生開始"),
        (resolve, "再生解決"),
        (musicStream, "Music再生候補"),
        (stall, "stall／停止"),
        (cacheReserve, "自動キャッシュ予約"),
        (musicCache, "Musicキャッシュ取得"),
        (download, "ダウンロード"),
        (history, "サーバー履歴"),
        (write, "書き込み"),
        (liveChat, "ライブチャット"),
        (lyrics, "歌詞取得"),
        (subtitle, "字幕取得"),
        (sponsor, "SponsorBlock"),
        (dearrow, "DeArrow／画像"),
        (shorts, "ショート先読み"),
        (shortcut, "ショートカット"),
        (storage, "ストレージ"),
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
        // 既存値を読み戻して再記録する経路（サーバー履歴等）で
        // 前置が積み上がらないよう、旧前置は剥がしてから付ける
        let text = "[\(stamp) v\(appVersion) auth=\(authForm)] "
            + stripPrefixes(value)
        UserDefaults.standard.set(text, forKey: storageKey(key))
    }

    /// 前置 "[MM-dd HH:mm:ss v版 (build) auth=形態] " を分解する
    private static func splitPrefix(_ text: String)
        -> (stamp: String, version: String, auth: String,
            rest: String)? {
        guard text.hasPrefix("["),
              let close = text.range(of: "] ") else {
            return nil
        }
        let inside = text[text.index(after: text.startIndex)
            ..< close.lowerBound]
        let tokens = inside.split(separator: " ")
            .map(String.init)
        guard tokens.count == 5,
              tokens[2].hasPrefix("v"),
              tokens[4].hasPrefix("auth=") else {
            return nil
        }
        return (stamp: tokens[0] + " " + tokens[1],
                version: String(tokens[2].dropFirst())
                    + " " + tokens[3],
                auth: String(tokens[4].dropFirst(5)),
                rest: String(text[close.upperBound...]))
    }

    /// 先頭に積み上がった旧前置を全部剥がす
    private static func stripPrefixes(_ text: String) -> String {
        var rest = text
        while let parts = splitPrefix(rest) {
            rest = parts.rest
        }
        return rest
    }

    /// 前置なしの本文（読み戻して再記録する経路用）。
    /// 未記録はnil
    static func body(_ key: String) -> String? {
        guard let stored = UserDefaults.standard
            .string(forKey: storageKey(key)) else {
            return nil
        }
        return stripPrefixes(stored)
    }

    /// 記録済みの値。未記録は「未取得」と明示する
    /// （行ごと消すと未実行・対象外・失敗が区別できない）。
    /// 前置は表示時に短縮する：当日・現行版・現認証形態なら
    /// 時刻だけ、違う分だけ版・認証形態を添える
    /// （現在状態スナップショットと重複するため）
    static func value(_ key: String) -> String {
        guard let stored = UserDefaults.standard
            .string(forKey: storageKey(key)) else {
            return "未取得"
        }
        guard let parts = splitPrefix(stored) else {
            return stored
        }
        // DateFormatterはスレッド安全でないため記録と
        // 同じロックで直列化する
        recordLock.lock()
        let today = String(
            timeFormatter.string(from: Date()).prefix(5))
        recordLock.unlock()
        var head = parts.stamp.hasPrefix(today + " ")
            ? String(parts.stamp.dropFirst(6))
            : parts.stamp
        if parts.version != appVersion {
            // "0.4.305 (305)" → "v305"
            let build = parts.version
                .split(separator: "(").last?
                .dropLast() ?? ""
            head += build.isEmpty
                ? " v\(parts.version)" : " v\(build)"
        }
        if parts.auth != authForm {
            head += " auth=\(parts.auth)"
        }
        return "[\(head)] " + stripPrefixes(parts.rest)
    }

    /// 現在状態のスナップショット（記録ではなく表示時に生成）。
    /// 抑制・クールダウンの残り時間など、記録時点では
    /// 分からない現在値を出す
    static func liveSnapshot() -> String {
        var lines: [String] = []
        lines.append("版: \(appVersion) 認証形態: \(authForm)")
        lines.append("OAuth: \(OAuth.diagnostic)")
        lines.append(
            "Cookie: 文字列="
                + "\(Settings.hasCookies ? "有" : "無")"
                + " SAPISID="
                + "\(Auth.hasCookieAuth ? "有" : "無")")
        lines.append(
            "visitorData: guest="
                + "\(Settings.guestVisitorData.isEmpty ? "無" : "有")"
                + " account="
                + "\(Settings.accountVisitorData.isEmpty ? "無" : "有")")
        lines.append(
            "PO設定="
                + "\(Settings.poTokenEnabled ? "有" : "無")"
                + " クールダウン残り="
                + "\(InnerTube.cooldownRemainingMinutes)分"
                + " レート制限="
                + "\(Settings.rateLimitEnabled ? "有" : "無")"
                + " ショート先読み抑制="
                + "\(Settings.prefetchSuppressionEnabled ? "有" : "無")")
        lines.append(PoTokenGenerator.snapshotText())
        return lines.joined(separator: "\n")
    }

    /// 全項目をコピー用テキストにする。未取得の項目は
    /// 1行にまとめる（未実行・対象外・失敗の区別は
    /// 項目名が残ることで保つ）
    static func allText() -> String {
        var lines = ["[現在状態]", liveSnapshot(), ""]
        var missing: [String] = []
        for entry in entries {
            let text = value(entry.key)
            if text == "未取得" {
                missing.append(entry.label)
            } else {
                lines.append("\(entry.label): \(text)")
            }
        }
        if !missing.isEmpty {
            lines.append(
                "未取得: " + missing.joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }
}
