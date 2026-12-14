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
        /// 候補ごとの結果を全部並べた診断付きエラー
        case diagnostic(String)

        var errorDescription: String? {
            switch self {
            case .notPlayable(let reason):
                return "再生できません: \(reason)"
            case .noStream:
                return "再生可能なストリームが見つかりませんでした。"
            case .network(let message):
                return "通信エラー: \(message)"
            case .diagnostic(let text):
                return text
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
        /// GVS（googlevideo取得）用セッション束縛PO Token。
        /// 取得できた候補ではストリームURLへ &pot= で付与する。
        var gvsPoToken: String? = nil
    }

    /// ストリーム候補と再生メタ情報（画質・字幕・プレミア）をまとめて返す。
    /// 以前は候補解決と playbackInfo が VISIONOS player を別々に取得しており、
    /// 動画を開くたび同じ応答（VM実測 約0.5秒・wire 18KB/展開123KB）を
    /// 2回取っていた。1回の応答から両方抜く。
    /// 候補1件分の結果（エラー画面の診断表示用）
    struct AttemptDiag {
        var label: String          // 例: IOS(認証)
        var httpStatus: Int? = nil
        var playability: String? = nil
        var detail: String = ""
        var line: String {
            var parts = ["\(label):"]
            if let httpStatus { parts.append("HTTP\(httpStatus)") }
            if let playability { parts.append(playability) }
            if !detail.isEmpty { parts.append(detail) }
            return parts.joined(separator: " ")
        }
    }

    struct AttemptFailure: Error {
        var diag: AttemptDiag
        var resolveError: ResolveError
    }

    struct PlaybackResolution {
        var candidates: [StreamCandidate] = []
        var info: PlaybackInfo? = nil
        var error: Error? = nil
    }

    static func resolvePlayback(videoID: String) async -> PlaybackResolution {
        var resolution = PlaybackResolution()
        // 認証付き候補を最初から並行で試す（ゲストは端末IP次第でbot判定される）。
        // VISIONOSゲストは画質・字幕情報の取得も兼ねる。
        let loggedIn = Settings.isLoggedIn
        // 認証付きはTVトークンと組み合わせが正しいTVHTML5/VISIONOSのみ。
        // IOS/ANDROID_VR/ANDROID文脈+TVトークンはHTTP400 invalid argument
        // になることを実機診断で確認済み（2026-12-14）。
        let wave1: [(Client, Bool)] = loggedIn
            ? [(.visionOS, false), (.tv, true), (.visionOS, true)]
            : [(.visionOS, false), (.ios, false), (.androidVR, false)]
        var diags: [AttemptDiag] = []

        func runWave(_ wave: [(Client, Bool)],
                     collectInfo: Bool, poToken: String? = nil,
                     gvsPoToken: String? = nil) async {
            var results: [Int: (json: [String: Any], url: URL)] = [:]
            var waveDiags: [Int: AttemptDiag] = [:]
            await withTaskGroup(
                of: (Int, Result<([String: Any], URL, AttemptDiag), AttemptFailure>).self
            ) { group in
                for (index, pair) in wave.enumerated() {
                    group.addTask {
                        do {
                            let (json, diag) = try await fetchPlayerJSON(
                                videoID: videoID, client: pair.0, useAuth: pair.1,
                                poToken: poToken)
                            let url = try streamURL(from: json, diag: diag)
                            var okDiag = diag
                            okDiag.detail = "ストリーム取得OK"
                            return (index, .success((json, url, okDiag)))
                        } catch let failure as AttemptFailure {
                            return (index, .failure(failure))
                        } catch {
                            let diag = AttemptDiag(
                                label: label(client: pair.0, useAuth: pair.1,
                                             poToken: poToken != nil),
                                detail: error.localizedDescription)
                            return (index, .failure(AttemptFailure(
                                diag: diag, resolveError: .noStream)))
                        }
                    }
                }
                for await (index, result) in group {
                    switch result {
                    case .success(let value):
                        results[index] = (value.0, value.1)
                        waveDiags[index] = value.2
                    case .failure(let failure):
                        waveDiags[index] = failure.diag
                    }
                }
            }
            for index in wave.indices {
                if let diag = waveDiags[index] { diags.append(diag) }
                guard let result = results[index] else { continue }
                if collectInfo, wave[index].0 == .visionOS, resolution.info == nil {
                    resolution.info = parsePlaybackInfo(result.json)
                }
                // playabilityStatus が OK の候補だけ採用する
                // （bot判定等の候補を成功として掴まない）
                let state = (result.json["playabilityStatus"]
                    as? [String: Any])?["status"] as? String
                guard state == nil || state == "OK" else { continue }
                let candidate = StreamCandidate(
                    url: result.url, userAgent: wave[index].0.userAgent,
                    gvsPoToken: gvsPoToken)
                if !resolution.candidates.contains(where: { $0.url == candidate.url }) {
                    resolution.candidates.append(candidate)
                }
            }
        }

        await runWave(wave1, collectInfo: true)
        if !resolution.candidates.isEmpty { return resolution }

        // 第2波: ゲスト全クライアント＋認証付き別文脈
        let wave2: [(Client, Bool)] = [(.ios, false), (.androidVR, false),
                                       (.android, false), (.webCreator, true),
                                       (.web, true)]
        await runWave(wave2, collectInfo: resolution.info == nil)
        if !resolution.candidates.isEmpty { return resolution }

        // bot判定（LOGIN_REQUIRED）なら、古いvisitorDataが原因の可能性が
        // あるため新規取得してゲスト経路を1回だけ再試行する
        let botBlocked = diags.contains { $0.playability == "LOGIN_REQUIRED" }
        if botBlocked, await rotateVisitorData() {
            diags.append(AttemptDiag(label: "visitorData再取得",
                                     detail: "新規visitorDataで再試行"))
            await runWave([(.visionOS, false), (.ios, false),
                           (.androidVR, false)],
                          collectInfo: resolution.info == nil)
        }
        // 最終手段: PO Token（BotGuard attestation）を付けて再試行。
        // playerリクエスト用はコンテンツ束縛（videoId）が正で、
        // GVS（ストリームURLの &pot=）用はセッション束縛（visitorData）。
        // 以前はセッション束縛をplayerへ先に付けていたため、
        // 生成できていても効かない組み合わせだった可能性がある。
        if resolution.candidates.isEmpty,
           diags.contains(where: { $0.playability == "LOGIN_REQUIRED" }) {
            // BotGuardセッション自身のvisitorDataを正にする。
            // 束縛先・playerリクエストのvisitorData・WebViewセッションが
            // ずれるとattestationが受理されない可能性がある。
            if let webVisitor = await PoTokenGenerator.shared.fetchVisitorData() {
                Settings.visitorData = webVisitor
                diags.append(AttemptDiag(
                    label: "PO Token",
                    detail: "WebViewセッションのvisitorDataに統一"))
            } else if Settings.visitorData.isEmpty {
                _ = await rotateVisitorData()
            }
            let sessionID = Settings.visitorData
            // GVS用セッション束縛トークンは先に発行しておく
            // （playerが通った候補のストリームURLへ付与するため）。
            var sessionToken: String? = nil
            if !sessionID.isEmpty {
                let minted = await PoTokenGenerator.shared.mintDetailed(
                    identifier: sessionID, kind: "セッション束縛")
                sessionToken = minted.token
                diags.append(AttemptDiag(label: "PO Token",
                                         detail: minted.diagnostic))
            } else {
                diags.append(AttemptDiag(
                    label: "PO Token",
                    detail: "セッション束縛生成失敗（visitorData無し）"))
            }
            // 1) コンテンツ束縛をplayerへ（WEB系文脈も含める。
            //    PO Tokenの正規の使い方はWEB player+コンテンツ束縛）
            let contentMint = await PoTokenGenerator.shared.mintDetailed(
                identifier: videoID, kind: "コンテンツ束縛")
            diags.append(AttemptDiag(label: "PO Token",
                                     detail: contentMint.diagnostic))
            if let token = contentMint.token {
                await runWave([(.visionOS, false), (.ios, false),
                               (.androidVR, false), (.web, false),
                               (.webCreator, false), (.tv, true)],
                              collectInfo: resolution.info == nil,
                              poToken: token, gvsPoToken: sessionToken)
            }
            // 2) セッション束縛をplayerへ（念のため従来経路も残す）
            if resolution.candidates.isEmpty, let token = sessionToken {
                await runWave([(.visionOS, false), (.ios, false),
                               (.androidVR, false), (.web, false)],
                              collectInfo: resolution.info == nil,
                              poToken: token, gvsPoToken: sessionToken)
            }
            // playerが通ったがGVS用トークンが無い場合はここで発行して付ける
            if !resolution.candidates.isEmpty,
               resolution.candidates.allSatisfy({ $0.gvsPoToken == nil }),
               !sessionID.isEmpty {
                let minted = await PoTokenGenerator.shared.mintDetailed(
                    identifier: sessionID, kind: "セッション束縛(GVS)")
                if let token = minted.token {
                    for index in resolution.candidates.indices {
                        resolution.candidates[index].gvsPoToken = token
                    }
                }
            }
        }
        if resolution.candidates.isEmpty {
            var lines = ["再生できません", "診断: \(OAuth.diagnostic)"]
            lines.append(contentsOf: diags.map(\.line))
            let authFailed = diags.contains {
                $0.label.contains("(認証)")
                    && ($0.httpStatus == 401 || $0.httpStatus == 403
                        || $0.detail.contains("トークン取得失敗"))
            }
            if authFailed || OAuth.lastRefreshError != nil {
                lines.append("ログインが無効な可能性があります。設定から再ログインしてください。")
            } else if !loggedIn {
                lines.append("未ログインです。ログインすると再生できる場合があります。")
            }
            resolution.error = ResolveError.diagnostic(
                lines.joined(separator: "\n"))
        }
        return resolution
    }

    private static func label(client: Client, useAuth: Bool,
                              poToken: Bool = false) -> String {
        "\(client.clientName)(\(useAuth ? "認証" : "ゲスト")\(poToken ? "+PO" : ""))"
    }

    static func resolveStreamURLs(videoID: String) async throws -> [StreamCandidate] {
        let resolution = await resolvePlayback(videoID: videoID)
        if resolution.candidates.isEmpty {
            throw resolution.error ?? ResolveError.noStream
        }
        return resolution.candidates
    }

    /// ダウンロード用プログレッシブ形式（音声+映像一体、平文URL）
    static func progressiveCandidate(videoID: String,
                                     preferHigh: Bool = true) async -> StreamCandidate? {
        for (client, useAuth) in [(Client.tv, true), (.visionOS, true),
                                  (.ios, false), (.androidVR, false), (.android, false)] {
            guard let (json, _) = try? await fetchPlayerJSON(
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
        case tv
        case web
        case webCreator

        var clientName: String {
            switch self {
            case .visionOS: return "VISIONOS"
            case .ios: return "IOS"
            case .android: return "ANDROID"
            case .androidVR: return "ANDROID_VR"
            case .tv: return "TVHTML5"
            case .web: return "WEB"
            case .webCreator: return "WEB_CREATOR"
            }
        }
        var clientVersion: String {
            switch self {
            case .visionOS: return "1.02"
            case .ios: return "21.03.1"
            case .android: return "20.10.38"
            case .androidVR: return "1.65.10"
            case .tv: return "7.20260213.00.00"
            case .web: return "2.20261123.08.00"
            case .webCreator: return "1.20240101.00.00"
            }
        }
        var clientNameHeader: String {
            switch self {
            case .visionOS: return "101"
            case .ios: return "5"
            case .android: return "3"
            case .androidVR: return "28"
            case .tv: return "7"
            case .web: return "1"
            case .webCreator: return "62"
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
            case .tv:
                return "Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15"
            case .web, .webCreator:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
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
            case .tv:
                client["userAgent"] = userAgent
            case .web, .webCreator:
                break
            }
            return client
        }
    }

    /// visitor_id エンドポイントで新規visitorDataを取得して保存する。
    /// bot判定された古いvisitorDataを捨てるためのローテーション。
    /// VM実測（2026-12-14）: WEB文脈で200、responseContextにvisitorData。
    private static func rotateVisitorData() async -> Bool {
        guard let url = URL(string:
            "https://www.youtube.com/youtubei/v1/visitor_id") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Client.web.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Client.web.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
        let body: [String: Any] = ["context": ["client": [
            "clientName": "WEB",
            "clientVersion": Client.web.clientVersion,
            "hl": "ja", "gl": "JP",
        ]]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data))
                  as? [String: Any],
              let visitor = (json["responseContext"] as? [String: Any])?["visitorData"]
                  as? String, !visitor.isEmpty else { return false }
        Settings.visitorData = visitor
        return true
    }

    // MARK: - player 取得

    private static func fetchPlayerJSON(
        videoID: String, client: Client, useAuth: Bool,
        retriedAfterRefresh: Bool = false, poToken: String? = nil
    ) async throws -> (json: [String: Any], diag: AttemptDiag) {
        var diag = AttemptDiag(label: label(client: client, useAuth: useAuth,
                                            poToken: poToken != nil))
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else {
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientNameHeader, forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        var authApplied = false
        if useAuth {
            authApplied = await Auth.applyAsync(
                to: &request, forceRefresh: retriedAfterRefresh)
            if !authApplied {
                diag.detail = "トークン取得失敗（ゲスト扱い）"
            }
        }
        // visitorData はゲスト時のみ付ける。認証付きにゲスト由来の
        // visitorData を混ぜるとセッション不整合でbot判定されやすい
        // （InnerTubeData 側も OAuth 時は付けていない）。
        let visitorData = authApplied ? "" : Settings.visitorData
        if !visitorData.isEmpty {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }

        var contextClient = client.contextClient
        if !visitorData.isEmpty {
            contextClient["visitorData"] = visitorData
        }
        var body: [String: Any] = [
            "context": ["client": contextClient,
                        "user": ["lockedSafetyMode": false]],
            "videoId": videoID,
            "playbackContext": [
                "contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]
            ],
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        if let poToken {
            body["serviceIntegrityDimensions"] = ["poToken": poToken]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            diag.detail = error.localizedDescription
            throw AttemptFailure(
                diag: diag, resolveError: .network(error.localizedDescription))
        }

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        diag.httpStatus = httpStatus
        if let status = json?["playabilityStatus"] as? [String: Any] {
            diag.playability = status["status"] as? String
            if let reason = (status["reason"] as? String)
                ?? (status["messages"] as? [String])?.first {
                diag.detail = reason
            }
        }
        if let httpStatus, httpStatus != 200 {
            // 認証付きで401/403なら、トークンを強制更新して1回だけ再試行
            if useAuth, authApplied, !retriedAfterRefresh,
               httpStatus == 401 || httpStatus == 403 {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, useAuth: useAuth,
                    retriedAfterRefresh: true, poToken: poToken)
            }
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? "HTTP \(httpStatus)"
            if diag.detail.isEmpty { diag.detail = message }
            throw AttemptFailure(diag: diag, resolveError: .network(message))
        }
        guard let json else {
            diag.detail = "応答がJSONでない"
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        return (json, diag)
    }

    private static func streamURL(from json: [String: Any],
                                  diag: AttemptDiag) throws -> URL {
        if let status = json["playabilityStatus"] as? [String: Any],
           let state = status["status"] as? String, state != "OK" {
            let reason = (status["reason"] as? String)
                ?? (status["messages"] as? [String])?.first
                ?? state
            var failureDiag = diag
            failureDiag.playability = state
            failureDiag.detail = reason
            throw AttemptFailure(
                diag: failureDiag, resolveError: .notPlayable(reason))
        }

        guard let streaming = json["streamingData"] as? [String: Any] else {
            var failureDiag = diag
            failureDiag.detail = "streamingData無し"
            throw AttemptFailure(diag: failureDiag, resolveError: .noStream)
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

        var failureDiag = diag
        failureDiag.detail = streaming["dashManifestUrl"] != nil
            ? "DASHのみ（AVPlayer不可）" : "平文URL形式無し"
        throw AttemptFailure(diag: failureDiag, resolveError: .noStream)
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
        guard let (json, _) = try? await fetchPlayerJSON(videoID: videoID,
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
