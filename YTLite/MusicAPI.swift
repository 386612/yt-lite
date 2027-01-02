import Foundation

struct MusicShelf: Identifiable {
    var id: String { title }
    var title: String
    var items: [MusicItem]
}

/// WEB_REMIX文脈のInnerTube（music.youtube.com）。
/// 一般読み取り（ホーム／検索／候補／詳細／公式歌詞）は
/// 常にゲスト取得。TV用OAuthトークンはWEB_REMIX文脈と
/// 組み合わせると400になるため付けない（いいねした曲は
/// Cookie優先・TVフォールバック、書き込みはInnerTubeData
/// 側でCookie優先・TVフォールバック）。
struct MusicAPI {
    /// 診断用のエラー表記。localizedDescriptionは
    /// サーバー側文言を含み得るため、種別とコードだけ出す
    static func diagError(_ error: Error) -> String {
        if let apiError = error as? InnerTubeData.APIError {
            switch apiError {
            case .network:
                return "network"
            case .http(let code, _):
                return "http-\(code)"
            case .badResponse:
                return "bad-response"
            case .loginRequired:
                return "login-required"
            }
        }
        if let urlError = error as? URLError {
            return "urlError-\(urlError.code.rawValue)"
        }
        let nsError = error as NSError
        return "\(nsError.domain):\(nsError.code)"
    }

    func homeShelves() async throws -> [MusicShelf] {
        let json = try await post("browse", body: ["browseId": "FEmusic_home"])
        var shelves: [MusicShelf] = []
        // 棚を処理したら配下は外側走査で歩き直さない
        ITParse.walkPruning(json) { dict in
            // カルーセル棚と通常棚（個人向けホームで混在し得る）
            let carousel = dict["musicCarouselShelfRenderer"]
                as? [String: Any]
            let plain = dict["musicShelfRenderer"]
                as? [String: Any]
            guard let shelf = carousel ?? plain else {
                return false
            }
            let header = ((shelf["header"] as? [String: Any])?[
                "musicCarouselShelfBasicHeaderRenderer"]
                as? [String: Any])
            let title = Self.text(header?["title"])
                ?? Self.text(shelf["title"]) ?? ""
            var items: [MusicItem] = []
            var seen = Set<String>()
            Self.walk(shelf["contents"]) { inner in
                // 棚の中身はカード形式とリスト形式（クイック
                // ピック等）の両方がある
                let item = Self.twoRowItem(inner)
                    ?? Self.listItem(inner)
                if let item, !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
            if !title.isEmpty, !items.isEmpty {
                shelves.append(MusicShelf(title: title, items: items))
            }
            return true
        }
        return shelves
    }

    /// 検索カテゴリ。paramsは公式YouTube Musicの
    /// フィルタチップと同じ値
    enum SearchFilter: String, CaseIterable {
        case all, songs, videos, albums, artists, playlists
        var params: String? {
            switch self {
            case .all: return nil
            case .songs:
                return "EgWKAQIIAWoMEA4QChADEAQQCRAF"
            case .videos:
                return "EgWKAQIQAWoMEA4QChADEAQQCRAF"
            case .albums:
                return "EgWKAQIYAWoMEA4QChADEAQQCRAF"
            case .artists:
                return "EgWKAQIgAWoMEA4QChADEAQQCRAF"
            case .playlists:
                return "EgWKAQIoAWoMEA4QChADEAQQCRAF"
            }
        }
    }

    func search(_ query: String,
                filter: SearchFilter = .all)
        async throws -> [MusicItem] {
        var body: [String: Any] = ["query": query]
        if let params = filter.params {
            body["params"] = params
        }
        let json = try await post("search", body: body)
        var items: [MusicItem] = []
        var seen = Set<String>()
        Self.walk(json) { dict in
            // 検索では動画項目も拾う（playlistItemData側の
            // videoId）。プレイリスト詳細等では従来通り除外
            if let item = Self.listItem(
                dict, includeVideoItems: true),
               !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        // 曲（videoIDあり）を先に、アルバム／プレイリストを後ろに
        return items.sorted {
            ($0.videoID == nil ? 1 : 0) < ($1.videoID == nil ? 1 : 0)
        }
    }

    /// 検索候補。music/get_search_suggestions（WEB_REMIX、
    /// ゲスト取得可をVM実測2026-12-17）からテキスト候補と
    /// 曲／アーティスト項目を取る。失敗時は両方空
    func suggestions(_ query: String)
        async -> (terms: [String], items: [MusicItem]) {
        guard let json = try? await post(
            "music/get_search_suggestions", body: ["input": query])
        else { return ([], []) }
        var terms: [String] = []
        var items: [MusicItem] = []
        var seenTerms = Set<String>()
        var seenItems = Set<String>()
        Self.walk(json["contents"]) { dict in
            if let renderer = dict["searchSuggestionRenderer"]
                as? [String: Any] {
                let endpoint = (renderer["navigationEndpoint"]
                    as? [String: Any])?["searchEndpoint"]
                    as? [String: Any]
                if let term = endpoint?["query"] as? String,
                   !term.isEmpty, !seenTerms.contains(term) {
                    seenTerms.insert(term)
                    terms.append(term)
                }
            }
            if let item = Self.listItem(dict),
               !seenItems.contains(item.id) {
                seenItems.insert(item.id)
                items.append(item)
            }
        }
        return (terms, items)
    }

    /// 歌詞取得。提供元と取得順・有効/無効は設定
    /// （設定→歌詞）に従う（既定は動画ID一致→単語同期→
    /// 行同期→YouTube字幕→公式→Genius）。上から4件ずつ
    /// 並行に問い合わせ、同期歌詞があればその中で最上位の
    /// ものを採用する。プレーンしか無い提供元（公式・
    /// Genius）は同期が全滅した時だけ問い合わせる（公式は
    /// next→browseの2通信が要るため、同期が取れる曲で
    /// 無駄に呼ばない。プレーン同士は設定順で最上位を
    /// 採用）。
    /// unavailableは試して取得できなかった提供元（手動選択
    /// シートで押せなくする）。成功して下位を試していない
    /// 提供元は含めない
    func lyrics(track: VideoItem, duration: Double,
                captionTracks: [InnerTube.CaptionTrackInfo] = [])
        async -> (lyrics: MusicLyrics?,
                  unavailable: Set<LyricsProvider>) {
        let enabled = Settings.enabledLyricsProviders
        guard !enabled.isEmpty else { return (nil, []) }
        // プレーン提供元は末尾へ回す（同期優先は従来通りで、
        // 結果は変わらず無駄な通信だけ減る）
        let providers = enabled.filter {
            $0 != .official && $0 != .genius
        } + enabled.filter {
            $0 == .official || $0 == .genius
        }
        let candidates = Self.titleArtistCandidates(track: track)
        guard let primary = candidates.first else {
            // 曲名・アーティストが引けない時は、検索不要な
            // 字幕と公式だけを設定順に試す。検索が要る提供元は
            // この曲では取得できないためunavailableに入れる
            var unavailable = Set(providers.filter {
                $0 != .youtubeCaptions && $0 != .official
            })
            for provider in providers
            where provider == .youtubeCaptions
                || provider == .official {
                if Task.isCancelled { return (nil, unavailable) }
                if let hit = await lyricsResult(
                    provider: provider, query: nil, track: track,
                    duration: duration,
                    captionTracks: captionTracks) {
                    return (hit, unavailable)
                }
                unavailable.insert(provider)
            }
            return (nil, unavailable)
        }
        let query = LyricsQuery(title: primary.0,
                                artist: primary.1,
                                duration: duration,
                                videoID: track.id)
        var plainCandidate: MusicLyrics?
        var unavailable: Set<LyricsProvider> = []
        var index = 0
        while index < providers.count {
            if Task.isCancelled { break }
            let batch = Array(providers[index..<min(index + 4,
                                                     providers.count)])
            index += batch.count
            let outcome = await raceLyrics(batch.map { provider in
                { await self.lyricsResult(
                    provider: provider, query: query, track: track,
                    duration: duration,
                    captionTracks: captionTracks) }
            })
            unavailable.formUnion(
                outcome.failed.map { batch[$0] })
            if plainCandidate == nil {
                plainCandidate = outcome.plain
            }
            if let hit = outcome.synced {
                return (hit, unavailable)
            }
        }
        return (plainCandidate, unavailable)
    }

    /// 提供元を1件だけ指定して取得する（再生画面上部の
    /// 提供元名を押して手動で変えた時）。設定でOFFの
    /// 提供元でも、手動指定なら取得する
    func lyrics(provider: LyricsProvider, track: VideoItem,
                duration: Double,
                captionTracks: [InnerTube.CaptionTrackInfo] = [])
        async -> MusicLyrics? {
        let query = Self.titleArtistCandidates(track: track).first
            .map { LyricsQuery(title: $0.0, artist: $0.1,
                               duration: duration,
                               videoID: track.id) }
        return await lyricsResult(
            provider: provider, query: query, track: track,
            duration: duration, captionTracks: captionTracks)
    }

    /// 提供元1件分の取得。query が nil の時は検索が要る
    /// 提供元は取得しない。取得できた場合は提供元名を
    /// 付けて返す（再生画面上部に表示するため）
    private func lyricsResult(
        provider: LyricsProvider, query: LyricsQuery?,
        track: VideoItem, duration: Double,
        captionTracks: [InnerTube.CaptionTrackInfo]
    ) async -> MusicLyrics? {
        var result = await lyricsResultInner(
            provider: provider, query: query, track: track,
            duration: duration, captionTracks: captionTracks)
        result?.providerName = provider.shortName
        result?.provider = provider
        return result
    }

    private func lyricsResultInner(
        provider: LyricsProvider, query: LyricsQuery?,
        track: VideoItem, duration: Double,
        captionTracks: [InnerTube.CaptionTrackInfo]
    ) async -> MusicLyrics? {
        switch provider {
        case .youtubeCaptions:
            guard !captionTracks.isEmpty else { return nil }
            return await captionLyrics(tracks: captionTracks)
        case .official:
            return await officialLyrics(videoID: track.id)
        case .lrclib:
            guard query != nil else { return nil }
            return await syncedLyrics(track: track,
                                      duration: duration)
        case .unison:
            guard let query else { return nil }
            return await unisonLyrics(query)
        case .simpMusic:
            guard let query else { return nil }
            return await simpMusicLyrics(query)
        case .lrcHub:
            guard let query else { return nil }
            return await lrcHubLyrics(query)
        case .lrcRed:
            guard let query else { return nil }
            return await lrcRedLyrics(query)
        case .biniLyrics:
            guard let query else { return nil }
            return await biniLyrics(query)
        case .betterLyrics:
            guard let query else { return nil }
            return await betterLyrics(query)
        case .lyricsPlus:
            guard let query else { return nil }
            return await lyricsPlusLyrics(query)
        case .paxSenix:
            guard let query else { return nil }
            return await paxSenixLyrics(query)
        case .musixmatch:
            guard let query else { return nil }
            return await musixmatchLyrics(query)
        case .kuGou:
            guard let query else { return nil }
            return await kuGouLyrics(query)
        case .megalobiz:
            guard let query else { return nil }
            return await megalobizLyrics(query)
        case .genius:
            guard let query else { return nil }
            return await geniusLyrics(query)
        }
    }

    /// LRCLIB（lrclib.net）の同期歌詞。曲名＋アーティスト名で
    /// 検索し、長さが近い候補のsyncedLyrics（LRC形式）を採用。
    /// 同期が無い候補しか無ければプレーン歌詞を返す
    /// （呼び出し側で公式を優先する）
    private func syncedLyrics(track: VideoItem,
                              duration: Double) async -> MusicLyrics? {
        let candidates = Self.titleArtistCandidates(track: track)
        var plain: MusicLyrics?
        for (title, artist) in candidates {
            guard let results = await lrclibSearch(title: title,
                                                   artist: artist)
            else { continue }
            let ranked = results.sorted { a, b in
                Self.lrclibScore(a, title: title, artist: artist,
                                 duration: duration)
                    > Self.lrclibScore(b, title: title, artist: artist,
                                       duration: duration)
            }
            for result in ranked {
                // 曲名・アーティストが合わない候補は同名の別曲
                // として除く（検索はあいまいで、同名曲の歌詞を
                // 掴むと同期が激しくずれる）
                guard Self.lrclibMatches(result, title: title,
                                         artist: artist)
                else { continue }
                // 長さが数秒以上違う候補は別バージョン（MVの
                // イントロ付き等）として除く。以前は15秒まで
                // 許していたため、ずれた版を掴んでいた
                if duration > 0,
                   let length = result["duration"] as? Double,
                   abs(length - duration) > 4 {
                    continue
                }
                if result["instrumental"] as? Bool == true {
                    continue
                }
                if let synced = result["syncedLyrics"] as? String,
                   !synced.isEmpty {
                    let lines = Self.parseLRC(synced)
                    if lines.count >= 3 {
                        return MusicLyrics(
                            text: lines.map(\.text)
                                .joined(separator: "\n"),
                            footer: L("同期歌詞: LRCLIB"),
                            lines: lines)
                    }
                }
                if plain == nil,
                   let text = result["plainLyrics"] as? String,
                   !text.isEmpty {
                    plain = MusicLyrics(text: text,
                                        footer: L("歌詞: LRCLIB"))
                }
            }
            if plain != nil { break }
        }
        return plain
    }

    private func lrclibSearch(title: String,
                              artist: String) async -> [[String: Any]]? {
        // raceで確定して取り消された後は検索を出さない
        guard !Task.isCancelled else { return nil }
        var components = URLComponents(
            string: "https://lrclib.net/api/search")
        var query = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            query.append(URLQueryItem(name: "artist_name",
                                      value: artist))
        }
        components?.queryItems = query
        guard let url = components?.url else { return nil }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 12
        request.setValue("YTLite/0.4.0 (https://github.com/386612/yt-lite)",
                         forHTTPHeaderField: AppNetwork.userAgentHeader)
        do {
            let (data, response) = try await AppNetwork.data(
                for: request, maxBytes: 4 * 1024 * 1024)
            guard let http = response as? HTTPURLResponse else {
                Diag.record(Diag.lyrics,
                    "LRCLIB 応答不正")
                return nil
            }
            guard http.statusCode == 200 else {
                Diag.record(Diag.lyrics,
                    "LRCLIB HTTP \(http.statusCode)")
                return nil
            }
            guard let json = (try? JSONSerialization
                    .jsonObject(with: data))
                    as? [[String: Any]] else {
                Diag.record(Diag.lyrics,
                    "LRCLIB 解析失敗 bytes=\(data.count)")
                return nil
            }
            return json
        } catch {
            let nsError = error as NSError
            if nsError.code != NSURLErrorCancelled {
                Diag.record(Diag.lyrics,
                    "LRCLIB 通信失敗 \(nsError.domain)"
                        + " \(nsError.code)")
            }
            return nil
        }
    }

    /// 候補の採点。同期歌詞あり・曲名/アーティスト一致・
    /// 長さの近さを優先する
    private static func lrclibScore(_ result: [String: Any],
                                    title: String, artist: String,
                                    duration: Double) -> Double {
        var score = 0.0
        if let synced = result["syncedLyrics"] as? String,
           !synced.isEmpty {
            score += 100
        }
        let name = normalize(result["trackName"] as? String ?? "")
        if name == normalize(title) { score += 30 }
        else if name.contains(normalize(title))
                    || normalize(title).contains(name) { score += 10 }
        let resultArtist = normalize(result["artistName"] as? String ?? "")
        if !artist.isEmpty {
            if resultArtist == normalize(artist) { score += 30 }
            else if resultArtist.contains(normalize(artist))
                        || normalize(artist).contains(resultArtist) {
                score += 10
            }
        }
        if duration > 0, let length = result["duration"] as? Double {
            let diff = abs(length - duration)
            // 長さの近さを最優先する（数秒の差でも別版の疑い）
            score += max(0, 60 - diff * 10)
            if diff > 4 { score -= 60 }
        }
        if result["instrumental"] as? Bool == true { score -= 200 }
        return score
    }

    /// LRCLIB候補が探している曲そのものか。曲名が一致し、
    /// アーティストが分かる場合はそちらも一致するものだけ通す。
    /// featuring表記等の揺れは包含で許す
    private static func lrclibMatches(_ result: [String: Any],
                                      title: String,
                                      artist: String) -> Bool {
        func matches(_ a: String, _ b: String) -> Bool {
            let x = normalize(a)
            let y = normalize(b)
            guard !x.isEmpty, !y.isEmpty else { return false }
            if x == y { return true }
            // 短すぎる包含は誤判定するので長さの下限を置く
            let shorter = min(x.count, y.count)
            return shorter >= 3 && (x.contains(y) || y.contains(x))
        }
        guard matches(result["trackName"] as? String ?? "", title)
        else { return false }
        if artist.isEmpty { return true }
        let resultArtist = result["artistName"] as? String ?? ""
        if matches(resultArtist, artist) { return true }
        // 「A、B」「A & B」等の複数アーティスト表記は
        // どれか1つ合えば通す
        let parts = artist.components(
            separatedBy: CharacterSet(charactersIn: "、,&／/"))
        return parts.contains {
            matches(resultArtist,
                    $0.trimmingCharacters(in: .whitespaces))
        }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "ぁ-んァ-ヶ一-龠々ー"))
                .inverted)
            .joined()
    }

    /// 曲名・アーティスト名の候補を作る。タイトルは
    /// 「アーティスト - 曲名」形式や括弧付き注記を落とし、
    /// チャンネル名（subtitle）は「•」以降と「- Topic」を落とす
    private static func titleArtistCandidates(
        track: VideoItem) -> [(String, String)] {
        // subtitleは「曲 • アーティスト」「アーティスト •
        // アルバム • 2018年」「アーティスト • 521万回視聴 •
        // 4:44」等の形式。先頭をそのままアーティストにすると
        // 「曲」をアーティストとして検索し、結果ゼロ→曲名だけ
        // 検索で同名の別曲を掴んで同期が激しくずれていた。
        // 種別ラベル・再生回数・年・長さの要素を落として
        // 最初に残ったものをアーティストとする
        let typeLabels: Set<String> = [
            "曲", "動画", "アルバム", "シングル", "ep",
            "プレイリスト", "アーティスト", "ポッドキャスト",
            "song", "video", "album", "single", "playlist",
            "artist", "podcast",
        ]
        var artist = ""
        for component in track.channelTitle
            .components(separatedBy: "•") {
            let part = component
                .trimmingCharacters(in: .whitespaces)
            if part.isEmpty { continue }
            if typeLabels.contains(part.lowercased()) { continue }
            if part.contains("回視聴") || part.contains("再生回数")
                || part.contains("月間視聴者数") { continue }
            // 年（2018年）と長さ（4:44）はアーティストではない
            let digits = part.filter { $0.isNumber }
            if part.hasSuffix("年"), digits.count == 4 { continue }
            if part.contains(":"),
               part.allSatisfy({ $0.isNumber || $0 == ":" }) {
                continue
            }
            artist = part
            break
        }
        if artist.hasSuffix("- Topic") {
            artist = String(artist.dropLast(8))
                .trimmingCharacters(in: .whitespaces)
        }
        let title = cleanTitle(track.title)
        var candidates: [(String, String)] = []
        // 「アーティスト - 曲名」形式
        for separator in [" - ", " – ", " — "] {
            if let range = title.range(of: separator) {
                let head = String(title[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let tail = String(title[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if !head.isEmpty, !tail.isEmpty {
                    candidates.append((tail, head))
                    candidates.append((head, tail))
                }
                break
            }
        }
        candidates.append((title, artist))
        // アーティストが分かる時は曲名だけの検索をしない。
        // 同名の別曲の歌詞を掴む原因になるためで、見つから
        // なければ公式歌詞へフォールバックする方がまし
        // 重複を除く
        var seen = Set<String>()
        return candidates.filter {
            seen.insert($0.0 + "\u{1}" + $0.1).inserted
        }
    }

    private static func cleanTitle(_ title: String) -> String {
        var result = title
        // 括弧内の注記（Official Video等）を落とす
        for (open, close) in [("(", ")"), ("[", "]"),
                              ("【", "】"), ("（", "）")] {
            while let start = result.range(of: open),
                  let end = result.range(
                    of: close,
                    range: start.upperBound..<result.endIndex) {
                let inner = result[start.upperBound..<end.lowerBound]
                    .lowercased()
                let keywords = ["official", "video", "audio", "mv",
                                "lyric", "歌詞", "字幕", "hd", "4k",
                                "full", "ver.", "version", "remaster",
                                "visualizer", "topic"]
                if keywords.contains(where: { inner.contains($0) }) {
                    result.removeSubrange(start.lowerBound..<end.upperBound)
                } else {
                    break
                }
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// LRC形式（[mm:ss.xx] 本文）をパースする。
    /// 1行に複数タイムスタンプがある形式にも対応
    static func parseLRC(_ text: String) -> [SyncedLyricLine] {
        var entries: [(Double, String, [SyncedLyricWord])] = []
        // [offset:+500]（ミリ秒、正で歌詞を早める）の全体ずらし
        var offset = 0.0
        for rawLine in text.components(separatedBy: "\n") {
            var rest = Substring(rawLine)
            var times: [Double] = []
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if tag.hasPrefix("offset:"),
                   let ms = Double(tag.dropFirst(7)
                       .trimmingCharacters(in: .whitespaces)),
                   ms.isFinite, abs(ms) < 86_400_000 {
                    offset = ms / 1000
                    rest = rest[rest.index(after: close)...]
                    continue
                }
                let parts = tag.split(separator: ":")
                guard parts.count == 2,
                      let minutes = Double(parts[0]),
                      let seconds = Double(parts[1]),
                      minutes.isFinite, seconds.isFinite,
                      minutes >= 0, seconds >= 0,
                      minutes * 60 + seconds < 86_400
                else { break }
                times.append(minutes * 60 + seconds)
                rest = rest[rest.index(after: close)...]
            }
            guard !times.isEmpty else { continue }
            // [00:00.00][id:$00000] のようなメタタグを落とす
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]"),
                  rest[rest.index(after: rest.startIndex)..<close]
                      .contains(":") {
                rest = rest[rest.index(after: close)...]
            }
            // 拡張LRCの単語時刻タグ<mm:ss.xx>を単語時刻として拾う
            var body = ""
            var words: [SyncedLyricWord] = []
            var remaining = String(rest)
            var pendingTime: Double? = times.first
            while let open = remaining.firstIndex(of: "<"),
                  let close = remaining.firstIndex(of: ">"),
                  open < close {
                let chunk = String(remaining[..<open])
                if let pendingTime, !chunk.isEmpty {
                    words.append(SyncedLyricWord(
                        time: pendingTime, end: pendingTime,
                        text: chunk))
                }
                body += chunk
                let tag = remaining[
                    remaining.index(after: open)..<close]
                let parts = tag.split(separator: ":")
                if parts.count == 2,
                   let minutes = Double(parts[0]),
                   let seconds = Double(parts[1]),
                   minutes.isFinite, seconds.isFinite,
                   minutes >= 0, seconds >= 0,
                   minutes * 60 + seconds < 86_400 {
                    pendingTime = minutes * 60 + seconds
                }
                remaining = String(
                    remaining[remaining.index(after: close)...])
            }
            if let pendingTime, !remaining.isEmpty {
                words.append(SyncedLyricWord(
                    time: pendingTime, end: pendingTime,
                    text: remaining))
            }
            body += remaining
            body = body.trimmingCharacters(in: .whitespaces)
            // SimpMusic等の "v1:" 接頭辞を落とす
            if body.count > 2, body.hasPrefix("v"),
               body[body.index(body.startIndex, offsetBy: 1)]
                   .isNumber,
               body[body.index(body.startIndex, offsetBy: 2)]
                   == ":" {
                body = String(body.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
            }
            // 単語側の "v1:" 接頭辞も落とす
            // （ハイライト行だけ復活するため）
            if let first = words.first {
                let text = first.text
                    .trimmingCharacters(in: .whitespaces)
                if text.count >= 3, text.hasPrefix("v"),
                   text[text.index(text.startIndex,
                                   offsetBy: 1)].isNumber,
                   text[text.index(text.startIndex,
                                   offsetBy: 2)] == ":" {
                    let stripped = String(text.dropFirst(3))
                        .trimmingCharacters(in: .whitespaces)
                    if stripped.isEmpty {
                        words.removeFirst()
                    } else {
                        words[0].text = stripped
                    }
                }
            }
            for index in words.indices {
                words[index].end = index + 1 < words.count
                    ? words[index + 1].time
                    : words[index].time + 0.4
            }
            for time in times {
                entries.append((time, body, words))
            }
        }
        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { index, entry in
            SyncedLyricLine(
                id: index,
                time: max(entry.0 - offset, 0),
                text: entry.1,
                words: entry.2.map {
                    SyncedLyricWord(
                        time: max($0.time - offset, 0),
                        end: max($0.end - offset, 0),
                        text: $0.text)
                })
        }
    }

    /// 公式歌詞。next応答の歌詞タブ（browseIdがMPLYt…）を
    /// browseするとmusicDescriptionShelfRendererに本文と
    /// 提供元（Musixmatch等）が入る（ゲスト取得可、2026-12-17
    /// VM実測）。同期歌詞ではなくプレーンテキストのみ。
    /// 歌詞が無い曲はnil
    private func officialLyrics(videoID: String) async -> MusicLyrics? {

        guard let next = try? await post(
            "next", body: ["videoId": videoID, "isAudioOnly": true])
        else { return nil }
        var browseID: String?
        ITParse.walkUntil(next) { dict in
            if let id = dict["browseId"] as? String,
               id.hasPrefix("MPLYt") {
                browseID = id
            }
            return browseID != nil
        }
        guard let browseID, !Task.isCancelled,
              let json = try? await post(
                "browse", body: ["browseId": browseID])
        else { return nil }
        var result: MusicLyrics?
        ITParse.walkUntil(json) { dict in
            guard let shelf = dict["musicDescriptionShelfRenderer"]
                      as? [String: Any],
                  let body = Self.text(shelf["description"])
            else { return false }
            result = MusicLyrics(text: body,
                                 footer: Self.text(shelf["footer"]))
            return true
        }
        return result
    }

    /// Music詳細（プレイリスト／アルバム）応答
    /// キャッシュの世代。continuationページのキーは
    /// トークンのみで対象を特定できないため、無効化
    /// 時は世代を進めて全ページを孤児化する
    private static let detailCacheLock = NSLock()
    private static var detailCacheGeneration = 0

    private static var currentDetailCacheGeneration: Int {
        detailCacheLock.lock()
        defer { detailCacheLock.unlock() }
        return detailCacheGeneration
    }

    /// Music詳細キャッシュを無効化する（プレイリスト
    /// 編集・いいね変更後など）。次回tracks()で
    /// 取り直す
    static func invalidateDetailCache() {
        detailCacheLock.lock()
        detailCacheGeneration += 1
        detailCacheLock.unlock()
        ResponseCache.shared.invalidate {
            $0.hasPrefix("music|")
        }
    }

    /// 保存シート用にWEB_REMIX（Music側）でも
    /// get_add_to_playlistを取る。WEB側応答には曲用
    /// プレイリストが入らないため。cookieログイン時のみ。
    /// 取れなければ空配列（呼び出し側の中身照合に任せる）
    func savePlaylistOptions(videoID: String)
        async -> [SavePlaylistOption] {
        guard CookieAuth.isLoggedIn,
              let json = try? await post(
                  "playlist/get_add_to_playlist",
                  body: ["videoIds": [videoID],
                         "excludeWatchLater": false],
                  cookie: true)
        else { return [] }
        var options: [SavePlaylistOption] = []
        var seenIDs = Set<String>()
        ITParse.walkPruning(json) { dict in
            guard let renderer = ITParse.dict(
                dict["playlistAddToOptionRenderer"]),
                  let playlistID = ITParse.string(
                    renderer["playlistId"]),
                  !playlistID.isEmpty,
                  seenIDs.insert(playlistID).inserted
            else { return false }
            let containsText = ITParse.string(
                renderer["containsSelectedVideos"])
            let contains = containsText == "ALL"
                || containsText == "SOME"
                || containsText == "true"
                || (renderer["isSelected"] as? Bool) == true
            options.append(SavePlaylistOption(
                playlist: PlaylistItem(
                    id: playlistID,
                    title: ITParse.text(renderer["title"])
                        ?? "",
                    videoCountText: ITParse.text(
                        renderer["subtitle"]),
                    thumbnailURL: ITParse.imageURL(
                        renderer["thumbnailRenderer"],
                        maxWidth: 320)),
                contains: contains))
            return true
        }
        return options
    }

    func tracks(browseID: String,
                forceRefresh: Bool = false) async -> [MusicItem] {
        let isLiked = browseID == MusicCacheStore.likedBrowseID
        // いいねした曲はTVHTML5＋OAuth取得へ統一
        // 未ログイン
        // では出ない。一般詳細はWEB_REMIXゲスト固定で、
        // 非公開プレイリストが空に見える可能性がある
        if isLiked {
            let items = await tvLikedFetch().items
            Settings.musicTracksDebug =
                "route=TV liked=true items=\(items.count)"
            return items
        }
        let json: [String: Any]
        do {
            json = try await post(
                "browse", body: ["browseId": browseID],
                cached: true, forceRefresh: forceRefresh)
        } catch {
            if Task.isCancelled
                || error is CancellationError { return [] }
            // 初回取得失敗も毎回記録し、古い成功が今回の
            // 結果に見えないようにする（IDは含めない）
            Settings.musicTracksDebug =
                "route=WEB_REMIX stage=first-fetch"
                + " liked=false auth=false"
                + " error=\(Self.diagError(error))"
            return []
        }
        // 初回ページ分だけだと長いプレイリストが途中で
        // 切れるため、continuationを辿って全件取る
        let followed = await followTrackContinuation(
            firstJSON: json,
            extractPage: { Self.trackPage(in: $0) }
        ) { token in
            try? await self.post(
                "browse", body: ["continuation": token],
                cached: true, forceRefresh: forceRefresh)
        }
        // キャンセル時は部分取得を全件のように返さない
        if Task.isCancelled { return [] }
        Settings.musicTracksDebug =
            "route=WEB_REMIX pages=\(followed.pages)"
            + " items=\(followed.items.count)"
            + " exhausted=\(followed.exhausted)"
            + " liked=false auth=false"
        if !followed.items.isEmpty
            || !CookieAuth.isLoggedIn {
            return followed.items
        }
        // 非公開・共同作業者・別垢の限定公開等は
        // ゲスト取得で空になるため、Cookie付きで
        // 取り直す
        guard let cookieJSON = try? await post(
            "browse", body: ["browseId": browseID],
            cached: true, forceRefresh: forceRefresh,
            cookie: true) else { return followed.items }
        let cookieFollowed = await followTrackContinuation(
            firstJSON: cookieJSON,
            extractPage: { Self.trackPage(in: $0) }
        ) { token in
            try? await self.post(
                "browse", body: ["continuation": token],
                cached: true, forceRefresh: forceRefresh,
                cookie: true)
        }
        if Task.isCancelled { return [] }
        Settings.musicTracksDebug =
            "route=WEB_REMIX+Cookie"
            + " pages=\(cookieFollowed.pages)"
            + " items=\(cookieFollowed.items.count)"
            + " exhausted=\(cookieFollowed.exhausted)"
        return cookieFollowed.items
    }

    /// デバイスコードログイン時の「いいねした曲」取得。
    /// TVHTML5＋Bearerでプレイリスト形式（VLLM）を先に叩き、
    /// 本体リスト（playlistVideoListRenderer）の中だけを
    /// 拾う。応答全体を走査すると、おすすめ等の別棚や
    /// 別棚のcontinuation先まで混ざるため、抽出も続き
    /// トークンも本体コンテナ内に限定する。VLLMで本体が
    /// 特定できない場合だけMusic用browseId
    /// （FEmusic_liked_videos）へ落とし、そちらも本体棚
    /// だけを見る。失敗は無言で空にし、結果だけ診断
    /// （設定→診断）に残す
    /// いいねした曲の詳細取得。completeは全件取得できた
    /// と確定できる場合だけtrue（continuationを最後まで
    /// 辿れた、または本体リストが空で本当に0件）。
    /// ハート記録の置き換え同期はcomplete時だけ行う
    func likedTracks() async
        -> (items: [MusicItem], complete: Bool) {
        let result = await tvLikedFetch()
        Settings.musicTracksDebug =
            "route=TV liked=true items=\(result.items.count)"
            + " complete=\(result.complete)"
        return result
    }

    /// Cookie時のいいねした曲。WEB_REMIX＋Cookieで
    /// FEmusic_liked_videosを取る（TV用IDはWEBで400）
    private func cookieLikedFetch(maxPages: Int)
        async -> (items: [MusicItem], complete: Bool) {
        // デバイスコード時と同じVLLM（いいねした曲
        // プレイリストLM）をWEB＋Cookieで取る。
        // FEmusic_liked_videosは中身がずれるため
        // 空の時のフォールバックに回す
        let api = InnerTubeData()
        var items: [MusicItem] = []
        var seen = Set<String>()
        var continuation: String?
        var pages = 0
        do {
            while pages < maxPages {
                let page = try await api.playlist(
                    id: "LM", continuation: continuation)
                pages += 1
                for video in page.videos
                where seen.insert(video.id).inserted {
                    items.append(MusicItem(
                        id: video.id, title: video.title,
                        subtitle: video.channelTitle,
                        thumbnailURL: video.thumbnailURL,
                        videoID: video.id, browseID: nil,
                        durationText: video.durationText,
                        playlistSetVideoID:
                            video.playlistSetVideoID))
                }
                continuation = page.continuation
                if continuation == nil { break }
            }
            if !items.isEmpty {
                Settings.musicLikedDebug =
                    "route=WEB+Cookie LM items=\(items.count)"
                return (items, continuation == nil)
            }
        } catch {
            if error is CancellationError {
                return (items, false)
            }
        }
        do {
            let json = try await post(
                "browse",
                body: ["browseId":
                    MusicCacheStore.likedBrowseID],
                cookie: true)
            let followed = await followTrackContinuation(
                firstJSON: json, maxPages: maxPages,
                extractPage: { Self.trackPage(in: $0) }
            ) { token in
                try? await self.post(
                    "browse",
                    body: ["continuation": token],
                    cookie: true)
            }
            Settings.musicLikedDebug =
                "route=WEB_REMIX+Cookie items="
                + "\(followed.items.count)"
            // LMが空だった時のフォールバックは中身が
            // ずれる上、認証が通っていない応答でも
            // おすすめ等の棚が返り得る。表示・再生には
            // 使うが、全件取得（complete）とは断定せず
            // ハート記録の置き換え同期には使わせない
            return (followed.items, false)
        } catch {
            Settings.musicLikedDebug =
                "route=WEB_REMIX+Cookie error="
                + Self.diagError(error)
            return ([], false)
        }
    }

    /// いいね全件取得の入口。complete=trueはハート記録・
    /// 所属記録を置き換える破壊的同期の合図なので、
    /// ここで最後に検証する:
    /// - 取得中にアカウントが切り替わっていたら結果ごと
    ///   捨てる（前アカウントの曲・空で今のアカウントの
    ///   記録を置き換えない）
    /// - 空でcompleteの場合は、認証が通っている証拠が
    ///   別途取れた時だけ認める。認証失効時の空応答
    ///   （空の本体コンテナ等）を「本当に0件」と誤判定
    ///   してハート記録を空で置き換えないため。
    ///   myPlaylistsの空判定（guideのWL／LLで認証証拠を
    ///   確認し、証拠の無い空はnil）と同じ考え方
    private func tvLikedFetch(maxPages: Int = 100) async
        -> (items: [MusicItem], complete: Bool) {
        let scope = Auth.loginScope
        let result = await tvLikedFetchUnchecked(
            maxPages: maxPages)
        guard Auth.loginScope == scope else {
            Settings.musicLikedDebug +=
                "\nemptyComplete=discarded"
                + " reason=account-changed"
            return ([], false)
        }
        guard result.complete, result.items.isEmpty else {
            return result
        }
        guard await Self.likedEmptyAuthProven(scope: scope)
        else {
            Settings.musicLikedDebug +=
                "\nemptyComplete=unproven"
                + " (auth evidence missing)"
            return ([], false)
        }
        return result
    }

    /// 空のいいねが本当に0件と言える認証証拠。
    /// myPlaylistsがnilでないこと自体は証拠にしない:
    /// Cookieのみで認証が通っていない場合、リンク追加分
    /// だけが返るため。サーバー由来のプレイリストが
    /// 1件でもあるか、空一覧が返った場合（証拠の無い空は
    /// myPlaylistsがnilを返す）だけ証拠とする。
    /// リンク追加分しか無いアカウントでは証拠不足として
    /// completeを認めない（置き換え同期が止まるだけで、
    /// 記録が消えることはない）
    private static func likedEmptyAuthProven(
        scope: String) async -> Bool {
        guard let playlists = await InnerTubeData()
            .myPlaylists() else { return false }
        guard Auth.loginScope == scope else { return false }
        if playlists.isEmpty { return true }
        let linkedIDs = LinkedPlaylists.ids
        return playlists.contains {
            !linkedIDs.contains($0.id)
        }
    }

    private func tvLikedFetchUnchecked(maxPages: Int = 100)
        async -> (items: [MusicItem], complete: Bool) {
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            // 対象外（未ログイン）も毎回
            // 記録し、前回のTV結果が残らないようにする
            Settings.musicLikedDebug =
                "route=TV skipped reason=no-oauth"
                + " oauth=false"
            return ([], false)
        }
        if CookieAuth.isLoggedIn {
            let cookieResult = await cookieLikedFetch(
                maxPages: maxPages)
            if !cookieResult.items.isEmpty {
                return cookieResult
            }
            if !OAuth.isLoggedIn {
                return cookieResult
            }
        }
        var lines: [String] = []
        for browseID in ["VLLM", MusicCacheStore.likedBrowseID] {
            do {
                let json = try await InnerTubeData()
                    .tvBrowse(browseID: browseID)
                let firstPage = Self.tvLikedPage(in: json)
                if !firstPage.items.isEmpty {
                    // 詳細・シャッフル・ショートカット再生が
                    // 初回ページ分だけにならないよう続きも取る。
                    // 続きトークンも本体コンテナ内のものだけ
                    // 使い、別棚の続きを辿らない
                    let followed = await followTrackContinuation(
                        firstJSON: json, maxPages: maxPages,
                        firstPage: (firstPage.items,
                                    firstPage.continuation),
                        extractPage: {
                            // 続きは特定済み本体のトークン
                            // 経由なので、棚の見出しが無くても
                            // 本体の続きとして受ける
                            let page = Self.tvLikedPage(
                                in: $0,
                                requireLikedEvidence: false)
                            return (page.items,
                                    page.continuation)
                        }
                    ) { token in
                        try? await InnerTubeData().tvBrowse(
                            browseID: browseID,
                            continuation: token)
                    }
                    lines.append(
                        "\(browseID): items=\(followed.items.count)"
                        + " first=\(firstPage.items.count)"
                        + " scope=\(firstPage.scope)"
                        + " pages=\(followed.pages)"
                        + " exhausted=\(followed.exhausted)")
                    Settings.musicLikedDebug =
                        lines.joined(separator: "\n")
                    return (followed.items, followed.exhausted)
                }
                // renderer集計（全走査）は0件の
                // 切り分け時だけ行う
                let renderers = ITParse.rendererCounts(in: json)
                    .prefix(5)
                    .map { "\($0.key):\($0.value)" }
                    .joined(separator: ",")
                lines.append(
                    "\(browseID): items=0"
                    + " scope=\(firstPage.scope)"
                    + " contents=\(firstPage.contentsCount)"
                    + " renderers=[\(renderers)]")
                if firstPage.found,
                   firstPage.contentsCount == 0 {
                    // 本体リスト自体が空なら本当に0件。
                    // 別経路のおすすめ等で埋めない
                    Settings.musicLikedDebug =
                        lines.joined(separator: "\n")
                    return ([], true)
                }
            } catch {
                if Task.isCancelled
                    || error is CancellationError {
                    return ([], false)
                }
                lines.append(
                    "\(browseID): error="
                    + "\(Self.diagError(error))")
            }
        }
        Settings.musicLikedDebug = lines.joined(separator: "\n")
        return ([], false)
    }

    /// TV文脈「いいねした曲」1ページ分の抽出結果。
    /// foundは本体コンテナを特定できたか、contentsCountは
    /// その直下要素数（0件と抽出失敗の区別に使う）
    private struct TVLikedPage {
        var items: [MusicItem] = []
        var continuation: String?
        var scope = "none"
        var contentsCount = 0
        var found = false
    }

    /// TV文脈応答から「いいねした曲」本体だけを拾う。
    /// 応答全体の動画走査はしない（おすすめ等の別棚が
    /// 混ざるため）。本体は次の順で特定する:
    /// ①playlistVideoListRenderer／同Continuation
    /// ②continuation応答のappend先／continuationContents
    /// ③musicPlaylistShelfRenderer
    /// ④TV棚（shelfRenderer）のうち、見出し・遷移先で
    /// いいね棚と特定できるもの
    /// ⑤Music形式の棚のうち、見出し・遷移先でいいね棚と
    /// 特定できるもの
    /// ④⑤は証拠が無い棚を採用しない（おすすめ等の別棚を
    /// いいねとして所属記録へ混入させないため）。ただし
    /// continuation応答は、特定済み本体のトークンを辿った
    /// 続きなので証拠なしでも受ける
    /// （requireLikedEvidence=false）
    /// TV形式の曲はtileRendererで返るため、Music形式
    /// だけに絞ると全部消える。本体コンテナ直下のtileは
    /// 動画として拾う
    private static func tvLikedPage(
        in json: [String: Any],
        requireLikedEvidence: Bool = true) -> TVLikedPage {
        for key in ["playlistVideoListRenderer",
                    "playlistVideoListContinuation"] {
            if let container = findRenderer(key, in: json) {
                let contents =
                    container["contents"] as? [Any] ?? []
                return TVLikedPage(
                    items: tvScopedTrackItems(contents),
                    continuation: tvScopedContinuation(
                        container: container,
                        contents: contents),
                    scope: key,
                    contentsCount: contents.count,
                    found: true)
            }
        }
        if let action = findRenderer(
            "appendContinuationItemsAction", in: json),
           let contents =
               action["continuationItems"] as? [Any] {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: action, contents: contents),
                scope: "appendContinuationItemsAction",
                contentsCount: contents.count,
                found: true)
        }
        if let continuationContents = findRenderer(
            "continuationContents", in: json) {
            let preferred = [
                "playlistVideoListContinuation",
                "sectionListContinuation",
                "musicPlaylistShelfContinuation",
                "shelfContinuation",
            ]
            let keys = preferred.filter {
                continuationContents[$0] != nil
            } + continuationContents.keys.sorted().filter {
                !preferred.contains($0)
            }
            for key in keys {
                guard let container =
                        continuationContents[key]
                            as? [String: Any],
                      let contents =
                        (container["contents"] as? [Any])
                            ?? (container["items"] as? [Any])
                else { continue }
                return TVLikedPage(
                    items: tvScopedTrackItems(contents),
                    continuation: tvScopedContinuation(
                        container: container,
                        contents: contents),
                    scope: key,
                    contentsCount: contents.count,
                    found: true)
            }
        }
        if let shelf = findRenderer(
            "musicPlaylistShelfRenderer", in: json),
           let contents = shelf["contents"] as? [Any] {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: shelf, contents: contents),
                scope: "musicPlaylistShelfRenderer",
                contentsCount: contents.count,
                found: true)
        }
        if let shelfPage = tvShelfLikedPage(
            in: json,
            requireLikedEvidence: requireLikedEvidence) {
            return shelfPage
        }
        if let contents = likedMainShelfContents(
            in: json,
            requireLikedEvidence: requireLikedEvidence) {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: [:], contents: contents),
                scope: "musicShelf",
                contentsCount: contents.count,
                found: true)
        }
        return TVLikedPage()
    }

    /// 本体コンテナ直下の要素だけから曲を拾う。要素が
    /// ラッパー形式でも、その要素内の先頭1件だけを取る
    /// （棚ごと入った要素から別棚分まで広げない）
    private static func tvScopedTrackItems(
        _ contents: [Any]) -> [MusicItem] {
        var items: [MusicItem] = []
        var seen = Set<String>()
        for element in contents {
            guard let dict = element as? [String: Any]
            else { continue }
            var item = listItem(dict) ?? twoRowItem(dict)
            if item?.videoID == nil {
                item = nil
            }
            if item == nil,
               let video = ITParse.videos(in: dict).first {
                item = MusicItem(
                    id: video.id, title: video.title,
                    subtitle: video.channelTitle,
                    thumbnailURL: video.thumbnailURL,
                    videoID: video.id, browseID: nil,
                    durationText: video.durationText,
                    playlistSetVideoID:
                        video.playlistSetVideoID)
            }
            if item == nil {
                item = tvTileItem(in: dict)
            }
            guard let item, item.videoID != nil,
                  seen.insert(item.id).inserted
            else { continue }
            items.append(item)
        }
        return items
    }

    /// tileRendererから曲を拾う受け皿。contentIdが動画ID
    /// 形式でない応答でも、タイトル等のwatchEndpointから
    /// 動画IDを取る（本体直下のtileだけが対象）
    private static func tvTileItem(
        in dict: [String: Any]) -> MusicItem? {
        guard let tile = findRenderer(
            "tileRenderer", in: dict) else { return nil }
        let contentType =
            tile["contentType"] as? String ?? ""
        guard contentType.isEmpty
                || contentType.contains("VIDEO")
        else { return nil }
        var videoID = tile["contentId"] as? String
        if videoID?.count != 11 {
            videoID = nil
            walk(tile) { inner in
                guard videoID == nil,
                      let watch = inner["watchEndpoint"]
                          as? [String: Any],
                      let id = watch["videoId"] as? String,
                      id.count == 11 else { return }
                videoID = id
            }
        }
        guard let videoID else { return nil }
        var metadata: [String: Any]?
        if let outer = tile["metadata"] as? [String: Any] {
            metadata = outer["tileMetadataRenderer"]
                as? [String: Any]
        }
        let title = text(metadata?["title"])
            ?? text(tile["title"]) ?? ""
        guard !title.isEmpty else { return nil }
        var subtitle = ""
        if let lines = metadata?["lines"] as? [Any],
           let first = lines.first as? [String: Any],
           let line = first["lineRenderer"]
               as? [String: Any],
           let lineItems = line["items"] as? [Any] {
            for lineItem in lineItems {
                guard let itemDict =
                        lineItem as? [String: Any],
                      let renderer =
                        itemDict["lineItemRenderer"]
                            as? [String: Any],
                      let value = text(renderer["text"])
                else { continue }
                subtitle = value
                break
            }
        }
        var header: [String: Any] = [:]
        if let outer = tile["header"] as? [String: Any] {
            header = outer["tileHeaderRenderer"]
                as? [String: Any] ?? outer
        }
        var duration: String?
        walk(header) { inner in
            guard duration == nil,
                  let overlay =
                    inner["thumbnailOverlayTimeStatusRenderer"]
                        as? [String: Any]
            else { return }
            duration = text(overlay["text"])
        }
        return MusicItem(
            id: videoID, title: title, subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: header),
            videoID: videoID, browseID: nil,
            durationText: duration,
            playlistSetVideoID: setVideoID(in: tile))
    }

    /// 本体コンテナ／その直下要素にあるcontinuation
    /// トークンだけを拾う。応答全体から最後／最初の
    /// トークンを拾うと別棚の続きを辿ってしまう
    private static func tvScopedContinuation(
        container: [String: Any],
        contents: [Any]) -> String? {
        func token(in dict: [String: Any]) -> String? {
            if let item = dict["continuationItemRenderer"]
                    as? [String: Any],
               let endpoint = item["continuationEndpoint"]
                    as? [String: Any],
               let command = endpoint["continuationCommand"]
                    as? [String: Any],
               let token = command["token"] as? String,
               !token.isEmpty {
                return token
            }
            for key in ["nextContinuationData",
                        "reloadContinuationData"] {
                if let data = dict[key] as? [String: Any],
                   let token = data["continuation"]
                       as? String,
                   !token.isEmpty {
                    return token
                }
            }
            if let command = dict["continuationCommand"]
                    as? [String: Any],
               let token = command["token"] as? String,
               !token.isEmpty {
                return token
            }
            return nil
        }
        if let continuations =
                container["continuations"] as? [Any] {
            for entry in continuations {
                if let dict = entry as? [String: Any],
                   let token = token(in: dict) {
                    return token
                }
            }
        }
        if let token = token(in: container) {
            return token
        }
        for element in contents {
            if let dict = element as? [String: Any],
               let token = token(in: dict) {
                return token
            }
        }
        return nil
    }

    /// TV棚（sectionList内のshelfRenderer）から、いいね
    /// した曲の本体棚だけを選ぶ。見出し・遷移先でいいね
    /// 棚と特定できる棚だけを採用し、証拠が無い棚は
    /// 曲が取れても使わない（おすすめ等の別棚の混入防止）。
    /// continuation応答（requireLikedEvidence=false）は
    /// 特定済み本体の続きなので証拠なしでも受ける
    private static func tvShelfLikedPage(
        in json: [String: Any],
        requireLikedEvidence: Bool = true) -> TVLikedPage? {
        guard let sections = sectionListContents(in: json)
        else { return nil }
        var best: (score: Int, page: TVLikedPage)?
        for section in sections {
            guard let sectionDict =
                    section as? [String: Any],
                  let shelf = sectionDict["shelfRenderer"]
                      as? [String: Any]
            else { continue }
            let content =
                shelf["content"] as? [String: Any] ?? [:]
            var list: [String: Any]?
            var contents: [Any]?
            for key in ["verticalListRenderer",
                        "gridRenderer",
                        "horizontalListRenderer",
                        "listRenderer"] {
                guard let candidate =
                        content[key] as? [String: Any],
                      let items =
                        (candidate["items"] as? [Any])
                            ?? (candidate["contents"]
                                as? [Any])
                else { continue }
                list = candidate
                contents = items
                break
            }
            if contents == nil,
               let direct = shelf["contents"] as? [Any] {
                contents = direct
                list = shelf
            }
            guard let contents else { continue }
            let items = tvScopedTrackItems(contents)
            var score = items.isEmpty ? 0 : 10
            let headerText = tvShelfHeaderText(shelf)
                .lowercased()
            if ["いいね", "高評価", "liked"]
                .contains(where: {
                    headerText.contains($0)
                }) {
                score += 100
            }
            if tvShelfEndpointIsLiked(shelf) {
                score += 100
            }
            let page = TVLikedPage(
                items: items,
                continuation: tvScopedContinuation(
                    container: list ?? shelf,
                    contents: contents)
                    ?? tvScopedContinuation(
                        container: shelf, contents: []),
                scope: "shelfRenderer",
                contentsCount: contents.count,
                found: true)
            if let current = best {
                if score > current.score {
                    best = (score, page)
                }
            } else {
                best = (score, page)
            }
        }
        guard let best else { return nil }
        // 見出し・遷移先の証拠（100点以上）が無い棚は
        // 本体と断定しない。曲が取れるだけ（10点）の棚を
        // 採用すると、別棚の曲がいいねとして登録され、
        // 所属記録に残り続ける
        if requireLikedEvidence, best.score < 100 {
            return nil
        }
        return best.page
    }

    private static func tvShelfHeaderText(
        _ shelf: [String: Any]) -> String {
        var parts: [String] = []
        for key in ["headerRenderer", "header", "title"] {
            walk(shelf[key]) { dict in
                if let value = text(dict["title"])
                    ?? text(dict["text"])
                    ?? text(dict["simpleText"]) {
                    parts.append(value)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    private static func tvShelfEndpointIsLiked(
        _ shelf: [String: Any]) -> Bool {
        for key in ["endpoint", "navigationEndpoint",
                    "headerRenderer", "header", "title"] {
            var found = false
            walk(shelf[key]) { dict in
                guard let browse = dict["browseEndpoint"]
                        as? [String: Any],
                      let id = browse["browseId"]
                          as? String,
                      id == "VLLM"
                        || id == MusicCacheStore.likedBrowseID
                else { return }
                found = true
            }
            if found { return true }
        }
        return false
    }

    /// 指定キーのrenderer辞書を、既知の本体経路を優先
    /// して決定的に探す（辞書の走査順に依存しない）
    private static func findRenderer(
        _ key: String, in node: Any?) -> [String: Any]? {
        if let dict = node as? [String: Any] {
            if let found = dict[key] as? [String: Any] {
                return found
            }
            let preferred = [
                "contents", "content", "tvBrowseRenderer",
                "tvSurfaceContentRenderer",
                "twoColumnRenderer", "rightColumn",
                "continuationContents",
                "onResponseReceivedActions",
                "appendContinuationItemsAction",
                "sectionListRenderer", "tabs",
                "tabRenderer", "leftColumn",
            ]
            for childKey in preferred {
                if let found = findRenderer(
                    key, in: dict[childKey]) {
                    return found
                }
            }
            for childKey in dict.keys.sorted()
            where !preferred.contains(childKey) {
                if let found = findRenderer(
                    key, in: dict[childKey]) {
                    return found
                }
            }
        } else if let array = node as? [Any] {
            for element in array {
                if let found = findRenderer(
                    key, in: element) {
                    return found
                }
            }
        }
        return nil
    }

    /// continuationを辿って曲一覧を統合する。初回応答を
    /// 渡し、続きはfetchで取る。上限100ページ、ID重複は
    /// 除去。トークン繰り返し・新規0件・取得失敗で
    /// 打ち切り、取得済み分を返す。exhaustedは続きが
    /// 残っていない場合だけtrue（空判定に使う）。
    /// 1ページ分の項目と続きトークンはextractPageで
    /// まとめて取り、同じページを2回解析しない。
    /// firstPageを渡した場合は初回ページの再解析も省く
    private func followTrackContinuation(
        firstJSON: [String: Any],
        maxPages: Int = 100,
        firstPage: (items: [MusicItem],
                    continuation: String?)? = nil,
        extractPage: ([String: Any])
            -> (items: [MusicItem], continuation: String?),
        fetch: (String) async -> [String: Any]?
    ) async -> (items: [MusicItem], pages: Int,
                exhausted: Bool) {
        var items: [MusicItem] = []
        var seenIDs = Set<String>()
        func merge(_ page: [MusicItem]) -> Int {
            var added = 0
            for item in page
            where seenIDs.insert(item.id).inserted {
                items.append(item)
                added += 1
            }
            return added
        }
        let first = firstPage ?? extractPage(firstJSON)
        _ = merge(first.items)
        var pages = 1
        var token = first.continuation
        var seenTokens = Set<String>()
        while pages < maxPages {
            if Task.isCancelled {
                return (items, pages, false)
            }
            guard let current = token
            else { return (items, pages, true) }
            guard seenTokens.insert(current).inserted else {
                return (items, pages, false)
            }
            guard let next = await fetch(current) else {
                return (items, pages, false)
            }
            pages += 1
            let page = extractPage(next)
            token = page.continuation
            if merge(page.items) == 0 {
                // 新規が無いページで止める（別棚のトークンを
                // 辿った場合や形式不一致での無限取得防止）。
                // 続きが残るかは分からないのでexhausted=false
                return (items, pages, false)
            }
        }
        return (items, pages, token == nil)
    }

    /// 曲一覧1ページ分（項目＋続きトークン）を、本体の
    /// 棚の特定を1回だけ行って取る。本体の棚がある応答
    /// では棚の中のトークンだけを使い、おすすめ等の
    /// 後続棚の続きを辿らない。棚が無い形式では応答
    /// 全体から拾う
    private static func trackPage(
        in json: [String: Any])
        -> (items: [MusicItem], continuation: String?) {
        func token(in node: Any?) -> String? {
            var found: String?
            ITParse.walkUntil(node) { dict in
                if let item = dict["continuationItemRenderer"]
                    as? [String: Any],
                   let endpoint = item["continuationEndpoint"]
                    as? [String: Any],
                   let command = endpoint["continuationCommand"]
                    as? [String: Any],
                   let value = command["token"] as? String {
                    found = value
                }
                return found != nil
            }
            return found
        }
        if let contents = mainShelfContents(in: json) {
            return (shelfItems(contents).filter {
                        $0.videoID != nil
                    },
                    token(in: contents))
        }
        var items: [MusicItem] = []
        var seen = Set<String>()
        walk(json) { dict in
            if let item = listItem(dict),
               item.videoID != nil, !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        return (items,
                token(in: json)
                    ?? ITParse.feedContinuation(in: json))
    }

    /// いいねした曲のMusic形式棚の contents。
    /// musicPlaylistShelfRendererは本体特定済みとして
    /// ③で先に処理されるため、ここに来るのは主に
    /// musicShelfRenderer。見出し・遷移先でいいね棚と
    /// 特定できるものだけを採用し、最初の曲棚を無条件に
    /// 使わない（別棚の混入防止）。continuation応答は
    /// 特定済み本体の続きなので証拠なしでも受ける
    private static func likedMainShelfContents(
        in json: [String: Any],
        requireLikedEvidence: Bool = true) -> [Any]? {
        guard let sections = sectionListContents(in: json)
        else { return nil }
        for section in sections {
            guard let dict = section as? [String: Any],
                  let shelf = dict["musicShelfRenderer"]
                      as? [String: Any],
                  let contents = shelf["contents"] as? [Any]
            else { continue }
            if !requireLikedEvidence
                || shelfIsLiked(shelf) {
                return contents
            }
        }
        return nil
    }

    /// 棚の見出し・遷移先が「いいねした曲」を示すか
    private static func shelfIsLiked(
        _ shelf: [String: Any]) -> Bool {
        let headerText = tvShelfHeaderText(shelf)
            .lowercased()
        if ["いいね", "高評価", "liked"].contains(where: {
            headerText.contains($0)
        }) {
            return true
        }
        return tvShelfEndpointIsLiked(shelf)
    }

    /// 本体の棚（プレイリスト／アルバム／いいねした曲等）
    /// の contents。sectionList の中から探し、プレイリスト
    /// 棚を最優先、無ければ最初の曲棚を使う。おすすめ等の
    /// 後続の棚は対象にしない
    private static func mainShelfContents(
        in json: [String: Any]) -> [Any]? {
        guard let sections = sectionListContents(in: json)
        else { return nil }
        for key in ["musicPlaylistShelfRenderer",
                    "musicShelfRenderer"] {
            for section in sections {
                guard let dict = section as? [String: Any],
                      let shelf = dict[key] as? [String: Any],
                      let contents = shelf["contents"] as? [Any]
                else { continue }
                return contents
            }
        }
        return nil
    }

    /// sectionListRenderer の contents（セクション一覧）を
    /// 探す。辞書の走査順は不定のため、既知のキーを優先
    /// して決定的に辿る
    private static func sectionListContents(
        in node: Any?) -> [Any]? {
        if let dict = node as? [String: Any] {
            if let sectionList = dict["sectionListRenderer"]
                as? [String: Any],
               let contents = sectionList["contents"] as? [Any] {
                return contents
            }
            let preferred = ["contents", "secondaryContents",
                             "tabs", "tabRenderer", "content",
                             "continuationContents"]
            for key in preferred {
                if let found = sectionListContents(in: dict[key]) {
                    return found
                }
            }
            for key in dict.keys.sorted()
            where !preferred.contains(key) {
                if let found = sectionListContents(in: dict[key]) {
                    return found
                }
            }
        } else if let array = node as? [Any] {
            for element in array {
                if let found = sectionListContents(in: element) {
                    return found
                }
            }
        }
        return nil
    }

    /// 棚の contents から項目を取り出す。直下の項目だけを
    /// 対象にし、取れなければ棚の中だけを走査する
    /// （棚の外のおすすめ等は拾わない）
    private static func shelfItems(
        _ contents: [Any]) -> [MusicItem] {
        var items: [MusicItem] = []
        var seen = Set<String>()
        for element in contents {
            guard let dict = element as? [String: Any],
                  let item = listItem(dict) ?? twoRowItem(dict),
                  !seen.contains(item.id) else { continue }
            seen.insert(item.id)
            items.append(item)
        }
        if items.isEmpty {
            walk(contents) { dict in
                let item = listItem(dict) ?? twoRowItem(dict)
                if let item, !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
        }
        return items
    }

    /// ライブラリの「いいねした曲」棚。TVHTML5＋OAuth
    /// 取得へ統一。
    /// 未ログインでは棚は出ない
    struct LibraryShelvesResult {
        let shelves: [MusicShelf]
        /// 全件取得できた場合だけサーバーのいいねID集合。
        /// ハート記録の置き換え同期に使う
        let likedIDs: Set<String>?
        /// 全件取得できた場合だけ順序付きの全曲。
        /// オフライン代替用の所属記録の置き換えに使う
        /// （棚表示は先頭100件だけのため別に渡す）
        let likedItems: [MusicItem]?
    }

    func libraryShelves() async -> LibraryShelvesResult? {
        let result = await tvLikedFetch()
        let liked = result.items
        let syncedIDs = result.complete
            ? Set(liked.compactMap { $0.videoID }) : nil
        let syncedItems = result.complete ? liked : nil
        guard !liked.isEmpty else {
            return LibraryShelvesResult(
                shelves: [], likedIDs: syncedIDs,
                likedItems: syncedItems)
        }
        return LibraryShelvesResult(
            shelves: [MusicShelf(
                title: "いいねした曲",
                items: Array(liked.prefix(100)))],
            likedIDs: syncedIDs,
            likedItems: syncedItems)
    }

    /// Music一般読み取りはWEB_REMIXゲスト固定。
    /// 書き込みと個人向け取得はここでは行わない
    /// （TVHTML5＋OAuth経路を使う）
    private func post(_ endpoint: String,
                      body: [String: Any],
                      cached: Bool = false,
                      forceRefresh: Bool = false,
                      cookie: Bool = false)
        async throws -> [String: Any] {
        guard cached else {
            return try await performPost(endpoint, body: body,
                                         cookie: cookie)
        }
        // プレイリスト詳細は開くたび全ページ取り直さないよう
        // 300秒キャッシュ＋取得中合流（いいねした曲の
        // tvBrowseと同じ方式）。continuationページも
        // トークンを含むbodyでキー化されるので、開き直しは
        // 全ページ通信ゼロになる。曲が取れない応答だけ
        // 15秒にし、空で固定しない
        let bodyData = (try? JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys]))
            ?? Data()
        let key = "music|WEB_REMIX|\(endpoint)"
            + (cookie ? "|cookie" : "")
            + "|gen=\(Self.currentDetailCacheGeneration)|"
            + (String(data: bodyData, encoding: .utf8)
                ?? bodyData.base64EncodedString())
        switch ResponseCache.shared.begin(
            key, forceRefresh: forceRefresh,
            makeTask: { id in
                Task<[String: Any], Error> {
                    do {
                        let json = try await performPost(
                            endpoint, body: body,
                            cookie: cookie)
                        // HTTP 200でもerror形状の応答は
                        // キャッシュしない（次回取り直す）
                        guard json["error"] == nil else {
                            ResponseCache.shared.fail(key, id: id)
                            return json
                        }
                        // 空判定は項目rendererの有無だけ
                        // 早期終了走査で見る（全件解析を
                        // ここでもう1回しない）
                        var hasItems = false
                        ITParse.walkUntil(json) { dict in
                            hasItems = dict[
                                "musicResponsiveListItemRenderer"]
                                != nil
                                || dict[
                                    "musicTwoRowItemRenderer"]
                                    != nil
                            return hasItems
                        }
                        ResponseCache.shared.finish(
                            key, id: id, json: json,
                            ttl: hasItems ? 300 : 15)
                        return json
                    } catch {
                        ResponseCache.shared.fail(key, id: id)
                        throw error
                    }
                }
            }) {
        case .hit(let json):
            return json
        case .join(let id, let task),
             .owner(let id, let task):
            // task.value直接待ちだと呼び出し元のキャンセルで
            // 目覚めず、共有取得が完走するまで待ってしまう。
            // InnerTubeData側と同じ待ち方で離脱する
            // （最後の待ち手なら取得自体も止まる）
            return try await InnerTubeData.awaitShared(
                task, key: key, id: id)
        }
    }

    private func performPost(_ endpoint: String,
                             body: [String: Any],
                             cookie: Bool = false)
        async throws -> [String: Any] {
        // 公式WEB_REMIX／ytmusicapiと同じく公開クライアント
        // キーを付ける
        guard let url = URL(
            string: "https://music.youtube.com/youtubei/v1/"
                + "\(endpoint)?alt=json&key="
                + "AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30")
        else { throw InnerTubeData.APIError.badResponse }
        // クライアント定義（WEB_REMIXの版・UA・Origin／
        // Referer・visitorDataの付け方）はInnerTubeTransport
        // へ集約済みの定義を使う。タイムアウトは従来の
        // 未設定（60秒）から共通既定の15秒へ揃える
        let visitorData = cookie
            ? "" : Settings.guestVisitorData
        var request = InnerTubeTransport.makePost(
            url: url, profile: .webRemix, body: body,
            visitorData: visitorData.isEmpty ? nil : visitorData,
            timeout: 15)
        if cookie {
            _ = CookieAuth.apply(
                to: &request,
                origin: "https://music.youtube.com")
        }
        let response: URLResponse
        let json: [String: Any]?
        do {
            try Task.checkCancellation()
            (_, response, json) = try await InnerTubeTransport
                .sendJSON(request)
        } catch {
            if error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw InnerTubeData.APIError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw InnerTubeData.APIError.http(http.statusCode, nil)
        }
        guard let json else { throw InnerTubeData.APIError.badResponse }
        // 応答のvisitorDataは取得文脈に一致する側だけへ、
        // 空の場合のみ保存する（InnerTubeData側と同じ方針）
        if let visitor = (json["responseContext"]
            as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(visitor)
        }
        return json
    }

    // MARK: パース

    /// 走査・テキスト平文化はITParseへ寄せる
    /// （Music側の重複定義を残さない）。textは
    /// accessibility/contentを含めない従来の
    /// Music側の意味を保つ
    private static func walk(_ node: Any?,
                             _ visit: ([String: Any]) -> Void) {
        ITParse.walk(node, visit)
    }

    private static func text(_ node: Any?) -> String? {
        ITParse.text(node, includeFallbacks: false)
    }

    private static func thumbnailURL(in renderer: [String: Any]) -> URL? {
        var found: URL?
        walk(renderer["thumbnailRenderer"] ?? renderer["thumbnail"]) { dict in
            guard found == nil,
                  let thumbnails = dict["thumbnails"] as? [Any]
            else { return }
            // 表示最大でも全画面アートワーク程度のため、
            // 1080幅以下で最大のものを選ぶ（無ければ
            // 最小のもの）。原寸級を一律に取らない
            var best: (width: Int, url: URL)?
            var smallest: (width: Int, url: URL)?
            for entry in thumbnails {
                guard let d = entry as? [String: Any],
                      let urlString = d["url"] as? String,
                      let url = URL(string: urlString) else { continue }
                let width = d["width"] as? Int ?? 0
                if width <= 1080,
                   width >= (best?.width ?? -1) {
                    best = (width, url)
                }
                if smallest == nil
                    || width < (smallest?.width ?? Int.max) {
                    smallest = (width, url)
                }
            }
            found = (best ?? smallest)?.url
        }
        return found
    }

    /// navigationEndpointからvideoId／browseIdを取り出す
    private static func endpointIDs(
        in renderer: [String: Any],
        includeVideoItems: Bool = false)
        -> (videoID: String?, browseID: String?) {
        var videoID: String?
        var browseID: String?
        if let endpoint = renderer["navigationEndpoint"] as? [String: Any] {
            videoID = (endpoint["watchEndpoint"] as? [String: Any])?[
                "videoId"] as? String
            browseID = (endpoint["browseEndpoint"] as? [String: Any])?[
                "browseId"] as? String
        }
        if videoID == nil {
            // オーバーレイの再生ボタン側に入っている場合
            walk(renderer["overlay"]) { dict in
                if videoID == nil,
                   let endpoint = dict["playNavigationEndpoint"]
                       as? [String: Any] {
                    videoID = (endpoint["watchEndpoint"]
                               as? [String: Any])?["videoId"] as? String
                }
            }
        }
        // 通常動画（曲でない長編等）の項目は
        // navigationEndpoint が無く、videoId は
        // playlistItemData 側にだけ入る（VM実測2026-12-17）。
        // 検索以外では拾わず項目ごと除外する（曲として
        // 取れる項目が1件も無いプレイリストはライブラリで
        // 非表示になる）
        if videoID == nil, includeVideoItems {
            videoID = (renderer["playlistItemData"]
                as? [String: Any])?["videoId"] as? String
        }
        return (videoID, browseID)
    }

    private static func twoRowItem(
        _ dict: [String: Any]) -> MusicItem? {
        guard let renderer = dict["musicTwoRowItemRenderer"]
                as? [String: Any],
              let title = text(renderer["title"]) else { return nil }
        let ids = endpointIDs(in: renderer)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        let subtitle = text(renderer["subtitle"]) ?? ""
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID,
            durationText: durationInSubtitle(subtitle))
    }

    /// subtitle内の「4:44」形式の長さを取り出す
    /// （歌詞候補の長さ照合に使う。取れなければnil）
    private static func durationInSubtitle(
        _ subtitle: String) -> String? {
        for component in subtitle.components(separatedBy: "•") {
            let part = component
                .trimmingCharacters(in: .whitespaces)
            let pieces = part.split(separator: ":")
            if (2...3).contains(pieces.count),
               pieces.allSatisfy({
                   !$0.isEmpty && $0.allSatisfy { $0.isNumber }
               }) {
                return part
            }
        }
        return nil
    }

    /// プレイリスト内の項目ID。playlistItemDataか
    /// メニュー内の削除アクションに入っている場合がある
    private static func setVideoID(
        in renderer: [String: Any]) -> String? {
        if let data = renderer["playlistItemData"]
            as? [String: Any] {
            if let id = data["playlistSetVideoId"] as? String,
               !id.isEmpty {
                return id
            }
            if let id = data["setVideoId"] as? String,
               !id.isEmpty {
                return id
            }
        }
        var found: String?
        walk(renderer["menu"]) { dict in
            if found == nil,
               let id = dict["setVideoId"] as? String,
               !id.isEmpty {
                found = id
            }
        }
        return found
    }

    private static func listItem(
        _ dict: [String: Any],
        includeVideoItems: Bool = false) -> MusicItem? {
        guard let renderer = dict["musicResponsiveListItemRenderer"]
                as? [String: Any] else { return nil }
        // flexColumns: 0=タイトル 1=アーティスト等 2=長さ等
        let columns = (renderer["flexColumns"] as? [Any]) ?? []
        func columnText(_ index: Int) -> String? {
            guard columns.indices.contains(index),
                  let column = (columns[index] as? [String: Any])?[
                    "musicResponsiveListItemFlexColumnRenderer"]
                      as? [String: Any]
            else { return nil }
            return text(column["text"])
        }
        guard let title = columnText(0) else { return nil }
        let ids = endpointIDs(
            in: renderer,
            includeVideoItems: includeVideoItems)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        // 長さはfixedColumns側にあることが多い
        var duration: String?
        if let fixed = renderer["fixedColumns"] as? [Any],
           let first = fixed.first as? [String: Any],
           let column = first[
               "musicResponsiveListItemFixedColumnRenderer"]
               as? [String: Any] {
            duration = text(column["text"])
        }
        let subtitle = columnText(1) ?? ""
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID,
            durationText: duration
                ?? durationInSubtitle(subtitle),
            playlistSetVideoID: setVideoID(in: renderer))
    }
}

/// アートワーク枠の実測用（"bar"／"full"→グローバル座標の枠）
