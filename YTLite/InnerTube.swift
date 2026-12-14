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

    static func resolveStreamURLs(videoID: String) async throws -> [StreamCandidate] {
        var candidates: [StreamCandidate] = []
        var lastError: Error = ResolveError.noStream
        // VISIONOS が第一候補: PO Token 無しで GVS が配信する（Flow/yt-dlp 方式、2026-12-14 実測）。
        // ANDROID_VR は GVS PO Token 必須化で取得時に弾かれるようになった。
        for client in [Client.visionOS, .ios, .androidVR, .android] {
            do {
                let url = try await fetchPlayer(videoID: videoID, client: client,
                                                useAuth: client != .visionOS)
                if !candidates.contains(where: { $0.url == url }) {
                    candidates.append(StreamCandidate(url: url, userAgent: client.userAgent))
                }
            } catch {
                lastError = error
            }
        }
        if candidates.isEmpty { throw lastError }
        return candidates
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
        do {
            (data, _) = try await URLSession.shared.data(for: request)
        } catch {
            throw ResolveError.network(error.localizedDescription)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ResolveError.noStream
        }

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
}
