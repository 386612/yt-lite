import Foundation

/// 歌詞提供元の追加分（BitChordが併用する提供元のうち、
/// キー無しで使えるもの）。取得順と有効/無効は設定
/// （設定→歌詞）で並び替えでき、MusicAPI.lyrics が
/// その順に問い合わせる。並行取得のまとまりの中では
/// 同期歌詞を優先し、同種内では上位の提供元を採用する。
/// どの提供元も失敗・不一致なら次へ落ちるだけで、再生や
/// 他の画面には影響しない。歌詞画面を開いた時だけ取得し、
/// 結果は曲ごとにメモリキャッシュされる（MusicView側）。

/// 歌詞提供元。並び順がそのまま既定の取得順
enum LyricsProvider: String, CaseIterable, Identifiable, Codable {
    case lrclib
    case betterLyrics
    case lyricsPlus
    case simpMusic
    case biniLyrics
    case kuGou
    case official
    case youtubeCaptions
    case musixmatch
    case paxSenix
    case lrcRed
    case unison
    case megalobiz
    case genius

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .unison: return "Unison"
        case .simpMusic: return "SimpMusic"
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
        case .lrcRed, .biniLyrics, .betterLyrics,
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
            for provider in LyricsProvider.allCases
            where seen.insert(provider).inserted {
                order.append(provider)
            }
            return order
        }
        set {
            UserDefaults.standard.set(
                newValue.map(\.rawValue), forKey: lyricsOrderKey)
        }
    }

    /// 無効化された歌詞提供元（取得しない）
    static var disabledLyricsProviders: Set<LyricsProvider> {
        get {
            Set((UserDefaults.standard
                .stringArray(forKey: lyricsDisabledKey) ?? [])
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
            let (data, response) = try await AppNetwork.session
                .data(for: request)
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

    /// 同期行を整えて MusicLyrics にする。行数が少なすぎる
    /// もの（誤取得・断片）は捨てる
    static func syncedLyricsResult(_ rawLines: [SyncedLyricLine],
                                   footer: String) -> MusicLyrics? {
        var seen = Set<String>()
        var lines: [SyncedLyricLine] = []
        for line in rawLines.sorted(by: { $0.time < $1.time }) {
            let text = line.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.time >= 0 else { continue }
            let key = "\(Int(line.time * 10))|\(text)"
            guard seen.insert(key).inserted else { continue }
            lines.append(SyncedLyricLine(id: lines.count,
                                         time: line.time,
                                         text: text,
                                         words: line.words))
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
                               into: inout [String: String]) {
        if let dict = node as? [String: Any] {
            for (key, value) in dict {
                if keys.contains(key), into[key] == nil,
                   let text = value as? String, !text.isEmpty {
                    into[key] = text
                }
                collectStrings(value, keys: keys, into: &into)
            }
        } else if let array = node as? [Any] {
            for value in array {
                collectStrings(value, keys: keys, into: &into)
            }
        }
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let named: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&nbsp;", " "),
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity,
                                                 with: replacement)
        }
        // 数値文字参照 &#123; / &#x1F600;
        if let regex = try? NSRegularExpression(
            pattern: "&#(x[0-9A-Fa-f]+|[0-9]+);") {
            let ns = result as NSString
            var output = ""
            var last = 0
            for match in regex.matches(
                in: result,
                range: NSRange(location: 0, length: ns.length)) {
                output += ns.substring(
                    with: NSRange(location: last,
                                  length: match.range.location - last))
                let code = ns.substring(with: match.range(at: 1))
                let value: UInt32?
                if code.hasPrefix("x") {
                    value = UInt32(code.dropFirst(), radix: 16)
                } else {
                    value = UInt32(code)
                }
                if let value, let scalar = UnicodeScalar(value) {
                    output += String(scalar)
                }
                last = match.range.location + match.range.length
            }
            output += ns.substring(from: last)
            result = output
        }
        return result
    }

    static func stripHTMLTags(_ html: String) -> String {
        var text = html
        for tag in ["<br>", "<br/>", "<br />"] {
            text = text.replacingOccurrences(of: tag, with: "\n")
        }
        if let regex = try? NSRegularExpression(
            pattern: "<[^>]+>") {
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
        guard let regex = try? NSRegularExpression(
            pattern: "<p\\b[^>]*?\\bbegin=[\"']([^\"']+)[\"']"
                + "[^>]*>(.*?)</p>",
            options: [.dotMatchesLineSeparators])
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
            if let spanRegex = try? NSRegularExpression(
                pattern: "<span\\b([^>]*)>(.*?)</span>",
                options: [.dotMatchesLineSeparators]) {
                let bodyNS = rawBody as NSString
                for span in spanRegex.matches(
                    in: rawBody,
                    range: NSRange(location: 0,
                                   length: bodyNS.length)) {
                    let attrs = bodyNS.substring(
                        with: span.range(at: 1))
                    func attr(_ name: String) -> String? {
                        guard let regex = try? NSRegularExpression(
                            pattern: "\\b" + name
                                + "=[\"']([^\"']+)[\"']"),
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
                + query.videoID),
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
                // richSyncはHTMLエスケープされて返ることがある
                if let result = Self.lyricsFromText(
                    Self.decodeHTMLEntities(body),
                    footer: L("同期歌詞: SimpMusic")) {
                    return result
                }
            }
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
                      string: "https://lrc.red/s/\(isrc).ttml"),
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
            guard let link = found[key],
                  let linkURL = URL(string: link),
                  linkURL.scheme == "https",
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
               string: "https://lrc.red/s/\(isrc).ttml"),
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
        for base in ["https://api.betterlyrics.org/getLyrics",
                     "https://lyrics-api.boidu.dev/getLyrics"] {
            guard let url = Self.lyricsURL(base, [
                ("s", query.title),
                ("a", query.artist),
                ("d", query.duration > 0
                    ? String(Int(query.duration.rounded())) : ""),
                ("videoId", query.videoID),
            ]),
                  let json = await Self.lyricsJSON(url)
            else { continue }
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
        }
        return nil
    }

    /// LyricsPlus（ミラー2件）。v2の行＋音節JSONを拾う
    func lyricsPlusLyrics(_ query: LyricsQuery) async -> MusicLyrics? {
        LyricsDiagLog.noteQuery(provider: "lyricsPlus",
                                query: query)
        for base in ["https://lyricsplus.binimum.org",
                     "https://lyricsplus.prjktla.my.id"] {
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
            else { continue }
            if let metadata = json["metadata"] as? [String: Any],
               let gotTitle = metadata["title"] as? String,
               !gotTitle.isEmpty,
               !Self.lyricsNameMatches(
                   candidateTitle: gotTitle,
                   candidateArtist:
                       metadata["artist"] as? String ?? "",
                   query: query) {
                continue
            }
            guard let rows = json["lyrics"] as? [[String: Any]]
            else { continue }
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
        }
        return nil
    }

    /// 行JSONの時刻値。秒／ミリ秒の両表記を吸収する
    static func lyricsTimeValue(_ row: [String: Any],
                                query: LyricsQuery) -> Double? {
        for key in ["time", "startTime", "start", "timestamp",
                    "begin", "start_time", "offset"] {
            guard let value = (row[key] as? NSNumber)?
                    .doubleValue else { continue }
            if value > 1000
                || (query.duration > 0
                    && value > query.duration * 2 + 60) {
                return value / 1000
            }
            return value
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
        guard let tokenURL = Self.lyricsURL(
            "https://apic.musixmatch.com/ws/1.1/token.get",
            [("app_id", "android-player-v1.0"),
             ("guid", UUID().uuidString),
             ("format", "json")]),
              let tokenJSON = await Self.lyricsJSON(
                  tokenURL, headers: headers),
              let token = (((tokenJSON["message"]
                  as? [String: Any])?["body"]
                  as? [String: Any])?["user_token"] as? String),
              !token.isEmpty,
              // プレースホルダ（ゼロ並び・UpgradeOnly）は捨てる
              !token.allSatisfy({ $0 == "0" }),
              !token.contains("UpgradeOnly"),
              let url = Self.lyricsURL(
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
        else { return nil }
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
            return nil
        }
        var found: [String: String] = [:]
        Self.collectStrings(
            macroCalls, keys: ["subtitle_body", "lyrics_body"],
            into: &found)
        // 同期が無い曲はプレーン本文だけ返ることがある
        if let body = found["subtitle_body"] {
            return Self.lyricsFromText(
                body, footer: L("同期歌詞: Musixmatch"))
        }
        guard let body = found["lyrics_body"] else { return nil }
        return Self.lyricsFromText(body,
                                   footer: L("歌詞: Musixmatch"))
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
                    + id, [("format", "lrc")]),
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
        guard let regex = try? NSRegularExpression(
            pattern: "\\[\(tag):([^\\]]+)\\]")
        else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(
            in: text,
            range: NSRange(location: 0, length: ns.length))
        else { return nil }
        return ns.substring(with: match.range(at: 1))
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
        guard let track = ranked.first else { return nil }
        let cues = await InnerTube.captionCues(track: track)
        if cues.isEmpty {
            LyricsDiagLog.note("captions:cue0件")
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
        return Self.syncedLyricsResult(lines, footer: footer)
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
                      let url = URL(string: link)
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
        await withTaskGroup(
            of: (Int, MusicLyrics?).self
        ) { group -> (synced: MusicLyrics?,
                      plain: MusicLyrics?, failed: [Int]) in
            for (index, provider) in providers.enumerated() {
                group.addTask { (index, await provider()) }
            }
            var finished: Set<Int> = []
            var results: [Int: MusicLyrics] = [:]
            var failed: [Int] = []
            for await (index, result) in group {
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
                    group.cancelAll()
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
            }
            let plain = results.keys.sorted()
                .compactMap { results[$0] }
                .first { $0.lines.isEmpty }
            LyricsDiagLog.note(
                "race終了[失敗添字=\(failed.sorted())"
                    + " 同期=無 プレーン="
                    + (plain == nil ? "無" : "有") + "]")
            return (nil, plain, failed.sorted())
        }
    }
}
