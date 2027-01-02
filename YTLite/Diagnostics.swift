import Foundation
import SwiftUI
import UIKit

/// 診断の中央ストア（設定→診断）。
///
/// 以前は項目ごとに UserDefaults キーが散らばり、時刻・版・
/// 認証形態が無いため「古い成功が今回の結果に見える」
/// 「未取得と失敗が区別できない」問題があった。
/// ここへ一本化し、記録時に時刻・アプリ版・認証形態を
/// 前置する。タイトル・ID・トークン値は
/// 呼び出し側でも含めないこと。
enum Diag {
    // 既存項目
    static let home = "home"
    static let playback = "playback"
    static let account = "account"
    static let playlist = "playlist"
    static let musicLiked = "musicLiked"
    static let musicTracks = "musicTracks"
    static let musicStream = "musicStream"
    static let musicFormats = "musicFormats"
    static let musicCache = "musicCache"
    // 追加項目（無言失敗の切り分け用）
    static let resolve = "resolve"
    static let download = "download"
    static let token = "token"
    static let history = "history"
    static let auth = "auth"
    static let data = "data"
    static let write = "write"
    static let stall = "stall"
    static let background = "background"
    static let pip = "pip"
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
        (auth, "認証"),
        (token, "抑制"),
        (home, "ホーム"),
        (data, "データ"),
        (account, "アカウント"),
        (playlist, "プレイリスト"),
        (musicLiked, "いいね曲"),
        (musicTracks, "曲一覧"),
        (playback, "再生"),
        (background, "BG再生"),
        (pip, "PiP"),
        (resolve, "解決"),
        (musicStream, "Music候補"),
        (musicFormats, "Music形式"),
        (stall, "stall"),
        (musicCache, "Musicキャッシュ"),
        (download, "DL"),
        (history, "履歴"),
        (write, "書込"),
        (liveChat, "チャット"),
        (lyrics, "歌詞"),
        (subtitle, "字幕"),
        (sponsor, "Sponsor"),
        (dearrow, "DeArrow"),
        (shorts, "ショート"),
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

    /// アプリ版（起動中に変わらないため初回だけ読む）
    static let appVersion: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()

    /// アプリ版が変わったら前版の記録を全部消す。
    /// 古い記録を今回の結果と見間違えないため。
    /// 診断への最初のアクセス時に1回だけ判定する
    private static let versionCheckLock = NSLock()
    private static var versionChecked = false

    private static func checkVersionOnce() {
        versionCheckLock.lock()
        let done = versionChecked
        versionChecked = true
        versionCheckLock.unlock()
        guard !done else { return }
        let defaults = UserDefaults.standard
        let key = "ytlite.diagVersion"
        guard defaults.string(forKey: key) != appVersion else {
            return
        }
        clearAll()
        defaults.set(appVersion, forKey: key)
    }

    /// 認証形態（値は含めない）。Settings.isLoggedInは
    /// キャッシュ済み判定のため、記録のたびにKeychainを
    /// 読まない（OAuth.isLoggedInと同義）
    static var authForm: String {
        Settings.oauthLoggedIn ? "oauth" : (CookieAuth.isLoggedIn ? "cookie" : "guest")
    }

    /// 診断を記録する。時刻・版・認証形態を前置し、
    /// 古い値と今回の結果を取り違えないようにする
    /// DateFormatterはスレッド安全でないため、記録全体を
    /// ロックで直列化する（バックグラウンド経路からも呼ばれる）
    private static let recordLock = NSLock()

    /// 未書き込みの記録（キー→前置付き本文）。recordの
    /// たびにUserDefaultsへ書かず、短時間の連続記録を
    /// まとめて書く。読み取り（value／body）では先に
    /// 書き出してから読むため、表示・コピー内容は
    /// 従来通り最新になる。書き出し前にアプリが終了した
    /// 場合だけ、直近の記録が残らない
    private static var pending: [String: String] = [:]
    private static var flushWork: DispatchWorkItem?
    /// UserDefaultsへの書き出し自体を直列化する。
    /// recordLockとは分ける（書き出し中の変更通知が
    /// SwiftUI側のロック待ちになっても、record側が
    /// recordLock待ちで固まらないようにするため。
    /// バックグラウンド書き出しとメインスレッドの
    /// onChangeが互いのロックを待つデッドロック対策）
    private static let flushLock = NSLock()

    /// 時刻文字列のキャッシュ（同じ秒の連続記録で
    /// DateFormatterを回し直さない。recordLock保持下で使う）
    private static var stampCache: (second: Int64, text: String)?

    private static func currentStamp() -> String {
        let now = Date()
        let second = Int64(now.timeIntervalSince1970)
        if let stampCache, stampCache.second == second {
            return stampCache.text
        }
        let text = timeFormatter.string(from: now)
        stampCache = (second, text)
        return text
    }

    /// pendingをUserDefaultsへ書き出す。recordLockを
    /// 離してから書く（UserDefaultsの変更通知を受けた
    /// SwiftUI側がメインスレッドの描画ロック待ちになり、
    /// メイン側がrecordLock待ちになる循環を避けるため）
    private static func flushPending() {
        flushLock.lock()
        defer { flushLock.unlock() }
        recordLock.lock()
        let writes = pending
        pending.removeAll()
        recordLock.unlock()
        guard !writes.isEmpty else { return }
        let defaults = UserDefaults.standard
        for (key, text) in writes {
            defaults.set(text, forKey: storageKey(key))
        }
    }

    /// 書き出しを予約する（recordLock保持下）。
    /// メインキューで書くことで、UserDefaults変更通知の
    /// 受け手（SwiftUIのAppStorage監視）と描画が
    /// 別スレッドでロックを取り合わないようにする
    private static func scheduleFlushLocked() {
        guard flushWork == nil else { return }
        let work = DispatchWorkItem {
            flushPending()
            recordLock.lock()
            flushWork = nil
            // 書き出し中に増えた分は次回へ回す
            if !pending.isEmpty {
                scheduleFlushLocked()
            }
            recordLock.unlock()
        }
        flushWork = work
        DispatchQueue.main
            .asyncAfter(deadline: .now() + 2, execute: work)
    }

    static func record(_ key: String, _ value: String) {
        checkVersionOnce()
        recordLock.lock()
        defer { recordLock.unlock() }
        let stamp = currentStamp()
        // 既存値を読み戻して再記録する経路（サーバー履歴等）で
        // 前置が積み上がらないよう、旧前置は剥がしてから付ける
        let text = "[\(stamp) v\(appVersion) auth=\(authForm)] "
            + stripPrefixes(value)
        pending[key] = text
        scheduleFlushLocked()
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
        checkVersionOnce()
        // 未書き込み分があればそれが最新。読み戻しのために
        // バッチ書き込みを即時化しない（連続記録のたびに
        // UserDefaults書き込みが起きるのを防ぐ）
        recordLock.lock()
        let pendingText = pending[key]
        recordLock.unlock()
        let stored = pendingText ?? UserDefaults.standard
            .string(forKey: storageKey(key))
        guard let stored else { return nil }
        return stripPrefixes(stored)
    }

    /// 記録済みの値。未記録は「未取得」と明示する
    /// （行ごと消すと未実行・対象外・失敗が区別できない）。
    /// 前置は表示時に短縮する：当日・現行版・現認証形態なら
    /// 時刻だけ、違う分だけ版・認証形態を添える
    /// （現在状態スナップショットと重複するため）
    static func value(_ key: String) -> String {
        checkVersionOnce()
        // 未書き込み分があればそれが最新（bodyと同じく
        // バッチ書き込みを即時化しない）
        recordLock.lock()
        let pendingText = pending[key]
        recordLock.unlock()
        let stored = pendingText ?? UserDefaults.standard
            .string(forKey: storageKey(key))
        // DateFormatterはスレッド安全でないため
        // 記録と同じロックで直列化する
        recordLock.lock()
        let today = String(currentStamp().prefix(5))
        recordLock.unlock()
        guard let stored else {
            return "未取得"
        }
        guard let parts = splitPrefix(stored) else {
            return stored
        }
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

    /// 記録系診断を全部消す（設定→診断のクリアボタン）。
    /// entries外の旧キーも含め ytlite.diag. 接頭辞で一掃する。
    /// 現在状態スナップショットは表示時生成なので対象外
    static func clearAll() {
        // 書き出し中の分が消去後に書き戻らないよう、
        // flushLockで書き出しと直列化する。UserDefaults
        // 操作自体はrecordLockを離してから行う
        flushLock.lock()
        defer { flushLock.unlock() }
        recordLock.lock()
        // 未書き込み分も捨てる（消した直後に書き戻らない）
        pending.removeAll()
        flushWork?.cancel()
        flushWork = nil
        recordLock.unlock()
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("ytlite.diag.") {
            defaults.removeObject(forKey: key)
        }
    }

    /// 現在状態のスナップショット（記録ではなく表示時に生成）。
    /// 抑制・クールダウンの残り時間など、記録時点では
    /// 分からない現在値を出す
    static func liveSnapshot() -> String {
        var lines: [String] = []
        lines.append("版: \(appVersion) 認証形態: \(authForm)")
        lines.append("OAuth: \(OAuth.diagnostic)")
        lines.append(
            "visitorData: guest="
                + "\(Settings.guestVisitorData.isEmpty ? "無" : "有")")
        lines.append(
            "クールダウン残り="
                + "\(InnerTube.cooldownRemainingMinutes)分"
                + " レート制限="
                + "\(Settings.rateLimitEnabled ? "有" : "無")"
                + " ショート先読み抑制="
                + "\(Settings.prefetchSuppressionEnabled ? "有" : "無")")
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


/// InnerTubeリクエスト履歴（設定→診断のトグルON時のみ）。
/// bot判定の材料用。時刻・ホスト・endpoint・HTTP・
/// playability・認証有無だけを残し、動画ID・タイトル・
/// トークン値は含めない。最大300件
enum RequestHistory {
    private static let key = "ytlite.requestHistory.lines"
    private static let pollingKey = "ytlite.requestHistory.polling"
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// メモリ上の履歴。リクエストのたびにUserDefaultsの
    /// 全履歴（最大300行）を読み書きしないよう、初回だけ
    /// 読み込み、書き出しは2秒にまとめる。表示・コピーは
    /// メモリ側を見るため最新が返る。書き出し前にアプリが
    /// 終了した場合だけ直近分が残らない
    private static var cachedLines: [String]?
    private static var cachedPolling: Int?
    private static var flushWork: DispatchWorkItem?
    private static var flushGeneration = 0

    static var enabled: Bool {
        UserDefaults.standard.bool(
            forKey: Settings.requestHistoryEnabledKey)
    }

    /// lock保持下で初回読み込みする
    private static func loadLocked() {
        if cachedLines == nil {
            cachedLines = UserDefaults.standard
                .stringArray(forKey: key) ?? []
        }
        if cachedPolling == nil {
            cachedPolling = UserDefaults.standard
                .integer(forKey: pollingKey)
        }
    }

    /// lock保持下で書き出しを予約する（連続記録をまとめる）
    private static func scheduleFlushLocked() {
        guard flushWork == nil else { return }
        let generation = flushGeneration
        let work = DispatchWorkItem { flush(generation: generation) }
        flushWork = work
        DispatchQueue.main
            .asyncAfter(deadline: .now() + 2, execute: work)
    }

    private static func flush(generation: Int) {
        lock.lock()
        flushWork = nil
        guard generation == flushGeneration else {
            lock.unlock()
            return
        }
        let lines = cachedLines
        let polling = cachedPolling
        lock.unlock()
        if let lines {
            UserDefaults.standard.set(lines, forKey: key)
        }
        if let polling {
            UserDefaults.standard.set(polling, forKey: pollingKey)
        }
    }

    /// 現在の履歴とポーリング件数（通信ページの表示用。
    /// UserDefaultsを直接読むと未書き出し分が欠ける）
    static func snapshot() -> (lines: [String], polling: Int) {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        return (cachedLines ?? [], cachedPolling ?? 0)
    }

    /// 履歴を消す。メモリ側も消し、予約中の書き出しが
    /// 消去後に書き戻らないようにする
    static func clear() {
        lock.lock()
        flushWork?.cancel()
        flushWork = nil
        flushGeneration += 1
        cachedLines = []
        cachedPolling = 0
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: pollingKey)
    }

    /// 履歴だけのテキスト（通信ページのコピー／
    /// エクスポート用。診断全部とは分ける）
    static func text() -> String {
        let (history, polling) = snapshot()
        var lines = ["[リクエスト履歴 \(history.count)件"
            + "・ポーリング\(polling)件]"]
        lines.append(contentsOf: history)
        return lines.joined(separator: "\n")
    }

    static func record(request: URLRequest, http: Int,
                       playability: String?) {
        guard enabled, let url = request.url else { return }
        let endpoint = url.path
            .replacingOccurrences(of: "/youtubei/v1/",
                                  with: "")
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        // ライブチャットポーリングは行に残さず件数だけ
        if endpoint.hasPrefix("live_chat/") {
            cachedPolling = (cachedPolling ?? 0) + 1
            scheduleFlushLocked()
            return
        }
        let auth = request.value(
            forHTTPHeaderField: "Authorization") != nil
        let time = formatter.string(from: Date())
        var line = "\(time) \(url.host ?? "?")/\(endpoint)"
            + " http=\(http) auth=\(auth ? "yes" : "no")"
        if let playability {
            line += " playability=\(playability)"
        }
        var lines = cachedLines ?? []
        lines.append(line)
        if lines.count > 300 {
            lines.removeFirst(lines.count - 300)
        }
        cachedLines = lines
        scheduleFlushLocked()
    }
}


/// リアルタイム通信表示HUD用の直近リクエスト。
/// トグルON時のみ受け取り、最新24件を保持し表示行数は選択できる
@MainActor
final class RequestTicker: ObservableObject {
    static let shared = RequestTicker()
    @Published private(set) var lines: [String] = []

    nonisolated static var enabled: Bool {
        UserDefaults.standard.bool(
            forKey: Settings.requestTickerEnabledKey)
    }

    func clear() { lines = [] }

    nonisolated static func post(_ line: String) {
        guard enabled else { return }
        Task { @MainActor in
            shared.lines.append(line)
            if shared.lines.count > 24 {
                shared.lines.removeFirst(
                    shared.lines.count - 24)
            }
        }
    }
}

/// リクエスト名を流すHUD（タッチは通す）
struct RequestTickerView: View {
    @ObservedObject private var ticker = RequestTicker.shared
    @State private var selected = false
    @AppStorage("ytlite.requestTicker.lines")
    private var lineCount = 12
    @AppStorage("ytlite.requestTicker.opacity")
    private var bgOpacity = 0.55
    @AppStorage("ytlite.requestTicker.offsetX")
    private var offsetX = 0.0
    @AppStorage("ytlite.requestTicker.offsetY")
    private var offsetY = 0.0
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        let shown = Array(ticker.lines.suffix(lineCount))
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(shown.enumerated()),
                    id: \.offset) { index, line in
                Text(verbatim: line)
                    .font(.caption2.monospaced())
                    .foregroundColor(.white)
                    .opacity(0.35 + 0.65
                        * Double(index + 1)
                        / Double(max(shown.count, 1)))
            }
            if shown.isEmpty {
                Text(verbatim: "—")
                    .font(.caption2.monospaced())
                    .foregroundColor(.white.opacity(0.5))
            }
        }
        .padding(8)
        .padding(.trailing, selected ? 22 : 0)
        .background(Color.black.opacity(bgOpacity))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.8),
                            lineWidth: 1.5)
            }
        }
        .overlay(alignment: .topTrailing) {
            if selected {
                Menu {
                    Menu(L("行数")) {
                        ForEach([6, 12, 24], id: \.self) { n in
                            Button("\(n)") { lineCount = n }
                        }
                    }
                    Menu(L("透明度")) {
                        ForEach([0.3, 0.55, 0.8],
                                id: \.self) { value in
                            Button(
                                "\(Int(value * 100))%") {
                                bgOpacity = value
                            }
                        }
                    }
                    Button(L("コピー")) {
                        UIPasteboard.general.string =
                            shown.joined(separator: "\n")
                    }
                    Button(L("クリア")) { ticker.clear() }
                    Button(L("オフ"), role: .destructive) {
                        UserDefaults.standard.set(
                            false,
                            forKey: Settings
                                .requestTickerEnabledKey)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .frame(width: 26, height: 22)
                }
            }
        }
        .offset(x: offsetX + dragOffset.width,
                y: offsetY + dragOffset.height)
        .onTapGesture(count: 2) { selected.toggle() }
        .gesture(selected
            ? DragGesture()
                .onChanged { dragOffset = $0.translation }
                .onEnded {
                    offsetX += $0.translation.width
                    offsetY += $0.translation.height
                    dragOffset = .zero
                }
            : nil)
    }
}
