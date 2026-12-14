import Foundation

/// 再生用ストリームURLの取得（InnerTube player エンドポイント）。
/// データ取得（InnerTubeData）と同じく全部非公式。
/// IOSクライアント文脈だと HLS マニフェストが返ることが多く、
/// AVPlayer でそのまま再生できる。取れない場合は ANDROID 文脈の
/// プログレッシブ形式（itag 18/22、URLが平文のもの）にフォールバックする。
enum InnerTube {

    enum ResolveError: LocalizedError {
        case notPlayable(String)
        case noStream
        case network(String)

        var errorDescription: String? {
            switch self {
            case .notPlayable(let reason):
                return "再生できません: \(reason)"
            case .noStream:
                return "再生可能なストリームが見つかりませんでした。"
            case .network(let message):
                return "通信エラー: \(message)"
            }
        }
    }

    static func resolveStreamURL(videoID: String) async throws -> URL {
        let urls = try await resolveStreamURLs(videoID: videoID)
        guard let first = urls.first else { throw ResolveError.noStream }
        return first.url
    }

    /// 再生候補を優先順に全部返す（プレーヤー側で失敗したら次を試す）。
    /// IOS（HLS）→ ANDROID_VR（bot判定に強い）→ ANDROID の順。
    /// クライアント版が古くなると 400 FAILED_PRECONDITION で全滅するので、
    /// 版数は定期的に上げること（2026-12-14 実測で IOS 20.10.4 / ANDROID 20.10.38 が通った）。
    struct StreamCandidate {
        let url: URL
        let userAgent: String
    }

    /// ストリーム候補と再生メタ情報（画質・字幕・プレミア）をまとめて返す。
    /// 以前は候補解決と playbackInfo が VISIONOS player を別々に取得しており、
    /// 動画を開くたび同じ応答（VM実測 約0.5秒・wire 18KB/展開123KB）を
    /// 2回取っていた。1回の応答から両方抜く。
    struct PlaybackResolution {
        var candidates: [StreamCandidate] = []
        var info: PlaybackInfo? = nil
        var error: Error? = nil
    }

    static func resolvePlayback(videoID: String) async -> PlaybackResolution {
        var resolution = PlaybackResolution()
        // VISIONOS が第一候補: PO Token 無しで GVS が配信する（Flow/yt-dlp 方式、2026-12-14 実測）。
        // ANDROID_VR は GVS PO Token 必須化で取得時に弾かれるようになった。
        // VISIONOS単独を最速経路にする（両方待つと遅い方に引きずられる。
        // 失敗時のみ他クライアントへフォールバック）
        var visionError: Error? = nil
        do {
            let json = try await fetchPlayerJSON(videoID: videoID,
                                                 client: .visionOS,
                                                 useAuth: false)
            resolution.info = parsePlaybackInfo(json)
            let url = try streamURL(from: json)
            resolution.candidates = [
                StreamCandidate(url: url, userAgent: Client.visionOS.userAgent)
            ]
            return resolution
        } catch {
            visionError = error
        }
        do {
            resolution.candidates = try await fallbackCandidates(videoID: videoID)
        } catch {
            // VISIONOS側に具体的な理由（bot判定等）があればそちらを出す。
            // フォールバック側の汎用エラーで上書きすると原因が見えなくなる
            if let visionError,
               case ResolveError.notPlayable = visionError {
                resolution.error = visionError
            } else {
                resolution.error = error
            }
        }
        return resolution
    }

    static func resolveStreamURLs(videoID: String) async throws -> [StreamCandidate] {
        let resolution = await resolvePlayback(videoID: videoID)
        if resolution.candidates.isEmpty {
            throw resolution.error ?? ResolveError.noStream
        }
        return resolution.candidates
    }

    private static func fallbackCandidates(videoID: String) async throws -> [StreamCandidate] {
        // 認証（TV発行OAuthトークン）をIOS/ANDROID文脈に付けると
        // 400/401のエラーJSONが返り、streamingDataが無く
        // 「ストリームが見つかりませんでした」に化ける（2026-12-14実測で
        // 不正Bearer→401 error JSONを確認）。まず全クライアントを
        // ゲストで試し、認証付きは最後の手段にする。
        let guestClients: [Client] = [.ios, .androidVR, .android]
        var byClient: [Int: StreamCandidate] = [:]
        var lastError: Error = ResolveError.noStream
        await withTaskGroup(of: (Int, Result<StreamCandidate, Error>).self) { group in
            for (index, client) in guestClients.enumerated() {
                group.addTask {
                    do {
                        let url = try await fetchPlayer(
                            videoID: videoID, client: client, useAuth: false)
                        return (index, .success(
                            StreamCandidate(url: url, userAgent: client.userAgent)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            for await (index, result) in group {
                switch result {
                case .success(let candidate): byClient[index] = candidate
                case .failure(let error): lastError = error
                }
            }
        }
        var candidates: [StreamCandidate] = []
        for index in guestClients.indices {
            if let candidate = byClient[index],
               !candidates.contains(where: { $0.url == candidate.url }) {
                candidates.append(candidate)
            }
        }
        if candidates.isEmpty {
            // ゲスト全滅時のみ認証付き（年齢制限等で効く場合がある）
            for client in [Client.ios, .androidVR] {
                do {
                    let url = try await fetchPlayer(videoID: videoID, client: client,
                                                    useAuth: true)
                    if !candidates.contains(where: { $0.url == url }) {
                        candidates.append(StreamCandidate(url: url,
                                                          userAgent: client.userAgent))
                    }
                    if candidates.count >= 2 { break }
                } catch {
                    lastError = error
                }
            }
        }
        if candidates.isEmpty { throw lastError }
        return candidates
    }

    /// ダウンロード用プログレッシブ形式（音声+映像一体、平文URL）
    static func progressiveCandidate(videoID: String,
                                     preferHigh: Bool = true) async -> StreamCandidate? {
        for (client, useAuth) in [(Client.ios, false), (.androidVR, false),
                                  (.android, false), (.ios, true)] {
            guard let json = try? await fetchPlayerJSON(
                videoID: videoID, client: client, useAuth: useAuth),
                  let streaming = json["streamingData"] as? [String: Any],
                  let formats = streaming["formats"] as? [[String: Any]]
            else { continue }
            // itag 22=720p / 18=360p。設定のダウンロード画質で優先順を変える
            for preferred in (preferHigh ? [22, 18] : [18, 22]) {
                for format in formats where (format["itag"] as? Int) == preferred {
                    if let urlText = format["url"] as? String,
                       let url = URL(string: urlText) {
                        return StreamCandidate(url: url, userAgent: client.userAgent)
                    }
                }
            }
        }
        return nil
    }

    // MARK: - クライアント定義

    private enum Client {
        case visionOS
        case ios
        case android
        case androidVR

        var clientName: String {
            switch self {
            case .visionOS: return "VISIONOS"
            case .ios: return "IOS"
            case .android: return "ANDROID"
            case .androidVR: return "ANDROID_VR"
            }
        }
        var clientVersion: String {
            switch self {
            case .visionOS: return "1.02"
            case .ios: return "21.03.1"
            case .android: return "20.10.38"
            case .androidVR: return "1.65.10"
            }
        }
        var clientNameHeader: String {
            switch self {
            case .visionOS: return "101"
            case .ios: return "5"
            case .android: return "3"
            case .androidVR: return "28"
            }
        }
        var userAgent: String {
            switch self {
            case .visionOS:
                return "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
            case .ios:
                return "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"
            case .android:
                return "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
            case .androidVR:
                return "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
            }
        }
        var contextClient: [String: Any] {
            var client: [String: Any] = [
                "clientName": clientName,
                "clientVersion": clientVersion,
                "hl": "ja",
                "gl": "JP",
            ]
            switch self {
            case .visionOS:
                client["osName"] = "visionOS"
                client["osVersion"] = "26.5.23O471"
                client["deviceMake"] = "Apple"
                client["deviceModel"] = "RealityDevice17,1"
            case .ios:
                client["deviceModel"] = "iPhone16,2"
                client["osName"] = "iOS"
                client["osVersion"] = "18.2.22C152"
            case .android:
                client["osName"] = "Android"
                client["osVersion"] = "14"
                client["androidSdkVersion"] = 34
            case .androidVR:
                client["osName"] = "Android"
                client["osVersion"] = "12L"
                client["androidSdkVersion"] = 32
                client["deviceMake"] = "Oculus"
                client["deviceModel"] = "Quest 3"
            }
            return client
        }
    }

    // MARK: - player 取得

    private static func fetchPlayer(videoID: String, client: Client, useAuth: Bool) async throws -> URL {
        let json = try await fetchPlayerJSON(videoID: videoID, client: client, useAuth: useAuth)
        return try streamURL(from: json)
    }

    private static func fetchPlayerJSON(videoID: String, client: Client, useAuth: Bool) async throws -> [String: Any] {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else {
            throw ResolveError.noStream
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientNameHeader, forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        // ログイン時は年齢制限・bot判定対策として認証も渡す（未ログインなら無効）
        if useAuth {
            await Auth.applyAsync(to: &request)
        }
        // visitorData があると bot 判定（ログインして確認してください）を避けやすい
        let visitorData = Settings.visitorData
        if !visitorData.isEmpty {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }

        var contextClient = client.contextClient
        if !visitorData.isEmpty {
            contextClient["visitorData"] = visitorData
        }
        let body: [String: Any] = [
            "context": ["client": contextClient],
            "videoId": videoID,
            "playbackContext": [
                "contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]
            ],
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ResolveError.network(error.localizedDescription)
        }

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            // エラーJSON（error.message）をそのまま理由にする。
            // 以前はステータスを見ず、streamingData不在で
            // 「ストリームが見つかりませんでした」に化けていた
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? "HTTP \(http.statusCode)"
            throw ResolveError.network(message)
        }
        guard let json else {
            throw ResolveError.noStream
        }
        return json
    }

    private static func streamURL(from json: [String: Any]) throws -> URL {
        if let status = json["playabilityStatus"] as? [String: Any],
           let state = status["status"] as? String, state != "OK" {
            let reason = (status["reason"] as? String)
                ?? (status["messages"] as? [String])?.first
                ?? state
            throw ResolveError.notPlayable(reason)
        }

        guard let streaming = json["streamingData"] as? [String: Any] else {
            throw ResolveError.noStream
        }

        // HLS（ライブ・通常動画とも IOS 文脈で返ることが多い）
        if let hls = streaming["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hls) {
            return hlsURL
        }

        // プログレッシブ形式（音声+映像一体）。signatureCipher のものは使えない。
        if let formats = streaming["formats"] as? [[String: Any]] {
            // itag 22 (720p) を優先、次に 18 (360p)
            for preferred in [22, 18] {
                for format in formats where (format["itag"] as? Int) == preferred {
                    if let urlText = format["url"] as? String,
                       let streamURL = URL(string: urlText) {
                        return streamURL
                    }
                }
            }
            // それ以外の平文URL形式
            for format in formats {
                if let urlText = format["url"] as? String,
                   let streamURL = URL(string: urlText) {
                    return streamURL
                }
            }
        }

        throw ResolveError.noStream
    }

    // MARK: - 再生メタ情報（画質・字幕・プレミア）

    struct QualityOption: Identifiable, Hashable {
        var height: Int
        var bitrate: Int
        var id: Int { height }
        var label: String { "\(height)p" }
    }

    struct CaptionTrackInfo: Identifiable, Hashable {
        var languageCode: String
        var name: String
        var baseURL: URL
        var isAutoGenerated: Bool
        var id: String { languageCode + (isAutoGenerated ? ".asr" : "") }
        var label: String { isAutoGenerated ? "\(name)（自動生成）" : name }
    }

    struct PlaybackInfo {
        var qualities: [QualityOption] = []
        var captionTracks: [CaptionTrackInfo] = []
        var isLive: Bool = false
        var isUpcoming: Bool = false
        var premiereDate: Date? = nil
        var playabilityReason: String? = nil
    }

    /// VISIONOS 文脈の player 応答から画質・字幕・プレミア情報を取る
    static func playbackInfo(videoID: String) async -> PlaybackInfo? {
        guard let json = try? await fetchPlayerJSON(videoID: videoID,
                                                    client: .visionOS,
                                                    useAuth: false) else { return nil }
        return parsePlaybackInfo(json)
    }

    private static func parsePlaybackInfo(_ json: [String: Any]) -> PlaybackInfo {
        var info = PlaybackInfo()
        if let details = json["videoDetails"] as? [String: Any] {
            info.isLive = (details["isLive"] as? Bool) ?? false
            info.isUpcoming = (details["isUpcoming"] as? Bool) ?? false
        }
        if let status = json["playabilityStatus"] as? [String: Any] {
            info.playabilityReason = status["reason"] as? String
            if let live = status["liveStreamability"] as? [String: Any],
               let renderer = live["liveStreamabilityRenderer"] as? [String: Any] {
                if let slate = renderer["offlineSlate"] as? [String: Any],
                   let slateRenderer = slate["liveStreamOfflineSlateRenderer"] as? [String: Any],
                   let scheduled = slateRenderer["scheduledStartTime"] as? String,
                   let epoch = Double(scheduled) {
                    info.premiereDate = Date(timeIntervalSince1970: epoch)
                    info.isUpcoming = true
                }
            }
        }
        if let micro = json["microformat"] as? [String: Any],
           let renderer = micro["playerMicroformatRenderer"] as? [String: Any],
           let broadcast = renderer["liveBroadcastDetails"] as? [String: Any],
           let start = broadcast["startTimestamp"] as? String {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: start) {
                info.premiereDate = date
                if date > Date() { info.isUpcoming = true }
            }
        }
        if let streaming = json["streamingData"] as? [String: Any],
           let adaptive = streaming["adaptiveFormats"] as? [[String: Any]] {
            var bestByHeight: [Int: Int] = [:]
            for format in adaptive {
                guard let height = format["height"] as? Int, height > 0,
                      let mime = format["mimeType"] as? String,
                      mime.hasPrefix("video/") else { continue }
                let bitrate = (format["bitrate"] as? Int) ?? 0
                if bitrate > (bestByHeight[height] ?? 0) {
                    bestByHeight[height] = bitrate
                }
            }
            info.qualities = bestByHeight
                .map { QualityOption(height: $0.key, bitrate: $0.value) }
                .sorted { $0.height > $1.height }
        }
        if let captions = json["captions"] as? [String: Any],
           let renderer = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
           let tracks = renderer["captionTracks"] as? [[String: Any]] {
            for track in tracks {
                guard let base = track["baseUrl"] as? String,
                      let url = URL(string: base),
                      let lang = track["languageCode"] as? String else { continue }
                var name = lang
                if let nameNode = track["name"] as? [String: Any] {
                    if let simple = nameNode["simpleText"] as? String {
                        name = simple
                    } else if let runs = nameNode["runs"] as? [[String: Any]],
                              let first = runs.first?["text"] as? String {
                        name = first
                    }
                }
                info.captionTracks.append(CaptionTrackInfo(
                    languageCode: lang, name: name, baseURL: url,
                    isAutoGenerated: (track["kind"] as? String) == "asr"))
            }
            // 日本語を先頭へ
            info.captionTracks.sort {
                ($0.languageCode.hasPrefix("ja") ? 0 : 1)
                    < ($1.languageCode.hasPrefix("ja") ? 0 : 1)
            }
        }
        return info
    }

    struct CaptionCue: Hashable {
        var start: Double
        var end: Double
        var text: String
    }

    /// timedtext（json3形式）を取得して字幕キューにする
    static func captionCues(track: CaptionTrackInfo) async -> [CaptionCue] {
        var components = URLComponents(url: track.baseURL, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        items.removeAll { $0.name == "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "json3"))
        components?.queryItems = items
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = json["events"] as? [[String: Any]] else { return [] }
        var cues: [CaptionCue] = []
        for event in events {
            guard let startMs = event["tStartMs"] as? Int,
                  let segs = event["segs"] as? [[String: Any]] else { continue }
            let text = segs.compactMap { $0["utf8"] as? String }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let durationMs = (event["dDurationMs"] as? Int) ?? 3000
            cues.append(CaptionCue(start: Double(startMs) / 1000,
                                   end: Double(startMs + durationMs) / 1000,
                                   text: text))
        }
        return cues.sorted { $0.start < $1.start }
    }
}
