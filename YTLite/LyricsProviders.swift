import Foundation

/// 歌詞解析で繰り返し使う正規表現。extension内には
/// static stored propertyを置けないためファイル内型に持ち、
/// 行・spanごとの再コンパイルを避ける
private enum LyricsRegex {
    static let htmlEntity = try? NSRegularExpression(
        pattern: "&(amp|lt|gt|quot|apos|nbsp|#39"
            + "|#x[0-9A-Fa-f]+|#[0-9]+);")
    static let htmlTag = try? NSRegularExpression(
        pattern: "<[^>]+>")
    static let ttmlParagraph = try? NSRegularExpression(
        pattern: "<p\\b[^>]*?\\bbegin=[\"']([^\"']+)[\"']"
            + "[^>]*>(.*?)</p>",
        options: [.dotMatchesLineSeparators])
    static let ttmlSpan = try? NSRegularExpression(
        pattern: "<span\\b([^>]*)>(.*?)</span>",
        options: [.dotMatchesLineSeparators])
    static let ttmlBegin = try? NSRegularExpression(
        pattern: "\\bbegin=[\"']([^\"']+)[\"']")
    static let ttmlEnd = try? NSRegularExpression(
        pattern: "\\bend=[\"']([^\"']+)[\"']")
}

/// Musixmatch匿名トークンの再利用。曲ごとにtoken.getを
/// 叩かず、期限内は同じトークン＋guidを使い回す。
/// 取得失敗時は呼び出し側がinvalidateして次回取り直す
private final class MusixmatchTokenCache {
    static let shared = MusixmatchTokenCache()
    private let lock = NSLock()
    private var token: String?
    private var guid: String?
    private var expiresAt = Date.distantPast

    func cached() -> (token: String, guid: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let token, let guid, expiresAt > Date()
        else { return nil }
        return (token, guid)
    }

    func store(token: String, guid: String) {
        lock.lock()
        self.token = token
        self.guid = guid
        expiresAt = Date().addingTimeInterval(3600)
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        token = nil
        guid = nil
        expiresAt = .distantPast
        lock.unlock()
    }
}

/// 歌詞提供元の追加分（BitChordが併用する提供元のうち、
/// キー無しで使えるもの）。取得順と有効/無効は設定
/// （設定→歌詞）で並び替えでき、MusicAPI.lyrics が
/// その順に問い合わせる。並行取得のまとまりの中では
/// 同期歌詞を優先し、同種内では上位の提供元を採用する。
/// どの提供元も失敗・不一致なら次へ落ちるだけで、再生や
/// 他の画面には影響しない。歌詞画面を開いた時だけ取得し、
/// 結果は曲ごとにメモリキャッシュされる（MusicView側）。

/// 歌詞提供元。並び順がそのまま既定の取得順。
/// 動画ID一致→単語同期→行同期→YouTube字幕→
/// プレーン（公式・Genius）。行同期内はカバー範囲の
/// 広い順で、匿名トークン頼みのMusixmatchや
/// スクレイピング系は後ろ
enum LyricsProvider: String, CaseIterable, Identifiable, Codable {
    case simpMusic
    case unison
    case lrcHub
    case betterLyrics
    case lyricsPlus
    case biniLyrics
    case paxSenix
    case lrcRed
    case lrclib
    case kuGou
    case musixmatch
    case megalobiz
    case youtubeCaptions
    case official
    case genius

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .unison: return "Unison"
        case .simpMusic: return "SimpMusic"
        case .lrcHub: return "LRCHub"
        case .lrcRed: return "lrc.red"
        case .biniLyrics: return "BiniLyrics"
        case .betterLyrics: return "BetterLyrics"
        case .lyricsPlus: return "LyricsPlus"
        case .paxSenix: return "PaxSenix"
        case .lrclib: return "LRCLIB"
        case .musixmatch: return "Musixmatch"
        case .kuGou: return "KuGou"
        case .megalobiz: return "Megalobiz"
        case .youtubeCaptions: return L("YouTube字幕")
        case .official: return L("YouTube Music公式")
        case .genius: return "Genius"
        }
    }

    /// 再生画面上部など狭い場所での表示名
    var shortName: String {
        self == .official ? L("公式") : displayName
    }

    /// 設定画面の補足（同期の種類）
    var detail: String {
        switch self {
        case .unison, .simpMusic:
            return L("動画ID一致・同期")
        case .lrcHub, .lrcRed, .biniLyrics, .betterLyrics,
             .lyricsPlus, .paxSenix:
            return L("単語同期")
        case .lrclib, .musixmatch, .kuGou, .megalobiz:
            return L("行同期")
        case .youtubeCaptions:
            return L("再生中動画の字幕・同期")
        case .official, .genius:
            return L("プレーン（同期なし）")
        }
    }

    /// 設定画面のiボタンで出す詳しい説明
    var infoText: String {
        switch self {
        case .simpMusic:
            return L("SimpMusicのコミュニティ歌詞DB。YouTubeの動画IDそのもので引くため、同じ曲名の別曲やカバーを掴む誤マッチがほぼ起きない。同期の種類は投稿次第で、単語同期のことも行同期のこともある。カバー範囲は投稿次第で狭めだが、当たれば確実なので先頭に置いている。無料・キー不要。")
        case .unison:
            return L("BetterLyrics系のコミュニティ歌詞DB。まず動画IDで引き、無ければ曲名・アーティスト・長さで検索して名前の一致を確認してから採用する。同期の種類は投稿次第。カバー範囲は投稿次第で狭め。出典と投稿者名の表示が利用条件。無料・キー不要。")
        case .lrcHub:
            return L("単語同期歌詞のAPI。曲名・アーティスト・動画IDで引く。単語・文字単位の拡張LRCが中心で、行同期やプレーンに落ちることもある。長さが30秒以上違う候補と名前が合わない候補は捨てる。個人サーバーのため安定性は未知数。無料・キー不要。")
        case .betterLyrics:
            return L("Apple Music由来の単語同期歌詞（TTML）。曲名・アーティスト・長さで引く。ミラー2件を順に試すため、片方が落ちていても取れることがある。カバー範囲はApple Musicに同期歌詞がある曲。無料・キー不要。")
        case .lyricsPlus:
            return L("単語・音節同期歌詞のAPI。曲名・アーティスト・長さで引く。ミラー2件を順に試す。Apple Music由来のデータが中心。無料・キー不要。")
        case .biniLyrics:
            return L("単語同期歌詞のAPI。曲名・アーティストで検索する。応答形式の揺れに備えて、TTML本文・歌詞URL・検索候補のどれでも拾う作り。無料・キー不要。")
        case .paxSenix:
            return L("iTunes検索で曲を特定してから、Apple Music由来の単語同期歌詞（TTML）を取る。検索と取得で2リクエストになる。カバー範囲はApple Musicに同期歌詞がある曲。無料・キー不要。")
        case .lrcRed:
            return L("単語同期歌詞の検索サイト。検索して候補のISRCからTTMLを取得する。モデル生成の同期は後回しにし、照合を通った候補だけ上位3件まで試す。User-Agent識別と出典表示が利用条件。無料・キー不要。")
        case .lrclib:
            return L("コミュニティ投稿の行同期歌詞DB。カバー範囲が広く、単語同期が無い曲の受け皿になる。曲名・アーティスト・長さで照合し、長さが合わない候補は捨てる。無料・キー不要。")
        case .kuGou:
            return L("中国の音楽サービスKuGouの行同期歌詞。曲検索→候補→LRC取得の3段階。中華圏の曲に強いが、日本語曲は候補の照合で弾かれることもある。無料・キー不要。")
        case .musixmatch:
            return L("Musixmatchの行同期歌詞。カバー範囲は広い。匿名トークン経由で取るため、仕様変更で突然使えなくなることがある。無料・キー不要。")
        case .megalobiz:
            return L("Megalobizの無料API（キー不要）の行同期歌詞。曖昧検索のため、名前と長さで照合してから採用する。他の行同期と役割が重なるためデフォルトではオフ。")
        case .youtubeCaptions:
            return L("再生中動画の字幕トラックを歌詞として使う。字幕がある動画だけ。タイミングは字幕の表示時刻なので、歌い出しと少しずれることがある。自動生成字幕は誤りが多い。")
        case .official:
            return L("YouTube Music公式の歌詞。同期なし（プレーン）。同期歌詞が全滅した時だけ取得する。公式なので本文の正確さは高い。")
        case .genius:
            return L("Geniusの歌詞ページから取得するプレーン歌詞（同期なし）。HTML取得で通信量が重く（数百KB）、公式と役割が重なるためデフォルトではオフ。")
        }
    }
}

extension Settings {

    private static let lyricsOrderKey = "ytlite.lyrics.providerOrder"
    private static let lyricsDisabledKey =
        "ytlite.lyrics.disabledProviders"

    /// 歌詞提供元の取得順（設定で並び替え可能）。
    /// 保存値に無い提供元（後から追加されたもの）は末尾に
    /// 既定順で足し、不明な値・重複は除く
    static var lyricsProviderOrder: [LyricsProvider] {
        get {
            let saved = UserDefaults.standard
                .stringArray(forKey: lyricsOrderKey) ?? []
            var seen = Set<LyricsProvider>()
            var order: [LyricsProvider] = []
            for raw in saved {
                guard let provider = LyricsProvider(rawValue: raw),
                      seen.insert(provider).inserted
                else { continue }
                order.append(provider)
            }
            // 後から追加された提供元は末尾ではなく、
            // 既定順で直前に来る提供元の後ろへ入れる
            let all = LyricsProvider.allCases
            for (index, provider) in all.enumerated()
            where seen.insert(provider).inserted {
                var insertAt = order.count
                for previous in all[..<index].reversed() {
                    if let at = order.firstIndex(of: previous) {
                        insertAt = at + 1
                        break
                    }
                }
                order.insert(provider, at: insertAt)
            }
            return order
        }
        set {
            UserDefaults.standard.set(
                newValue.map(\.rawValue), forKey: lyricsOrderKey)
        }
    }

    /// デフォルトで無効な提供元。Geniusはプレーンで
    /// 公式と重なりHTML取得が重い、Megalobizは曖昧検索で
    /// 他の行同期と重なるため。設定で有効化できる
    static let defaultDisabledLyricsProviders:
        Set<LyricsProvider> = [.genius, .megalobiz]

    /// 無効化された歌詞提供元（取得しない）。
    /// 未保存時はデフォルト無効分を返す
    static var disabledLyricsProviders: Set<LyricsProvider> {
        get {
            guard let saved = UserDefaults.standard
                .stringArray(forKey: lyricsDisabledKey)
            else { return defaultDisabledLyricsProviders }
            return Set(saved
                .compactMap(LyricsProvider.init(rawValue:)))
        }
        set {
            UserDefaults.standard.set(
                newValue.map(\.rawValue), forKey: lyricsDisabledKey)
        }
    }

    /// 有効な提供元を、設定された取得順で
    static var enabledLyricsProviders: [LyricsProvider] {
        let disabled = disabledLyricsProviders
        return lyricsProviderOrder.filter { !disabled.contains($0) }
    }

    /// 順序・有効/無効の変更検知用（歌詞キャッシュの
    /// 無効化に使う）
    static var lyricsProviderSignature: String {
        let disabled = disabledLyricsProviders
        return lyricsProviderOrder
            .map { disabled.contains($0) ? "-\($0.rawValue)"
                                         : $0.rawValue }
            .joined(separator: ",")
    }

    static func resetLyricsProviders() {
        UserDefaults.standard.removeObject(forKey: lyricsOrderKey)
        UserDefaults.standard.removeObject(forKey: lyricsDisabledKey)
    }
}
/// 歌詞取得診断の集約。提供元ごとのHTTP結果・照合棄却・
/// クエリ不良・取得成功を直近イベント列として残す。
/// 曲名・アーティスト名・動画ID・URLは含めない
/// （ホストから提供元名だけを引く）。
/// 全提供元が全滅した曲は呼び出し側（MusicView）で
/// セッション内固定になり、提供元設定を変えるまで
/// 再試行されない。その旨も要約に含める
enum LyricsDiagLog {
    private static let lock = NSLock()
    private static var events: [String] = []
    private static var nameRejects = 0
    private static var durationRejects = 0
    private static var parseRejects = 0
    private static var lastFlushAt = Date.distantPast

    private static func summaryLocked() -> String {
        "直近=["
            + events.suffix(16).joined(separator: " ")
            + "] 累計照合棄却 name=\(nameRejects)"
            + " duration=\(durationRejects)"
            + " parse=\(parseRejects)"
            + " ※全提供元全滅時は曲ごとセッション内固定"
            + "（提供元設定変更まで再試行なし）"
    }

    static func note(_ event: String, flush: Bool = true) {
        lock.lock()
        events.append(event)
        if events.count > 32 {
            events.removeFirst(events.count - 32)
        }
        let text = flush ? summaryLocked() : nil
        if flush { lastFlushAt = Date() }
        lock.unlock()
        if let text { Diag.record(Diag.lyrics, text) }
    }

    /// 照合棄却は候補ループで連続するため記録は間引く
    /// （要約の累計には常に入る）
    static func noteReject(_ kind: String) {
        lock.lock()
        switch kind {
        case "name": nameRejects += 1
        case "duration": durationRejects += 1
        default: parseRejects += 1
        }
        let shouldFlush =
            Date().timeIntervalSince(lastFlushAt) > 3
        let text = shouldFlush ? summaryLocked() : nil
        if shouldFlush { lastFlushAt = Date() }
        lock.unlock()
        if let text { Diag.record(Diag.lyrics, text) }
    }

    private static func providerLabel(host: String?) -> String {
        switch host {
        case "unison.betterlyrics.org": return "unison"
        case "api-lyrics.simpmusic.org": return "simpMusic"
        case "lrc.red": return "lrcRed"
        case "lyrics-api.binimum.org": return "biniLyrics"
        case "api.betterlyrics.org",
             "lyrics-api.boidu.dev": return "betterLyrics"
        case "lyricsplus.binimum.org",
             "lyricsplus.prjktla.my.id": return "lyricsPlus"
        case "itunes.apple.com": return "paxSenix検索"
        case "lyrics.paxsenix.org": return "paxSenix"
        case "apic.musixmatch.com": return "musixmatch"
        case "mobileservice.kugou.com",
             "krcs.kugou.com",
             "lyrics.kugou.com": return "kuGou"
        case "api.megalobiz.com": return "megalobiz"
        case "genius.com": return "genius"
        case "lrclib.net": return "lrclib"
        case "lrchub.coreone.work": return "lrcHub"
        default: return "other"
        }
    }

    static func noteHTTP(url: URL, status: Int?,
                         error: String?, bytes: Int) {
        let label = providerLabel(host: url.host)
        if let error {
            note("\(label):通信エラー\(error)")
        } else if let status, status != 200 {
            note("\(label):HTTP\(status)")
        } else if bytes == 0 {
            note("\(label):200空")
        } else {
            // 200は成功確定ではない（照合・解析で落ち得る）
            // ため、要約への反映は次の記録時に回す
            note("\(label):200", flush: false)
        }
    }

    /// クエリ不良（値そのものは含めない）
    static func noteQuery(provider: String,
                          query: MusicAPI.LyricsQuery) {
        var flags: [String] = []
        if query.title.isEmpty { flags.append("曲名空") }
        if query.artist.isEmpty { flags.append("アーティスト空") }
        if query.duration <= 0 { flags.append("長さ不明") }
        if query.videoID.isEmpty { flags.append("動画ID空") }
        guard !flags.isEmpty else { return }
        note("query不良[\(provider):"
             + flags.joined(separator: ",") + "]")
    }

    /// 取得成功（footer内の既知提供元名だけを拾う。
    /// 投稿者名等は含めない）
    static func noteResult(footer: String, synced: Bool,
                           lines: Int) {
        let known = ["LRCLIB", "BetterLyrics", "LyricsPlus",
                     "SimpMusic", "BiniLyrics", "KuGou",
                     "Musixmatch", "PaxSenix", "lrc.red",
                     "Unison", "Megalobiz", "Genius",
                     "YouTube字幕", "公式"]
        let provider = known.first { footer.contains($0) }
            ?? "不明"
        note("取得成功[\(provider) "
             + (synced ? "同期\(lines)行" : "プレーン") + "]")
    }
}

extension MusicAPI {

    struct LyricsQuery {
        var title: String
        var artist: String
        var duration: Double
        var videoID: String
    }

    // MARK: - 共通ヘルパー

    private static let lyricsUserAgent =
        "YTLite/0.4.0 (https://github.com/386612/yt-lite)"

    static func lyricsHTTP(_ url: URL,
                           headers: [String: String] = [:],
                           timeout: TimeInterval = 8) async -> Data? {
        // raceで確定して取り消された後に、候補ループが
        // 次のリクエストを出さないようにする
        guard !Task.isCancelled else { return nil }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = timeout
        request.setValue(lyricsUserAgent,
                         forHTTPHeaderField: AppNetwork.userAgentHeader)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await AppNetwork.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                LyricsDiagLog.noteHTTP(
                    url: url, status: nil,
                    error: "HTTP応答でない", bytes: 0)
                return nil
            }
            LyricsDiagLog.noteHTTP(url: url,
                                   status: http.statusCode,
                                   error: nil, bytes: data.count)
            guard http.statusCode == 200, !data.isEmpty
            else { return nil }
            // 歌詞応答として異常に大きいものは解析へ渡さない
            // （GeniusのHTMLでも通常この範囲に収まる）
            guard data.count <= 8 * 1024 * 1024 else {
                LyricsDiagLog.noteHTTP(
                    url: url, status: http.statusCode,
                    error: "応答過大", bytes: data.count)
                return nil
            }
            return data
        } catch {
            let nsError = error as NSError
            // race確定後の下位取り消しは失敗ではない
            if nsError.code != NSURLErrorCancelled {
                LyricsDiagLog.noteHTTP(
                    url: url, status: nil,
                    error: "\(nsError.domain) \(nsError.code)",
                    bytes: 0)
            }
            return nil
        }
    }

    static func lyricsJSON(_ url: URL,
                           headers: [String: String] = [:],
                           timeout: TimeInterval = 8)
        async -> [String: Any]? {
        guard let data = await lyricsHTTP(url, headers: headers,
                                          timeout: timeout)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
    }

    static func lyricsURL(_ base: String,
                          _ query: [(String, String)]) -> URL? {
        var components = URLComponents(string: base)
        components?.queryItems = query
            .filter { !$0.1.isEmpty }
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        return components?.url
    }

    /// 応答由来の値をURLパスへ入れる時のエンコード
    /// （ISRC・候補ID等に / や ? が混ざってもパスを
    /// 壊したり別経路へ飛ばしたりしない）
    static func lyricsPathComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? value
    }

    /// 同期行を整えて MusicLyrics にする。行数が少なすぎる
    /// もの（誤取得・断片）は捨てる
    static func syncedLyricsResult(_ rawLines: [SyncedLyricLine],
                                   footer: String) -> MusicLyrics? {
        var seen = Set<String>()
        var lines: [SyncedLyricLine] = []
        for line in rawLines.sorted(by: { $0.time < $1.time }) {
            let text = line.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 異常な時刻値（inf・巨大値）は捨てる。
            // Int変換でトラップするため上限も見る
            guard line.time.isFinite, line.time >= 0,
                  line.time < 86_400 else { continue }
            let key = "\(Int(line.time * 10))|\(text)"
            guard seen.insert(key).inserted else { continue }
            lines.append(SyncedLyricLine(
                id: lines.count,
                time: line.time,
                text: text,
                words: line.words.filter {
                    $0.time.isFinite && $0.end.isFinite
                        && $0.time >= 0 && $0.time < 86_400
                        && $0.end >= 0 && $0.end < 86_400
                }))
        }
        guard lines.count >= 3 else {
            LyricsDiagLog.noteReject("parse")
            return nil
        }
        LyricsDiagLog.noteResult(footer: footer, synced: true,
                                 lines: lines.count)
        return MusicLyrics(
            text: lines.map(\.text).joined(separator: "\n"),
            footer: footer, lines: lines)
    }

    static func plainLyricsResult(_ text: String,
                                  footer: String) -> MusicLyrics? {
        // LRCメタタグ行（[id:...] [ar:...]等）は表示しない
        let trimmed = text
            .components(separatedBy: "\n")
            .filter { line in
                let t = line.trimmingCharacters(
                    in: .whitespaces)
                if t.count == 3, t.hasPrefix("v"),
                   t.hasSuffix(":"),
                   t[t.index(t.startIndex, offsetBy: 1)]
                       .isNumber { return false }
                return !(t.hasPrefix("[") && t.hasSuffix("]")
                    && t.contains(":"))
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 20 else {
            LyricsDiagLog.noteReject("parse")
            return nil
        }
        LyricsDiagLog.noteResult(footer: footer, synced: false,
                                 lines: 0)
        return MusicLyrics(text: trimmed, footer: footer)
    }

    /// 曲名・アーティストの一致判定（LRCLIB用と同じ考え方）。
    /// アーティスト不明の候補は曲名だけで通す
    static func lyricsNameMatches(candidateTitle: String,
                                  candidateArtist: String,
                                  query: LyricsQuery) -> Bool {
        func matches(_ a: String, _ b: String) -> Bool {
            let x = normalize(a)
            let y = normalize(b)
            guard !x.isEmpty, !y.isEmpty else { return false }
            if x == y { return true }
            let shorter = min(x.count, y.count)
            return shorter >= 3 && (x.contains(y) || y.contains(x))
        }
        guard matches(candidateTitle, query.title) else {
            LyricsDiagLog.noteReject("name")
            return false
        }
        if query.artist.isEmpty || candidateArtist.isEmpty {
            return true
        }
        if matches(candidateArtist, query.artist) { return true }
        let parts = query.artist.components(
            separatedBy: CharacterSet(charactersIn: "、,&／/"))
        if parts.contains(where: {
            matches(candidateArtist,
                    $0.trimmingCharacters(in: .whitespaces))
        }) {
            return true
        }
        LyricsDiagLog.noteReject("name")
        return false
    }

    /// 長さ照合。どちらか不明なら通し、数秒以上違うものは
    /// 別バージョンとして除く
    static func lyricsDurationMatches(candidate: Double?,
                                      query: LyricsQuery) -> Bool {
        guard query.duration > 0, let candidate, candidate > 0
        else { return true }
        if abs(candidate - query.duration) <= 4 { return true }
        LyricsDiagLog.noteReject("duration")
        return false
    }

    /// JSONを再帰的に歩いて、指定キーの文字列値を集める
    static func collectStrings(_ node: Any?,
                               keys: Set<String>,
                               into: inout [String: String],
                               depth: Int = 0) {
        // 異常に入れ子深いJSONで再帰が暴れないよう上限を付ける。
        // 探すキーは全て見つかったらそれ以上歩かない
        guard depth < 24, into.count < keys.count else { return }
        if let dict = node as? [String: Any] {
            for (key, value) in dict {
                if keys.contains(key), into[key] == nil,
                   let text = value as? String, !text.isEmpty {
                    into[key] = text
                }
                collectStrings(value, keys: keys, into: &into,
                               depth: depth + 1)
            }
        } else if let array = node as? [Any] {
            for value in array {
                collectStrings(value, keys: keys, into: &into,
                               depth: depth + 1)
            }
        }
    }

    /// HTMLエンティティを1回だけ解く。&amp;を先に置換する
    /// 逐次置換だと &amp;lt; が &lt; を経て < まで二重に
    /// 解けてしまうため、単一パスで写す
    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&"),
              let regex = LyricsRegex.htmlEntity else { return text }
        let ns = text as NSString
        var output = ""
        var last = 0
        for match in regex.matches(
            in: text,
            range: NSRange(location: 0, length: ns.length)) {
            output += ns.substring(
                with: NSRange(location: last,
                              length: match.range.location - last))
            let code = ns.substring(with: match.range(at: 1))
            switch code {
            case "amp": output += "&"
            case "lt": output += "<"
            case "gt": output += ">"
            case "quot": output += "\""
            case "apos", "#39": output += "'"
            case "nbsp": output += " "
            default:
                let value: UInt32?
                if code.hasPrefix("#x") {
                    value = UInt32(code.dropFirst(2), radix: 16)
                } else if code.hasPrefix("#") {
                    value = UInt32(code.dropFirst())
                } else {
                    value = nil
                }
                if let value, let scalar = UnicodeScalar(value) {
                    output += String(scalar)
                } else {
                    output += ns.substring(with: match.range)
                }
            }
            last = match.range.location + match.range.length
        }
        output += ns.substring(from: last)
        return output
    }

    static func stripHTMLTags(_ html: String) -> String {
        var text = html
        for tag in ["<br>", "<br/>", "<br />"] {
            text = text.replacingOccurrences(of: tag, with: "\n")
        }
        if let regex = LyricsRegex.htmlTag {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0,
                               length: (text as NSString).length),
                withTemplate: "")
        }
        return decodeHTMLEntities(text)
    }

    /// TTML（Apple Music形式）のパース。spanのbegin/endが
    /// あれば単語時刻として拾う
    static func parseTTML(_ ttml: String) -> [SyncedLyricLine] {
        guard let regex = LyricsRegex.ttmlParagraph
        else { return [] }
        let ns = ttml as NSString
        var lines: [SyncedLyricLine] = []
        for match in regex.matches(
            in: ttml,
            range: NSRange(location: 0, length: ns.length)) {
            guard let time = parseTTMLTime(
                ns.substring(with: match.range(at: 1)))
            else { continue }
            let rawBody = ns.substring(with: match.range(at: 2))
            let body = stripHTMLTags(rawBody)
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            var words: [SyncedLyricWord] = []
            if let spanRegex = LyricsRegex.ttmlSpan {
                let bodyNS = rawBody as NSString
                for span in spanRegex.matches(
                    in: rawBody,
                    range: NSRange(location: 0,
                                   length: bodyNS.length)) {
                    let attrs = bodyNS.substring(
                        with: span.range(at: 1))
                    func attr(_ name: String) -> String? {
                        let regex = name == "begin"
                            ? LyricsRegex.ttmlBegin
                            : LyricsRegex.ttmlEnd
                        guard let regex,
                              let match = regex.firstMatch(
                                in: attrs,
                                range: NSRange(
                                    location: 0,
                                    length: (attrs as NSString)
                                        .length))
                        else { return nil }
                        return (attrs as NSString).substring(
                            with: match.range(at: 1))
                    }
                    guard let beginText = attr("begin"),
                          let begin = parseTTMLTime(beginText)
                    else { continue }
                    let end = attr("end").flatMap(parseTTMLTime)
                    let text = stripHTMLTags(
                        bodyNS.substring(with: span.range(at: 2)))
                    if !text.isEmpty {
                        words.append(SyncedLyricWord(
                            time: begin,
                            end: end ?? begin + 0.4,
                            text: text))
                    }
                }
            }
            lines.append(SyncedLyricLine(id: lines.count,
                                         time: time, text: body,
                                         words: words))
        }
        return lines
    }

    /// "62.345" / "1:02.345" / "1:02:03.4" を秒へ
    static func parseTTMLTime(_ text: String) -> Double? {
        let parts = text.split(separator: ":")
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite,
                  value >= 0 else { return nil }
            total = total * 60 + value
        }
        // infや異常値で後段のInt変換が落ちないよう弾く
        guard total.isFinite, total < 86_400 else { return nil }
        return total
    }

    /// 文字列がLRCかTTMLかプレーンかを判別して結果にする
    static func lyricsFromText(_ text: String,
                               footer: String) -> MusicLyrics? {
        let trimmed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<tt") || trimmed.contains("<p ") {
            // TTMLをプレーン本文として表示しない
            return syncedLyricsResult(parseTTML(trimmed),
                                      footer: footer)
        }
        if let result = syncedLyricsResult(parseLRC(trimmed),
                                           footer: footer) {
            return result
        }
        return plainLyricsResult(trimmed, footer: footer)
    }

    // MARK: - 動画ID一致（Unison / SimpMusic）

    /// Unison（unison.betterlyrics.org）。動画IDで引ける
    /// コミュニティ同期歌詞。キー不要。出典と投稿者名の
    /// 表示が利用条件のため footer に入れる
    func unisonLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "unison",
                                query: query)
        var attempts: [[(String, String)]] = [
            [("v", query.videoID)],
        ]
        if !query.artist.isEmpty {
            attempts.append([
                ("song", query.title),
                ("artist", query.artist),
                ("duration", query.duration > 0
                    ? String(Int(query.duration.rounded())) : ""),
            ])
        }
        for attempt in attempts {
            guard let url = Self.lyricsURL(
                "https://unison.betterlyrics.org/lyrics", attempt),
                  let json = await Self.lyricsJSON(url),
                  json["success"] as? Bool == true,
                  let data = json["data"] as? [String: Any],
                  let body = data["lyrics"] as? String,
                  !body.isEmpty
            else { continue }
            // 曲名検索の時は別曲を掴んでいないか確認する
            if attempt.first?.0 == "song",
               !Self.lyricsNameMatches(
                   candidateTitle: data["song"] as? String ?? "",
                   candidateArtist: data["artist"] as? String ?? "",
                   query: query) {
                continue
            }
            var footer = "Lyrics from Unison"
            if let submitter = data["submitter"] as? [String: Any],
               let name = submitter["displayName"] as? String,
               !name.isEmpty {
                footer += "・submitted by \(name)"
            }
            if let result = Self.lyricsFromText(body,
                                                footer: footer) {
                return result
            }
        }
        return nil
    }

    /// SimpMusic（api-lyrics.simpmusic.org）。動画ID索引の
    /// コミュニティ歌詞。読み取りはキー不要だが、User-Agentが
    /// SimpMusicLyricsで始まらないと403（「SimpMusicクライアント
    /// 専用」）になるため、その形式で名乗る（2026-12-18実測）
    func simpMusicLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "simpMusic",
                                query: query)
        let headers = [
            AppNetwork.userAgentHeader: "SimpMusicLyrics/1.0 YTLite/0.4.0 "
                + "(https://github.com/386612/yt-lite)",
            "Accept": "application/json",
            "Content-Type": "application/json",
        ]
        guard let url = URL(
            string: "https://api-lyrics.simpmusic.org/v1/"
                + Self.lyricsPathComponent(query.videoID)),
              let json = await Self.lyricsJSON(url, headers: headers),
              let tracks = json["data"] as? [[String: Any]],
              !tracks.isEmpty
        else { return nil }
        // 同じ動画に複数カットがある時は長さが一番近いものを
        let ranked = tracks.sorted {
            let a = ($0["durationSeconds"] as? Double)
                ?? ($0["duration"] as? Double) ?? 0
            let b = ($1["durationSeconds"] as? Double)
                ?? ($1["duration"] as? Double) ?? 0
            return abs(a - query.duration) < abs(b - query.duration)
        }
        // 動画ID一致なので、長さが離れていても捨てずに
        // 近い順に試す（MV版など長さが違うことがある）
        for track in ranked {
            for key in ["richSyncLyrics", "syncedLyrics",
                        "plainLyric", "plainLyrics", "lyrics"] {
                guard let body = track[key] as? String,
                      !body.isEmpty
                else { continue }
                // richSyncはHTMLエスケープされて返ることがある。
                // ただし無条件に先行デコードすると、本文中の
                // &amp; 等が後段（stripHTMLTags）でもう一度
                // 解けて二重デコードになるため、エスケープ
                // されたマークアップが見える時だけ解く
                let decoded = body.contains("&lt;")
                    ? Self.decodeHTMLEntities(body) : body
                if let result = Self.lyricsFromText(
                    decoded,
                    footer: L("同期歌詞: SimpMusic")) {
                    return result
                }
            }
        }
        return nil
    }

    /// LRCHub（lrchub.coreone.work）。単語同期歌詞のAPI。
    /// 曲名・アーティスト・動画IDで引く。キー不要
    func lrcHubLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "lrcHub",
                                query: query)
        guard !query.artist.isEmpty,
              let url = Self.lyricsURL(
                "https://lrchub.coreone.work/api/lyrics",
                [("track", query.title),
                 ("artist", query.artist),
                 ("video_id", query.videoID)]),
              let json = await Self.lyricsJSON(url)
        else { return nil }
        // 長さが大きく違う候補は別曲として捨てる
        if query.duration > 0,
           let candidate = (json["duration"] as? Double)
               ?? (json["duration"] as? Int).map(Double.init),
           candidate > 0,
           abs(candidate - query.duration) > 30 {
            LyricsDiagLog.noteReject("duration")
            return nil
        }
        if let title = json["title"] as? String
            ?? json["track"] as? String,
           let artist = json["artist_name"] as? String
            ?? json["artist"] as? String,
           !Self.lyricsNameMatches(
               candidateTitle: title,
               candidateArtist: artist, query: query) {
            LyricsDiagLog.noteReject("name")
            return nil
        }
        for key in ["dynamic_lrc", "dynamic_lyrics",
                    "synced_lyrics", "lyrics"] {
            guard let body = json[key] as? String,
                  !body.isEmpty,
                  let result = Self.lyricsFromText(
                      body, footer: L("同期歌詞: LRCHub"))
            else { continue }
            return result
        }
        return nil
    }

    // MARK: - 単語同期（Apple Music TTML系）

    /// lrc.red。検索してISRCでTTMLを取る。User-Agent識別と
    /// 出典表示が利用条件
    func lrcRedLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "lrcRed",
                                query: query)
        guard let url = Self.lyricsURL(
            "https://lrc.red/search.json",
            [("q", "\(query.title) \(query.artist)")]),
              let json = await Self.lyricsJSON(url),
              let hits = json["hits"] as? [[String: Any]]
        else { return nil }
        // モデル生成同期（byModel）は後回し
        let ranked = hits.sorted {
            (($0["byModel"] as? Bool) == true ? 1 : 0)
                < (($1["byModel"] as? Bool) == true ? 1 : 0)
        }
        // 照合を通った候補だけ数え、TTML取得は上位3件まで
        // （Megalobizと同じ上限。全件直列に取らない）
        var tried = 0
        for hit in ranked {
            guard let isrc = hit["isrc"] as? String, !isrc.isEmpty,
                  Self.lyricsNameMatches(
                      candidateTitle: hit["title"] as? String ?? "",
                      candidateArtist: hit["artist"] as? String ?? "",
                      query: query),
                  Self.lyricsDurationMatches(
                      candidate: hit["duration"] as? Double,
                      query: query)
            else { continue }
            tried += 1
            if tried > 3 { break }
            guard let ttmlURL = URL(
                      string: "https://lrc.red/s/"
                        + Self.lyricsPathComponent(isrc)
                        + ".ttml"),
                  let data = await Self.lyricsHTTP(ttmlURL),
                  let body = String(data: data, encoding: .utf8),
                  let result = Self.lyricsFromText(
                      body, footer: L("同期歌詞: lrc.red"))
            else { continue }
            return result
        }
        return nil
    }

    /// BiniLyrics（lyrics-api.binimum.org）。応答形式の揺れに
    /// 備えて、TTML本文／歌詞URL／lrc.red形式のhitsを
    /// どれでも拾う
    func biniLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "biniLyrics",
                                query: query)
        guard let url = Self.lyricsURL(
            "https://lyrics-api.binimum.org/getLyrics",
            [("q", "\(query.title) \(query.artist)")]),
              let data = await Self.lyricsHTTP(url)
        else { return nil }
        if let body = String(data: data, encoding: .utf8),
           body.contains("<tt"),
           let result = Self.lyricsFromText(
               body, footer: L("同期歌詞: BiniLyrics")) {
            return result
        }
        guard let json = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        var found: [String: String] = [:]
        Self.collectStrings(
            json,
            keys: ["ttml", "lyricsUrl", "lyricsURL", "url",
                   "lyrics", "isrc"],
            into: &found)
        if let ttml = found["ttml"],
           let result = Self.lyricsFromText(
               ttml, footer: L("同期歌詞: BiniLyrics")) {
            return result
        }
        for key in ["lyricsUrl", "lyricsURL", "url"] {
            // 応答が指す任意URLへは飛ばない。既知の歌詞
            // 提供元ホスト（とそのサブドメイン）だけ許可する
            guard let link = found[key],
                  let linkURL = URL(string: link),
                  linkURL.scheme == "https",
                  let host = linkURL.host?.lowercased(),
                  ["binimum.org", "lrc.red",
                   "betterlyrics.org", "boidu.dev",
                   "prjktla.my.id"].contains(where: {
                       host == $0 || host.hasSuffix("." + $0)
                   }),
                  let bodyData = await Self.lyricsHTTP(linkURL),
                  let body = String(data: bodyData,
                                    encoding: .utf8),
                  let result = Self.lyricsFromText(
                      body, footer: L("同期歌詞: BiniLyrics"))
            else { continue }
            return result
        }
        if let isrc = found["isrc"],
           let ttmlURL = URL(
               string: "https://lrc.red/s/"
                   + Self.lyricsPathComponent(isrc) + ".ttml"),
           let bodyData = await Self.lyricsHTTP(ttmlURL),
           let body = String(data: bodyData, encoding: .utf8),
           let result = Self.lyricsFromText(
               body, footer: L("同期歌詞: BiniLyrics")) {
            return result
        }
        if let body = found["lyrics"] {
            return Self.lyricsFromText(
                body, footer: L("同期歌詞: BiniLyrics"))
        }
        return nil
    }

    /// BetterLyrics（api.betterlyrics.org）。キャッシュミス時は
    /// キーを要求される場合があり、その時は単に次へ落ちる
    func betterLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "betterLyrics",
                                query: query)
        let bases = ["https://api.betterlyrics.org/getLyrics",
                     "https://lyrics-api.boidu.dev/getLyrics"]
        return await Self.firstMirrorResult(bases.map { base in
            { await self.betterLyricsMirror(base, query: query) }
        })
    }

    private func betterLyricsMirror(
        _ base: String, query: LyricsQuery) async -> MusicLyrics? {
        guard let url = Self.lyricsURL(base, [
            ("s", query.title),
            ("a", query.artist),
            ("d", query.duration > 0
                ? String(Int(query.duration.rounded())) : ""),
            ("videoId", query.videoID),
        ]),
              let json = await Self.lyricsJSON(url)
        else { return nil }
        var found: [String: String] = [:]
        Self.collectStrings(json, keys: ["ttml", "lyrics"],
                            into: &found)
        for key in ["ttml", "lyrics"] {
            guard let body = found[key],
                  let result = Self.lyricsFromText(
                      body, footer: L("同期歌詞: BetterLyrics"))
            else { continue }
            return result
        }
        return nil
    }

    /// LyricsPlus（ミラー2件）。v2の行＋音節JSONを拾う
    func lyricsPlusLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "lyricsPlus",
                                query: query)
        let bases = ["https://lyricsplus.binimum.org",
                     "https://lyricsplus.prjktla.my.id"]
        return await Self.firstMirrorResult(bases.map { base in
            { await self.lyricsPlusMirror(base, query: query) }
        })
    }

    private func lyricsPlusMirror(
        _ base: String, query: LyricsQuery) async -> MusicLyrics? {
        guard let url = Self.lyricsURL(
            base + "/v2/lyrics/get", [
                ("title", query.title),
                ("artist", query.artist),
                ("duration", query.duration > 0
                    ? String(Int(query.duration.rounded())) : ""),
                ("source",
                 "apple,lyricsplus,qq,musixmatch-word,deezer"),
            ]),
              let json = await Self.lyricsJSON(url, timeout: 10)
        else { return nil }
        if let metadata = json["metadata"] as? [String: Any],
           let gotTitle = metadata["title"] as? String,
           !gotTitle.isEmpty,
           !Self.lyricsNameMatches(
               candidateTitle: gotTitle,
               candidateArtist:
                   metadata["artist"] as? String ?? "",
               query: query) {
            return nil
        }
        guard let rows = json["lyrics"] as? [[String: Any]]
        else { return nil }
        var lines: [SyncedLyricLine] = []
        for row in rows {
            let syllables = (row["syllabus"] as? [[String: Any]])
                ?? (row["syllables"] as? [[String: Any]])
                ?? []
            var text = row["text"] as? String ?? ""
            if text.isEmpty, !syllables.isEmpty {
                text = syllables.compactMap {
                    ($0["text"] as? String)
                        ?? ($0["syllable"] as? String)
                        ?? ($0["word"] as? String)
                }.joined()
            }
            var time = Self.lyricsTimeValue(row, query: query)
            if time == nil, let first = syllables.first {
                time = Self.lyricsTimeValue(first, query: query)
            }
            guard let time else { continue }
            var words: [SyncedLyricWord] = []
            for syllable in syllables {
                guard let wordTime = Self.lyricsTimeValue(
                        syllable, query: query),
                      let wordText =
                        (syllable["text"] as? String)
                        ?? (syllable["syllable"] as? String)
                        ?? (syllable["word"] as? String),
                      !wordText.isEmpty else { continue }
                words.append(SyncedLyricWord(
                    time: wordTime, end: wordTime + 0.4,
                    text: wordText))
            }
            for index in words.indices
            where index + 1 < words.count {
                words[index].end = words[index + 1].time
            }
            lines.append(SyncedLyricLine(id: lines.count,
                                         time: time,
                                         text: text,
                                         words: words))
        }
        if let result = Self.syncedLyricsResult(
            lines, footer: L("同期歌詞: LyricsPlus")) {
            return result
        }
        return nil
    }

    /// 行JSONの時刻値。秒／ミリ秒の両表記を吸収する
    static func lyricsTimeValue(_ row: [String: Any],
                                query: LyricsQuery) -> Double? {
        for key in ["time", "startTime", "start", "timestamp",
                    "begin", "start_time", "offset"] {
            guard let value = (row[key] as? NSNumber)?
                    .doubleValue,
                  value.isFinite, value >= 0 else { continue }
            // 1000超を一律msにすると、1000秒超の曲の秒表記を
            // 潰してしまう。曲長が分かれば、秒として収まる
            // 値は秒、収まらずmsとして収まる値はmsとみなす
            let seconds: Double
            if query.duration > 0 {
                let limit = query.duration * 1.5 + 60
                seconds = value <= limit ? value : value / 1000
            } else {
                seconds = value > 1000 ? value / 1000 : value
            }
            // 異常な巨大値は時刻として採用しない
            if seconds < 86_400 { return seconds }
        }
        return nil
    }

    /// PaxSenix。キー必須の他経路は使わず、キー不要の
    /// Apple Music経路だけ（iTunes検索で曲IDを引いてTTML）
    func paxSenixLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "paxSenix",
                                query: query)
        guard let searchURL = Self.lyricsURL(
            "https://itunes.apple.com/search", [
                ("term", "\(query.title) \(query.artist)"),
                ("entity", "song"),
                ("country", "JP"),
                ("limit", "10"),
            ]),
              let json = await Self.lyricsJSON(searchURL),
              let results = json["results"] as? [[String: Any]]
        else { return nil }
        // 照合を通った候補だけ数え、TTML取得は上位3件まで
        var tried = 0
        for item in results {
            guard let trackID = item["trackId"] as? Int,
                  Self.lyricsNameMatches(
                      candidateTitle:
                          item["trackName"] as? String ?? "",
                      candidateArtist:
                          item["artistName"] as? String ?? "",
                      query: query),
                  Self.lyricsDurationMatches(
                      candidate: (item["trackTimeMillis"]
                          as? Double).map { $0 / 1000 },
                      query: query)
            else { continue }
            tried += 1
            if tried > 3 { break }
            guard let url = Self.lyricsURL(
                      "https://lyrics.paxsenix.org/apple-music/lyrics",
                      [("id", String(trackID)), ("ttml", "true")]),
                  let data = await Self.lyricsHTTP(url, timeout: 10)
            else { continue }
            if let body = String(data: data, encoding: .utf8),
               body.contains("<tt"),
               let result = Self.lyricsFromText(
                   body, footer: L("同期歌詞: PaxSenix")) {
                return result
            }
            guard let envelope = try? JSONSerialization
                    .jsonObject(with: data)
            else { continue }
            var found: [String: String] = [:]
            Self.collectStrings(
                envelope,
                keys: ["ttml", "content", "lyrics", "data", "xml"],
                into: &found)
            for key in ["ttml", "content", "lyrics", "data", "xml"] {
                guard let body = found[key],
                      let result = Self.lyricsFromText(
                          body, footer: L("同期歌詞: PaxSenix"))
                else { continue }
                return result
            }
        }
        return nil
    }
}

extension MusicAPI {

    // MARK: - 行同期（Musixmatch / KuGou / Megalobiz）

    /// Musixmatch。公式APIキーは使わず、Android版の匿名
    /// トークン経路で同期歌詞（LRC）を取る。デスクトップ版
    /// （apic-desktop / web-desktop-app-v1.0）のtoken.getは
    /// ゼロ並びのプレースホルダしか返さなくなり、そのトークン
    /// では無関係な曲が返る。Android版（apic /
    /// android-player-v1.0）は実トークンが返る（2026-12-18実測）
    func musixmatchLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "musixmatch",
                                query: query)
        let headers = [
            AppNetwork.userAgentHeader: "Dalvik/2.1.0 (Linux; U; Android 14; "
                + "Pixel 8 Build/AP1A.240405.002)",
        ]
        // トークンは期限内再利用し、曲ごとにtoken.getを
        // 叩かない。再利用トークンでmacro取得自体が
        // 失敗した時だけ捨てて1回取り直す（失効対策。
        // 照合不一致では取り直さない）
        if let cached = MusixmatchTokenCache.shared.cached() {
            let attempt = await musixmatchFetch(
                query, headers: headers, token: cached.token)
            if attempt.macroFetched { return attempt.result }
            MusixmatchTokenCache.shared.invalidate()
        }
        guard let fresh = await Self.musixmatchToken(
            headers: headers) else { return nil }
        return await musixmatchFetch(
            query, headers: headers, token: fresh).result
    }

    private static func musixmatchToken(
        headers: [String: String]) async -> String? {
        let guid = UUID().uuidString
        guard let tokenURL = lyricsURL(
            "https://apic.musixmatch.com/ws/1.1/token.get",
            [("app_id", "android-player-v1.0"),
             ("guid", guid),
             ("format", "json")]),
              let tokenJSON = await lyricsJSON(
                  tokenURL, headers: headers),
              let token = (((tokenJSON["message"]
                  as? [String: Any])?["body"]
                  as? [String: Any])?["user_token"] as? String),
              !token.isEmpty,
              // プレースホルダ（ゼロ並び・UpgradeOnly）は捨てる
              !token.allSatisfy({ $0 == "0" }),
              !token.contains("UpgradeOnly")
        else { return nil }
        MusixmatchTokenCache.shared.store(token: token,
                                          guid: guid)
        return token
    }

    /// macroFetched=falseは応答自体が取れなかった場合
    /// （トークン失効の可能性）。照合不一致・歌詞無しは
    /// macroFetched=trueでresult=nil
    private func musixmatchFetch(
        _ query: LyricsQuery, headers: [String: String],
        token: String)
        async -> (result: MusicLyrics?, macroFetched: Bool) {
        guard let url = Self.lyricsURL(
                  "https://apic.musixmatch.com/ws/1.1/"
                      + "macro.subtitles.get", [
                      ("format", "json"),
                      ("namespace", "lyrics_richsynced"),
                      ("subtitle_format", "lrc"),
                      ("q_track", query.title),
                      ("q_artist", query.artist),
                      ("q_duration", query.duration > 0
                          ? String(Int(query.duration.rounded()))
                          : ""),
                      ("app_id", "android-player-v1.0"),
                      ("usertoken", token),
                  ]),
              let json = await Self.lyricsJSON(
                  url, headers: headers, timeout: 10),
              let macroCalls = (((json["message"]
                  as? [String: Any])?["body"]
                  as? [String: Any])?["macro_calls"]
                  as? [String: Any])
        else { return (nil, false) }
        // 別曲を掴んでいないか、matcher側の曲情報で確認する
        if let trackCall = macroCalls["matcher.track.get"]
                as? [String: Any],
           let track = (((trackCall["message"]
               as? [String: Any])?["body"]
               as? [String: Any])?["track"] as? [String: Any]),
           let name = track["track_name"] as? String,
           !name.isEmpty,
           !Self.lyricsNameMatches(
               candidateTitle: name,
               candidateArtist:
                   track["artist_name"] as? String ?? "",
               query: query) {
            return (nil, true)
        }
        var found: [String: String] = [:]
        Self.collectStrings(
            macroCalls, keys: ["subtitle_body", "lyrics_body"],
            into: &found)
        // 同期が無い曲はプレーン本文だけ返ることがある
        if let body = found["subtitle_body"] {
            return (Self.lyricsFromText(
                body, footer: L("同期歌詞: Musixmatch")), true)
        }
        guard let body = found["lyrics_body"] else {
            return (nil, true)
        }
        return (Self.lyricsFromText(
            body, footer: L("歌詞: Musixmatch")), true)
    }

    /// KuGou。曲検索→歌詞候補→LRCダウンロード（base64）
    func kuGouLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "kuGou",
                                query: query)
        guard let searchURL = Self.lyricsURL(
            "https://mobileservice.kugou.com/api/v3/search/song", [
                ("version", "9108"), ("plat", "0"),
                ("pagesize", "20"), ("showtype", "1"),
                ("keyword", "\(query.title) \(query.artist)"),
            ]),
              let json = await Self.lyricsJSON(searchURL),
              let info = ((json["data"] as? [String: Any])?["info"]
                  as? [[String: Any]])
        else { return nil }
        // 照合を通った候補だけ数え、候補取得＋ダウンロードは
        // 上位3件まで（1件で2リクエスト使うため）
        var tried = 0
        for song in info {
            guard let hash = song["hash"] as? String, !hash.isEmpty,
                  Self.lyricsNameMatches(
                      candidateTitle:
                          song["songname"] as? String ?? "",
                      candidateArtist:
                          song["singername"] as? String ?? "",
                      query: query),
                  Self.lyricsDurationMatches(
                      candidate: song["duration"] as? Double,
                      query: query)
            else { continue }
            tried += 1
            if tried > 3 { break }
            guard let candidateURL = Self.lyricsURL(
                      "https://krcs.kugou.com/search", [
                          ("ver", "1"), ("man", "yes"),
                          ("client", "mobi"), ("hash", hash),
                      ]),
                  let candidateJSON = await Self.lyricsJSON(
                      candidateURL),
                  let candidates = candidateJSON["candidates"]
                      as? [[String: Any]],
                  let first = candidates.first,
                  let downloadURL = Self.lyricsURL(
                      "https://lyrics.kugou.com/download", [
                          ("ver", "1"), ("client", "pc"),
                          ("fmt", "lrc"), ("charset", "utf8"),
                          ("id", Self.lyricsStringValue(first["id"])),
                          ("accesskey",
                           first["accesskey"] as? String ?? ""),
                      ]),
                  let downloadJSON = await Self.lyricsJSON(
                      downloadURL),
                  let content = downloadJSON["content"] as? String,
                  let decoded = Data(base64Encoded: content),
                  let body = String(data: decoded, encoding: .utf8)
            else { continue }
            // クレジット行（作词：等）と宣伝行は落とす
            let cleaned = body
                .components(separatedBy: "\n")
                .filter { line in
                    !line.contains("酷狗")
                        && !line.contains("作词")
                        && !line.contains("作曲")
                        && !line.contains("编曲")
                }
                .joined(separator: "\n")
            if let result = Self.lyricsFromText(
                cleaned, footer: L("同期歌詞: KuGou")) {
                return result
            }
        }
        return nil
    }

    static func lyricsStringValue(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? Int { return String(number) }
        if let number = value as? Double {
            return String(Int(number))
        }
        return ""
    }

    /// Megalobiz。旧検索ページ（/search/all）は410 Goneに
    /// なったため、公式の無料API（キー不要、非商用・出典
    /// リンク表示が条件）で検索してLRCを取る。
    /// https://megalobiz.com/developers
    func megalobizLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "megalobiz",
                                query: query)
        guard let searchURL = Self.lyricsURL(
            "https://api.megalobiz.com/api/public/v1/search", [
                ("title", query.title),
                ("artist", query.artist),
                ("duration", query.duration > 0
                    ? String(Int(query.duration.rounded())) : ""),
                ("limit", "10"),
            ]),
              let json = await Self.lyricsJSON(searchURL),
              let results = json["results"] as? [[String: Any]]
        else { return nil }
        // APIは曖昧検索で別曲も返すため、曲名・アーティストと
        // 長さが合う候補だけを上位から試す
        var tried = 0
        for candidate in results {
            let id = Self.lyricsStringValue(candidate["id"])
            guard !id.isEmpty,
                  Self.lyricsNameMatches(
                      candidateTitle:
                          candidate["title"] as? String ?? "",
                      candidateArtist:
                          candidate["artist"] as? String ?? "",
                      query: query),
                  Self.lyricsDurationMatches(
                      candidate: candidate["duration"] as? Double,
                      query: query)
            else { continue }
            tried += 1
            if tried > 3 { break }
            guard let lrcURL = Self.lyricsURL(
                "https://api.megalobiz.com/api/public/v1/lrc/"
                    + Self.lyricsPathComponent(id),
                [("format", "lrc")]),
                  let data = await Self.lyricsHTTP(lrcURL),
                  let text = String(data: data, encoding: .utf8)
            else { continue }
            // [ti:]タグがあれば曲名照合、[length:]があれば
            // 長さ照合をする
            if let titleTag = Self.lrcTagValue(text, tag: "ti"),
               !Self.lyricsNameMatches(candidateTitle: titleTag,
                                       candidateArtist: "",
                                       query: query) {
                continue
            }
            if let lengthTag = Self.lrcTagValue(text, tag: "length"),
               let length = Self.parseTTMLTime(lengthTag),
               !Self.lyricsDurationMatches(candidate: length,
                                           query: query) {
                continue
            }
            var footer = L("同期歌詞: Megalobiz")
            if let pageURL = candidate["url"] as? String,
               pageURL.hasPrefix("https://megalobiz.com/lrc/") {
                footer += "\n" + pageURL
            }
            if let result = Self.syncedLyricsResult(
                Self.parseLRC(text), footer: footer) {
                return result
            }
        }
        return nil
    }

    static func lrcTagValue(_ text: String,
                            tag: String) -> String? {
        // [ti:...] / [length:...] の単純走査（正規表現を
        // 候補ごとにコンパイルしない）
        let prefix = "[\(tag):"
        guard let start = text.range(of: prefix),
              let end = text.range(
                  of: "]", range: start.upperBound..<text.endIndex)
        else { return nil }
        return String(text[start.upperBound..<end.lowerBound])
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - YouTube字幕

    /// 再生中動画の字幕トラック（プレーヤーが保持している
    /// もの）を同期歌詞として使う。追加のplayer取得はしない
    func captionLyrics(
        tracks: [InnerTube.CaptionTrackInfo]) async -> MusicLyrics? {
        if tracks.isEmpty {
            LyricsDiagLog.note("query不良[captions:字幕トラック無し]")
        }
        let ranked = tracks.sorted { a, b in
            func rank(_ track: InnerTube.CaptionTrackInfo) -> Int {
                let ja = track.languageCode.hasPrefix("ja")
                switch (track.isAutoGenerated, ja) {
                case (false, true): return 0
                case (false, false): return 1
                case (true, true): return 2
                case (true, false): return 3
                }
            }
            return rank(a) < rank(b)
        }
        // 最上位トラックのcueが空・解析できない場合は
        // 次点トラックも試す（上位3件まで）
        for track in ranked.prefix(3) {
            let cues = await InnerTube.captionCues(track: track)
            if cues.isEmpty {
                LyricsDiagLog.note("captions:cue0件")
                continue
            }
            let lines = cues.map { cue in
                SyncedLyricLine(
                    id: 0, time: cue.start,
                    text: cue.text
                        .replacingOccurrences(of: "\n", with: " "))
            }
            let footer = track.isAutoGenerated
                ? L("同期歌詞: YouTube字幕（自動生成）")
                : L("同期歌詞: YouTube字幕")
            if let result = Self.syncedLyricsResult(
                lines, footer: footer) {
                return result
            }
        }
        return nil
    }

    // MARK: - Genius（プレーン）

    /// Genius。公式APIキーは使わず、公開検索＋歌詞ページの
    /// 本文抽出。同期は無いのでプレーンの最終候補。
    /// ブラウザを名乗るUser-AgentはTLS指紋と食い違うため
    /// Cloudflareに403で弾かれやすく、素の名乗りが通りやすい
    /// （BitChordの実測でも同じ）。ただしデータセンターIP等
    /// IP側で弾かれる場合はどちらでも403になる
    func geniusLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "genius",
                                query: query)
        let headers = [
            AppNetwork.userAgentHeader: "YTLite",
            "Accept": "text/html,application/xhtml+xml,"
                + "application/xml;q=0.9,application/json,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
        ]
        guard let searchURL = Self.lyricsURL(
            "https://genius.com/api/search/multi", [
                ("per_page", "5"),
                ("q", "\(query.title) \(query.artist)"),
            ]),
              let json = await Self.lyricsJSON(
                  searchURL, headers: headers),
              let sections = ((json["response"]
                  as? [String: Any])?["sections"]
                  as? [[String: Any]])
        else { return nil }
        var pageURL: URL?
        for section in sections {
            guard section["type"] as? String == "song",
                  let hits = section["hits"] as? [[String: Any]]
            else { continue }
            for hit in hits {
                guard let result = hit["result"]
                        as? [String: Any],
                      Self.lyricsNameMatches(
                          candidateTitle:
                              result["title"] as? String ?? "",
                          candidateArtist:
                              ((result["primary_artist"]
                                  as? [String: Any])?["name"]
                                  as? String) ?? "",
                          query: query),
                      let link = result["url"] as? String,
                      let url = URL(string: link),
                      url.scheme == "https",
                      url.host?.lowercased() == "genius.com"
                else { continue }
                pageURL = url
                break
            }
            if pageURL != nil { break }
        }
        guard let pageURL,
              let data = await Self.lyricsHTTP(
                  pageURL, headers: headers, timeout: 10),
              let html = String(data: data, encoding: .utf8)
        else { return nil }
        let chunks = html.components(
            separatedBy: "data-lyrics-container=\"true\">")
        guard chunks.count > 1 else { return nil }
        var parts: [String] = []
        for chunk in chunks.dropFirst() {
            // コンテナの閉じタグまでを本文とみなす
            let body = chunk.components(separatedBy: "</div>")
                .first ?? chunk
            let text = Self.stripHTMLTags(body)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
        }
        let joined = parts.joined(separator: "\n")
        guard joined.components(separatedBy: "\n").count >= 4
        else { return nil }
        return Self.plainLyricsResult(joined,
                                      footer: L("歌詞: Genius"))
    }

    /// ミラー複数を並行に問い合わせ、最初に取れた結果を
    /// 返す。直列だと先頭ミラーのタイムアウト（8〜10秒）を
    /// 待ってから次へ進むため、遅いミラー1件で全体が
    /// 引きずられていた。確定後は残りを取り消す
    /// （lyricsHTTP側のキャンセル確認で次の候補取得も出ない）
    static func firstMirrorResult(
        _ mirrors: [() async -> MusicLyrics?]
    ) async -> MusicLyrics? {
        guard !mirrors.isEmpty, !Task.isCancelled else {
            return nil
        }
        let (stream, continuation) = AsyncStream<
            MusicLyrics?>.makeStream()
        let tasks = mirrors.map { mirror in
            Task { continuation.yield(await mirror()) }
        }
        return await withTaskCancellationHandler {
            var finished = 0
            for await result in stream {
                finished += 1
                if let result {
                    for task in tasks { task.cancel() }
                    continuation.finish()
                    return result
                }
                if finished == mirrors.count { break }
            }
            return nil
        } onCancel: {
            for task in tasks { task.cancel() }
            continuation.finish()
        }
    }

    // MARK: - 段階内並行取得

    /// 同じ段階の提供元を並行に問い合わせ、優先順位順で
    /// 最初の同期歌詞を返す。同期歌詞が届き、それより上位の
    /// 提供元が全て終わった時点で採用が確定するので、下位の
    /// 取得は取り消して待たない（上位が同期ならそちらが
    /// 勝ち、プレーン・失敗なら届いた同期が勝つため）。
    /// プレーンしか無ければ最初のプレーンを候補として返す
    /// （後の段階で同期が見つかればそちらを優先する）。
    /// failedは完了して取得できなかった提供元の添字（手動
    /// 選択シートで押せなくするために使う）。確定後に
    /// 取り消した下位は試し切っていないので含めない
    func raceLyrics(
        _ providers: [() async -> MusicLyrics?]
    ) async -> (synced: MusicLyrics?, plain: MusicLyrics?,
                failed: [Int]) {
        guard !providers.isEmpty, !Task.isCancelled else {
            return (nil, nil, [])
        }
        // withTaskGroupはcancelAll後も全子タスクの終了を
        // 待つため、キャンセルに反応しにくい提供元
        // （共有取得待ち等）が1つあると確定後も離脱
        // できない。非構造化タスク＋AsyncStreamで受け、
        // 確定時点で下位を取り消して待たずに返す。
        // 取り消した下位が後から完了しても結果は捨てられ、
        // lyricsHTTP側のキャンセル確認で次のリクエストも
        // 出ない。呼び出し元キャンセル時も同様に全て
        // 取り消して即座に離脱する（未完了分はfailedに
        // 含めない。試し切っていないため）
        let (stream, continuation) = AsyncStream<
            (Int, MusicLyrics?)>.makeStream()
        let tasks = providers.enumerated().map { index, provider in
            Task {
                continuation.yield((index, await provider()))
            }
        }
        func cancelRemaining() {
            for task in tasks { task.cancel() }
            continuation.finish()
        }
        return await withTaskCancellationHandler {
            var finished: Set<Int> = []
            var results: [Int: MusicLyrics] = [:]
            var failed: [Int] = []
            for await (index, result) in stream {
                finished.insert(index)
                if let result {
                    results[index] = result
                } else {
                    failed.append(index)
                }
                // 届いた同期歌詞のうち最上位で、それより
                // 上位が全て終わっていれば採用が確定する
                let winner = results
                    .filter { !$0.value.lines.isEmpty }
                    .map { $0.key }.min()
                if let winner,
                   (0..<winner).allSatisfy({
                       finished.contains($0)
                   }) {
                    cancelRemaining()
                    let plain = (0..<winner)
                        .compactMap { results[$0] }
                        .first { $0.lines.isEmpty }
                    LyricsDiagLog.note(
                        "race確定[失敗添字=\(failed.sorted())"
                            + " 同期=有 プレーン="
                            + (plain == nil ? "無" : "有") + "]")
                    return (results[winner], plain,
                            failed.sorted())
                }
                if finished.count == providers.count { break }
            }
            // 全件終了、または呼び出し元キャンセルで
            // streamが閉じた場合
            let plain = results.keys.sorted()
                .compactMap { results[$0] }
                .first { $0.lines.isEmpty }
            LyricsDiagLog.note(
                (Task.isCancelled ? "race中断" : "race終了")
                    + "[失敗添字=\(failed.sorted())"
                    + " 同期=無 プレーン="
                    + (plain == nil ? "無" : "有") + "]")
            return (nil, plain, failed.sorted())
        } onCancel: {
            cancelRemaining()
        }
    }
}
