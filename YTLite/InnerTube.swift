import CryptoKit
import Foundation

/// InnerTube共通transport。クライアント定義とPOST生成・
/// JSON送信を1箇所に寄せる（以前は再生・データ・Musicで
/// 三重定義され、タイムアウト・圧縮・visitorDataの付け方が
/// 経路ごとに食い違っていた）。意図的に残す経路差:
/// WEBの版・UAは再生側（web）とデータ側（webData）で従来通り
/// 別値、Origin／Refererはデータ／Music系だけ、認証は付ける
/// 時点・条件が経路ごとに違うため呼び出し側が付ける。
enum InnerTubeTransport {

    enum Profile {
        case visionOS
        case tv
        /// visitor_id・sts取得用WEB（再生側の従来値）
        case web
        /// データ取得用WEB（データ側の従来値。webと版・UAが違う）
        case webData
        case mweb
        /// 時刻順コメント専用（自作トークンはモバイル
        /// アプリ向けのためAndroid名義で送る）
        case android
        case webRemix

        private static let macSafari26 =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        private static let macSafari174 =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

        /// (clientName, clientVersion, X-Youtube-Client-Name,
        ///  User-Agent, Origin, Referer)
        private var definition: (String, String, String,
                                 String, String?, String?) {
            switch self {
            case .visionOS:
                // Macintosh UAを名乗るのがvisionOS実機の形
                return ("VISIONOS", "1.02", "101",
                        Self.macSafari26, nil, nil)
            case .tv:
                // PS4名乗り（Tizen系ではUNPLAYABLE。PS4 UA＋STSで
                // 履歴反映まで実機確認済み、2026-12-23）
                return ("TVHTML5", "7.20260213.00.00", "7",
                        "Mozilla/5.0 (PlayStation; PlayStation 4/12.00) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                        nil, nil)
            case .web:
                return ("WEB", "2.20261123.08.00", "1",
                        Self.macSafari26, nil, nil)
            case .webData:
                return ("WEB", "2.20251101.00.00", "1",
                        Self.macSafari174,
                        "https://www.youtube.com",
                        "https://www.youtube.com/")
            case .mweb:
                return ("MWEB", "2.20251101.00.00", "2",
                        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                        nil, "https://m.youtube.com/")
            case .android:
                // youtubei.jsのANDROID定義（版・UA・
                // クライアント名ID=3）
                return ("ANDROID", "21.03.36", "3",
                        "com.google.android.youtube/21.03.36(Linux; U; Android 16; en_US; SM-S908E Build/TP1A.220624.014) gzip",
                        nil, nil)
            case .webRemix:
                return ("WEB_REMIX", "1.20241202.01.00", "67",
                        Self.macSafari174,
                        "https://music.youtube.com",
                        "https://music.youtube.com/")
            }
        }

        var clientName: String { definition.0 }
        var clientVersion: String { definition.1 }
        var clientNameHeader: String { definition.2 }
        var userAgent: String { definition.3 }
        var origin: String? { definition.4 }
        var referer: String? { definition.5 }

        /// TV＋OAuthへゲストvisitorDataを混ぜない不変条件。
        /// 呼び出し側が渡してもTVでは落とす
        var acceptsVisitorData: Bool { self != .tv }

        func contextClient(visitorData: String?) -> [String: Any] {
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
                client["userAgent"] = userAgent
            case .tv:
                client["userAgent"] = userAgent
            case .android:
                client["androidSdkVersion"] = 36
                client["osName"] = "Android"
                client["osVersion"] = "13"
                client["platform"] = "MOBILE"
                client["clientFormFactor"] =
                    "SMALL_FORM_FACTOR"
                client["userAgent"] = userAgent
            case .web, .webData, .mweb, .webRemix:
                break
            }
            if acceptsVisitorData, let visitorData,
               !visitorData.isEmpty {
                client["visitorData"] = visitorData
            }
            return client
        }
    }

    /// 既定タイムアウト。以前データ／Musicは未設定（60秒）。
    /// player／visitorは呼び出し側で10秒を明示する
    static let defaultTimeout: TimeInterval = 15

    /// POST生成。visitorDataはcontextとヘッダーへ同値を対で
    /// 付け、圧縮は全経路で明示する（以前は再生／visitorが
    /// 自動付与任せ）。includeUser=falseはvisitor_id取得用
    static func makePost(url: URL, profile: Profile,
                         body: [String: Any],
                         visitorData: String? = nil,
                         timeout: TimeInterval = InnerTubeTransport.defaultTimeout,
                         includeUser: Bool = true) -> URLRequest {
        var request = AppNetwork.request(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        applyClientHeaders(to: &request, profile: profile)
        if profile == .android {
            // youtubei.jsがAndroid名義で付けるヘッダー
            request.setValue("2", forHTTPHeaderField:
                "X-GOOG-API-FORMAT-VERSION")
        }
        if let origin = profile.origin {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }
        if let referer = profile.referer {
            request.setValue(referer,
                             forHTTPHeaderField: "Referer")
        }
        if profile.acceptsVisitorData, let visitorData,
           !visitorData.isEmpty {
            request.setValue(visitorData,
                             forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        var context: [String: Any] = [
            "client": profile.contextClient(
                visitorData: visitorData),
        ]
        if includeUser {
            context["user"] = ["lockedSafetyMode": false]
        }
        var payload = body
        payload["context"] = context
        // 直列化できない値が混ざっても本文なしPOSTにしない。
        // その場合はcontextだけの本文で送り、サーバー側の
        // エラーとして表面化させる（無言の空POSTを避ける）
        request.httpBody = (try? JSONSerialization.data(
            withJSONObject: payload))
            ?? (try? JSONSerialization.data(
                withJSONObject: ["context": context]))
            ?? Data("{}".utf8)
        // 認証付き・個人向け応答がURLCacheへ残らないよう、
        // InnerTube POSTはHTTPキャッシュを使わない
        // （応答キャッシュはResponseCache側で管理する）
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    /// UAとクライアント名／版だけ付ける（tracking送信GET用）
    static func applyClientHeaders(to request: inout URLRequest,
                                   profile: Profile) {
        request.setValue(profile.userAgent,
                         forHTTPHeaderField: AppNetwork.userAgentHeader)
        request.setValue(profile.clientNameHeader,
                         forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(profile.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
    }

    /// 送信＋JSON化。HTTP状態・診断は経路ごとに違うため
    /// 呼び出し側に残し、通信エラーはそのまま投げる
    static func sendJSON(_ request: URLRequest)
        async throws -> (data: Data, response: URLResponse,
                         json: [String: Any]?) {
        // オフラインモード中はAppNetwork.dataが送らず、
        // 圏外時と同じURLErrorで既存のオフライン対処に乗せる
        // 応答サイズ上限。異常に大きい応答でメモリを
        // 圧迫しないよう、受信途中で打ち切る
        // （通常のwatch応答は展開後1MB級、チャンネル
        // トップでも数MB級のため24MBを上限にする）
        let (data, response) = try await AppNetwork.data(
            for: request, maxBytes: 24 * 1024 * 1024)
        let json = (try? JSONSerialization.jsonObject(
            with: data)) as? [String: Any]
        if RequestTicker.enabled, let url = request.url {
            let endpoint = url.path
                .replacingOccurrences(of: "/youtubei/v1/",
                                      with: "")
            let playability = (json?["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            RequestTicker.post(
                "\(url.host ?? "?")/\(endpoint)"
                + (playability.map { " \($0)" } ?? ""))
        }
        if RequestHistory.enabled {
            let http = (response as? HTTPURLResponse)?
                .statusCode ?? 0
            let playability = (json?["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            RequestHistory.record(request: request, http: http,
                                  playability: playability)
        }
        return (data, response, json)
    }
}

/// 再生用ストリームURLの取得（InnerTube player）。
/// 最小構成: VISIONOSゲストのみ。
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
                return Lf("再生できません: %@", "\(reason)")
            case .noStream:
                return L("再生可能なストリームが見つかりませんでした。")
            case .network(let message):
                return Lf("通信エラー: %@", "\(message)")
            case .diagnostic(let text):
                return text
            }
        }
    }


    struct StreamCandidate {
        /// 候補URLがどの形式として選ばれたか。統計の再生経路表示で
        /// URL文字列から推測せず、候補生成時点で確定させる
        enum StreamKind {
            case hls
            case progressive
            case audioOnly
        }

        /// この候補を返したplayer応答の解決元。統計表示用で、
        /// 再生候補の選択や取得経路には影響しない
        struct RouteSource {
            var clientName: String
            /// 実際に適用できた認証方式。認証を付けられなかった
            /// 場合はゲストになる
            var auth: PlayerAuth
        }

        let url: URL
        let userAgent: String
        var routeSource: RouteSource? = nil
        var streamKind: StreamKind? = nil
        /// ダウンロード確認表示用（画質ラベルと推定容量）。
        /// 再生候補では未設定のまま。
        var qualityLabel: String? = nil
        var estimatedBytes: Int64? = nil
        /// adaptiveFormatsの音声のみ形式（audio/mp4）か。
        /// Musicのプレイリスト曲キャッシュはこの形式だけを
        /// ファイル保存する（HLS／映像一体は保存しない）
        var audioOnlyFormat: Bool = false
        /// 音声のみ形式の実長（秒）。この形式は断片化MP4で、
        /// AVPlayerが長さを約2倍に誤認して後半を無音で
        /// 再生し続けることがあるため、表示・終端の補正に使う
        var expectedDuration: Double? = nil
        /// 音声のみ／プログレッシブ形式の全体長
        /// （contentLength）。Musicキャッシュ取得の区切りを
        /// 共通Fetcherと同じ時間換算（約25秒分）で
        /// 決めるため、最初の要求の前から持つ
        var contentLength: Int64? = nil
        /// HLSマスターからVP9 variantだけを残して再生する候補か。
        /// nil=通常候補、true=VP9 HDR（VP9.2／PQ・HLG）だけ、
        /// false=VP9 SDRだけ。url自体は通常のHLSマスターで、
        /// 絞り込みはプロキシローダーがマスター取得時に行う。
        /// 補助デコーダ登録（iOS 26.2以降）でAVPlayerがVP9を
        /// 選べるようになるかは実機未確認のため、失敗したら
        /// 従来のHLS候補へ落とす受け皿付きで使う
        var vp9HLSHDR: Bool? = nil
        /// VP9 variantの高さ上限（自動HDRは1080、画質指定時は
        /// その高さ）。上限以下のvariantがあれば、それより
        /// 高いvariantはマスターから外す
        var vp9MaxHeight: Int? = nil
        var isVP9HLS: Bool { vp9HLSHDR != nil }
        var isFilteredHLS: Bool { isVP9HLS }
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
        /// 履歴用TV取得など、通常候補と違うリクエスト形を
        /// 実機診断で切り分けるための短い表示（通常は空）
        var requestShape: String = ""
        /// 圏外系のURLErrorで失敗したか。表示は診断文では
        /// なくオフライン注意文に寄せるための判定用
        var isOfflineError = false
        var line: String {
            var parts = ["\(label):"]
            if let httpStatus { parts.append("HTTP\(httpStatus)") }
            if let playability { parts.append(playability) }
            if !detail.isEmpty { parts.append(detail) }
            if !requestShape.isEmpty { parts.append(requestShape) }
            return parts.joined(separator: " ")
        }
    }

    struct AttemptFailure: Error {
        var diag: AttemptDiag
        var resolveError: ResolveError
    }

    /// 視聴記録（サーバー履歴）送信用のURL。player応答の
    /// playbackTrackingから取る。URL内のvm等は応答を返した
    /// セッションに束縛されるため、VISIONOSゲスト応答のURLへ
    /// 後からログイン認証を付けてもアカウントの履歴には
    /// 残らなかった（実機報告2026-12-21、ローカル履歴のみ）。
    /// yt-dlp --mark-watched / Playlet / BoomTubeはいずれも
    /// 認証付きplayer応答のtrackingを使う。再生候補が
    /// ゲストの場合は、再生開始後に認証付き応答を取り直して
    /// 差し替える（authenticatedTracking参照）
    struct PlaybackTracking {
        var playbackURL: URL? = nil
        var watchtimeURL: URL? = nil
        /// このURLを返したplayer応答の認証方式。
        /// 送信時の認証・クライアント文脈をこれに合わせる
        var auth: PlayerAuth = .guest
        var isAuthenticated: Bool { auth != .guest }
    }

    struct PlaybackResolution {
        var candidates: [StreamCandidate] = []
        var info: PlaybackInfo? = nil
        var tracking: PlaybackTracking? = nil
        var error: Error? = nil
        /// 候補解決の所要時間診断（再生開始が遅い時の切り分け用）
        var timing: String = ""
    }

    // MARK: - botフラグ悪化防止（クールダウン）

    /// LOGIN_REQUIRED（bot判定）が出たら、しばらくplayerリクエストを
    /// 止める。再試行を繰り返すとフラグが長引くため。
    private static let cooldownKey = "ytlite.playerCooldownUntil"
    private static let cooldownStreakKey = "ytlite.playerCooldownStreak"
    private static let cooldownMinutes = 30
    /// 開始・解除を直列化する。同時にbot判定を受けた
    /// 並行解決がstreakを二重加算したり、並行する成功が
    /// 開始直後のクールダウンを消したりしないため
    private static let cooldownLock = NSLock()

    /// bot判定が続くほどクールダウンを伸ばす（30分→1時間→2時間…上限6時間）。
    /// フラグ中に叩き続けると解除が遠のくため。
    private static var nextCooldownMinutes: Int {
        let streak = UserDefaults.standard.integer(forKey: cooldownStreakKey)
        return min(cooldownMinutes << min(streak, 3), 360)
    }

    /// クールダウン残り分数（0なら通常運転）
    static var cooldownRemainingMinutes: Int {
        guard Settings.cooldownEnabled else { return 0 }
        let until = UserDefaults.standard.double(forKey: cooldownKey)
        let remaining = until - Date().timeIntervalSince1970
        return remaining > 0 ? Int(ceil(remaining / 60)) : 0
    }

    @discardableResult
    private static func startCooldown() -> Int {
        cooldownLock.withLock {
            // 並行していた解決が順にbot判定を受けても、既に
            // クールダウン中なら延長もstreak加算もしない。
            // 1回のフラグで上限まで伸びるのを防ぐ
            let remaining = cooldownRemainingMinutes
            if remaining > 0 { return remaining }
            let minutes = nextCooldownMinutes
            UserDefaults.standard.set(
                Date().addingTimeInterval(Double(minutes) * 60)
                    .timeIntervalSince1970,
                forKey: cooldownKey)
            UserDefaults.standard.set(
                UserDefaults.standard.integer(forKey: cooldownStreakKey) + 1,
                forKey: cooldownStreakKey)
            return minutes
        }
    }

    private static func clearCooldown() {
        cooldownLock.withLock {
            // クールダウン開始前に送信していた解決が後から
            // 成功しても、進行中のクールダウンは消さない。
            // 期限切れ後の成功でstreakを消す従来挙動は維持
            guard cooldownRemainingMinutes == 0 else { return }
            UserDefaults.standard.removeObject(forKey: cooldownKey)
            UserDefaults.standard.removeObject(forKey: cooldownStreakKey)
        }
    }

    // MARK: - playerリクエストのレート制限

    /// playerリクエスト同士の最小間隔を保証するゲート。
    /// 短時間に連続解決するとbotフラグが付きやすいため、
    /// 先読み・フォールバック波も含めて間隔を空ける。
    private static let gateLock = NSLock()
    private static var lastPlayerRequestAt = Date.distantPast
    private struct PlayerGateWaiter {
        let id: UUID
        /// 対話再生(0.3秒間隔)=2、ダウンロード等=1、
        /// 先読み・履歴tracking(2秒間隔)=0
        let priority: Int
        let sequence: Int
        let minInterval: TimeInterval
        let continuation:
            CheckedContinuation<Void, Error>
    }
    private static var playerGateWaiters: [PlayerGateWaiter] = []
    private static var playerGateSequence = 0
    private static var playerGateTimer: Task<Void, Never>?
    private static var playerGateTimerGeneration = 0

    /// ゲート状態を評価する（gateLock保持中に呼ぶ）。
    /// 先頭（優先度→先着順）の待ち手が送信可能なら
    /// その継続を返し、まだなら送信可能時刻に起きる
    /// タイマーを1つだけ仕掛ける。以前は全待ち手が
    /// 20〜50ms間隔でポーリング起床していた
    private static func evaluatePlayerGateLocked()
        -> CheckedContinuation<Void, Error>? {
        playerGateTimer?.cancel()
        playerGateTimer = nil
        playerGateTimerGeneration += 1
        guard let head = playerGateWaiters.min(by: {
            $0.priority != $1.priority
                ? $0.priority > $1.priority
                : $0.sequence < $1.sequence
        }) else { return nil }
        let earliest = lastPlayerRequestAt
            .addingTimeInterval(head.minInterval)
        let now = Date()
        if now >= earliest {
            playerGateWaiters.removeAll { $0.id == head.id }
            lastPlayerRequestAt = now
            return head.continuation
        }
        let generation = playerGateTimerGeneration
        let delay = earliest.timeIntervalSince(now)
        playerGateTimer = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(
                    max(delay, 0.001) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            gateLock.lock()
            guard generation
                    == playerGateTimerGeneration else {
                gateLock.unlock()
                return
            }
            let granted = evaluatePlayerGateLocked()
            gateLock.unlock()
            granted?.resume()
        }
        return nil
    }

    /// 未来時刻の枠を先に予約する方式だと、先読みが予約した
    /// 枠の後ろへ後から来た対話再生が並んでしまう。待ち行列
    /// 方式にし、送信可能になった時点で優先度の高い待ち手
    /// （同優先度では先着）から送る。キャンセルされた待ち手は
    /// 行列から外すため、送らなかった予約が後続を遅らせない。
    /// 起床は継続＋タイマー1つで、ポーリングはしない
    private static func waitForPlayerSlot(minInterval: TimeInterval) async throws {
        // 切替・先読み取消し後は枠を予約せず、後続候補も送らない
        try Task.checkCancellation()
        let minInterval = Settings.rateLimitEnabled ? minInterval : 0
        let priority = minInterval <= 0.3 ? 2
            : (minInterval < 2.0 ? 1 : 0)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation:
                    CheckedContinuation<Void, Error>) in
                gateLock.lock()
                if Task.isCancelled {
                    gateLock.unlock()
                    continuation.resume(
                        throwing: CancellationError())
                    return
                }
                playerGateSequence += 1
                playerGateWaiters.append(PlayerGateWaiter(
                    id: id, priority: priority,
                    sequence: playerGateSequence,
                    minInterval: minInterval,
                    continuation: continuation))
                let granted = evaluatePlayerGateLocked()
                gateLock.unlock()
                granted?.resume()
            }
        } onCancel: {
            gateLock.lock()
            var cancelled:
                CheckedContinuation<Void, Error>?
            if let index = playerGateWaiters.firstIndex(
                where: { $0.id == id }) {
                cancelled =
                    playerGateWaiters.remove(at: index)
                        .continuation
            }
            // 先頭が外れたら次の待ち手を評価し直す
            let granted = cancelled == nil
                ? nil : evaluatePlayerGateLocked()
            gateLock.unlock()
            cancelled?.resume(
                throwing: CancellationError())
            granted?.resume()
        }
    }

    /// 直近にplayerリクエストを送ったか（先読みの間引き判定用）
    static var secondsSinceLastPlayerRequest: TimeInterval {
        gateLock.lock()
        defer { gateLock.unlock() }
        return Date().timeIntervalSince(lastPlayerRequestAt)
    }

    /// 再生解決の結果を診断へ記録する。成功時だけでなく
    /// 失敗・クールダウン時も毎回書き、古い成功が今回の
    /// 結果に見えないようにする。候補ごとの要約とbot判定
    /// 有無を含める（タイトル・動画IDは含めない）。
    /// キャンセル（曲切替等）では記録しない
    private static func recordResolveDiag(
        result: String, audioOnly: Bool, isPrefetch: Bool,
        diags: [AttemptDiag],
        extra: String = "") {
        let bot = diags.contains {
            $0.playability == "LOGIN_REQUIRED"
        }
        let lines = diags.map(\.line).joined(separator: " / ")
        Diag.record(
            Diag.resolve,
            "結果=\(result) audioOnly=\(audioOnly)"
                + " prefetch=\(isPrefetch)"
                + " bot判定=\(bot ? "有" : "無")"
                + " 候補=[\(lines.isEmpty ? "なし" : lines)]"
                + (extra.isEmpty ? "" : " " + extra))
    }

    /// Music再生候補診断の失敗記録。以前は解決成功時だけ
    /// 書かれて古い成功が残っていたため、Music解決失敗時も
    /// 失敗として上書きする（タイトル・動画IDは含めない）
    private static func recordMusicStreamFailure(
        reason: String, isPrefetch: Bool,
        diags: [AttemptDiag]) {
        let bot = diags.contains {
            $0.playability == "LOGIN_REQUIRED"
        }
        let lines = diags.map(\.line).joined(separator: " / ")
        Settings.musicStreamDebug =
            "結果=失敗 理由=\(reason)"
            + " prefetch=\(isPrefetch)"
            + " bot判定=\(bot ? "有" : "無")"
            + " 候補=[\(lines.isEmpty ? "なし" : lines)]"
    }

    /// audioOnly=true はMusic再生用。adaptiveFormatsの
    /// 音声のみ形式（audio/mp4）を選び、映像を取得しない。
    /// 音声形式が無い応答（ライブ等）では通常候補へ落とす。
    /// bot判定（LOGIN_REQUIRED）後は他候補を試さず止める
    /// （判定悪化防止）。
    static func resolvePlayback(videoID: String,
                                isPrefetch: Bool = false,
                                audioOnly: Bool = false)
        async -> PlaybackResolution {
        var resolution = PlaybackResolution()
        // オフラインモード中は解決自体を行わず、メン限時と
        // 同じ形の注意文（理由だけ）で止める。診断行や
        // エラーコードは出さない
        if Settings.offlineModeEnabled {
            resolution.error = ResolveError.diagnostic(
                L("オフラインモードです") + "\n"
                + L("オフラインモードのため再生できません"))
            recordResolveDiag(
                result: "オフラインモード",
                audioOnly: audioOnly,
                isPrefetch: isPrefetch, diags: [])
            if audioOnly {
                recordMusicStreamFailure(
                    reason: "オフラインモード",
                    isPrefetch: isPrefetch, diags: [])
            }
            return resolution
        }
        // クールダウン中はplayerリクエストを一切送らない
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            resolution.error = ResolveError.diagnostic(
                L("再生できません\n診断: bot判定のためクールダウン中")
                + Lf("（あと約%@分playerリクエストを停止）\n", "\(cooldown)")
                + L("フラグが解けるまで待つか、回線を変えてください。"))
            recordResolveDiag(
                result: "クールダウン", audioOnly: audioOnly,
                isPrefetch: isPrefetch,
                diags: [], extra: "残り約\(cooldown)分")
            if audioOnly {
                recordMusicStreamFailure(
                    reason: "クールダウン残り約\(cooldown)分",
                    isPrefetch: isPrefetch, diags: [])
            }
            return resolution
        }
        // 候補は逐次に試し、1本目で成功したら他を叩かない。
        // 以前は並行一斉取得で、動画1本に最大20回超のplayerリクエストが
        // 飛んでいた（botフラグの原因と推定）。
        let loggedIn = Settings.isLoggedIn
        // TVHTML5+OAuthは再生候補に入れない。HTTP 200でも
        // UNPLAYABLE・形式0件で、n/signature復号なしでは
        // 使えないため（2026-12-22実機）。デバイスコード
        // ログイン自体と、サーバー履歴用tracking取得
        // （authenticatedTracking）は残す。再生候補は
        // VISIONOSゲストのみで、bot判定時は他候補へ進まず
        // 固定停止する
        let clients: [(Client, PlayerAuth)] =
            [(.visionOS, .guest)]
        var diags: [AttemptDiag] = []
        var triedAny = false
        /// 候補を1つずつ試し、成功したら即終了する
        func runCandidates(_ clients: [(Client, PlayerAuth)],
                     visitorDataOverride: String? = nil) async {
            for pair in clients {
                if Task.isCancelled { return }
                if !resolution.candidates.isEmpty { return }
                let key = label(client: pair.0, auth: pair.1)
                // bot判定が出た後の他候補は試さない（固定停止）
                if triedAny,
                   diags.contains(where: {
                       $0.playability == "LOGIN_REQUIRED"
                   }) {
                    return
                }
                if Task.isCancelled { return }
                triedAny = true
                do {
                    let (json, diag, authApplied) =
                        try await fetchPlayerJSON(
                            videoID: videoID, client: pair.0,
                            auth: pair.1,
                            minInterval: isPrefetch ? 2.0 : 0.3,
                            visitorDataOverride:
                                visitorDataOverride)
                    // プレミア待機中はストリームが無くstreamURLで
                    // 失敗するため、メタ情報は先に抜いておく
                    // （失敗後に待機画面を出す判定に使う）
                    if resolution.info == nil {
                        resolution.info = parsePlaybackInfo(json)
                    }
                    let stream = try streamURL(from: json, diag: diag,
                                               audioOnly: audioOnly)
                    // playabilityStatus が OK の候補だけ採用する
                    let state = (json["playabilityStatus"]
                        as? [String: Any])?["status"] as? String
                    guard state == nil || state == "OK" else {
                        var failDiag = diag
                        failDiag.playability = state
                        diags.append(failDiag)
                        continue
                    }
                    var okDiag = diag
                    okDiag.detail = L("ストリーム取得OK")
                    diags.append(okDiag)
                    if resolution.info == nil {
                        resolution.info = parsePlaybackInfo(json)
                    }
                    if resolution.tracking == nil {
                        // 認証を付けられなかった応答はゲスト扱い。
                        // ゲストtrackingは再生開始後に認証付き
                        // 応答のものへ差し替える
                        resolution.tracking = parsePlaybackTracking(
                            json, auth: authApplied ? pair.1 : .guest)
                    }
                    // 統計表示用の解決元。認証は実際に付けられた
                    // 場合だけその方式にする
                    let routeSource = StreamCandidate.RouteSource(
                        clientName: pair.0.clientName,
                        auth: authApplied ? pair.1 : .guest)
                    resolution.candidates.append(StreamCandidate(
                        url: stream.url, userAgent: pair.0.userAgent,
                        routeSource: routeSource,
                        streamKind: stream.kind,
                        audioOnlyFormat: stream.audioOnlyFormat,
                        expectedDuration: stream.expectedDuration,
                        contentLength: stream.contentLength))
                    // MusicはAAC→HLSの順。AAC候補が再生で
                    // 失敗したら、同じ応答のHLSへ落とす
                    // （追加のplayerリクエストは出さない）
                    if audioOnly, stream.audioOnlyFormat,
                       let streaming = json["streamingData"]
                           as? [String: Any],
                       let hls = streaming["hlsManifestUrl"]
                           as? String,
                       let hlsURL = URL(string: hls) {
                        resolution.candidates.append(
                            StreamCandidate(
                                url: hlsURL,
                                userAgent: pair.0.userAgent,
                                routeSource: routeSource,
                                streamKind: .hls))
                    }
                    if audioOnly, CookieAuth.isLoggedIn,
                       !isPrefetch {
                        // 256kbps形式がCookie認証の
                        // Music文脈で返るか診断だけ取る
                        let probeID = videoID
                        Task {
                            await Self.probeMusic256(
                                videoID: probeID)
                        }
                    }
                    if audioOnly {
                        // 診断は先頭候補（AAC）を見る。以前は
                        // 末尾のHLSを見てaudioOnlyFormat=falseと
                        // 出ていた
                        let candidate = resolution.candidates[0]
                        Settings.musicStreamDebug =
                            "結果=成功 client=\(routeSource.clientName)"
                            + " auth=\(routeSource.auth)"
                            + " kind=\(stream.kind)"
                            + " audioOnlyFormat="
                            + "\(candidate.audioOnlyFormat)"
                            + " prefetch=\(isPrefetch)"
                    }
                    return
                } catch is CancellationError {
                    return
                } catch let failure as AttemptFailure {
                    diags.append(failure.diag)
                } catch {
                    diags.append(AttemptDiag(
                        label: key, detail: error.localizedDescription))
                }
            }
        }

        // visitorDataはゲスト用を安定した1つ使い続ける。
        // 毎回変えると同一IPから大量の別visitorに見えて
        // bot判定されやすいため回さない
        _ = await ensureVisitorData()
        if Task.isCancelled { return resolution }
        await runCandidates(clients)
        if Task.isCancelled { return resolution }
        // メンバー限定等はゲストでUNPLAYABLEになるため、
        // ログイン中は認証付き候補も試す
        if resolution.candidates.isEmpty, loggedIn,
           resolution.info?.isUpcoming != true,
           diags.contains(where: {
               $0.playability == "UNPLAYABLE"
           }) {
            await runCandidates([(.visionOS, .oauth)])
        }
        if Task.isCancelled { return resolution }
        // Music AACの1MiB壁対策。VISIONOSのAAC URLは
        // visitorDataの割当（バケット）次第で、先頭約1MiB
        // だけ出て以降403になる個体がある（2026-12-18
        // Kaset実測: 新規visitor 6件中2件が全曲403、残りは
        // 全範囲206。HLSは全件正常）。potでは直らないため、
        // 末尾1バイトを実測して403ならvisitorDataを
        // 引き直して再解決する（最大3回、10分で最大4回）。
        // 通った個体だけを保存して使い続ける。それでも
        // 駄目なら元のAAC→HLS候補を残す
        if audioOnly,
           let first = resolution.candidates.first,
           first.audioOnlyFormat,
           let firstClient = first.routeSource?.clientName,
           firstClient == "VISIONOS",
           let total = first.contentLength,
           total > 1024 * 1024,
           // 良好と実測済みのvisitor（24時間以内）は
           // 毎曲probeしない。割当が変わる可能性に備え
           // 24時間で再実測する
           !Self.isKnownGoodVisitor(
               Settings.guestVisitorData)
               || first.routeSource?.auth != .guest {
            var probeStatus = await Self.probeMediaTail(
                candidate: first)
            if probeStatus == 200 || probeStatus == 206,
               first.routeSource?.auth == .guest {
                Self.rememberGoodVisitor(
                    Settings.guestVisitorData)
            } else if probeStatus == 403,
                      first.routeSource?.auth == .guest {
                Self.forgetGoodVisitor()
            }
            var rotations = 0
            let originalCandidates = resolution.candidates
            var attemptedFresh: Set<String> = []
            while probeStatus == 403, rotations < 3,
                  !Task.isCancelled,
                  Self.claimVisitorRotation() {
                rotations += 1
                let fresh =
                    await Self.fetchFreshGuestVisitorData()
                if fresh.isEmpty
                    || fresh == Settings.guestVisitorData
                    || attemptedFresh.contains(fresh) {
                    break
                }
                attemptedFresh.insert(fresh)
                resolution.candidates = []
                await runCandidates(
                    [(.visionOS, .guest)],
                    visitorDataOverride: fresh)
                guard let retry =
                        resolution.candidates.first,
                      retry.audioOnlyFormat else {
                    resolution.candidates =
                        originalCandidates
                    break
                }
                probeStatus = await Self.probeMediaTail(
                    candidate: retry)
                if probeStatus == 200
                    || probeStatus == 206 {
                    // 末尾まで取得できた個体だけを保存し、
                    // 以後の解決・データ取得でも使い続ける
                    Settings.guestVisitorData = fresh
                    Self.rememberGoodVisitor(fresh)
                    break
                }
                if probeStatus != 403 {
                    // 判定不能な個体は保存しない。候補自体は
                    // そのまま使い、失敗時はHLSへ落とす
                    break
                }
            }
            if probeStatus == 403 {
                // 引き直し全滅時は元のAAC→HLS候補へ戻す
                resolution.candidates = originalCandidates
            }
            Diag.record(
                Diag.token,
                "AAC末尾probe: status="
                    + "\(probeStatus.map(String.init) ?? "不明")"
                    + " visitor引き直し=\(rotations)回"
                    + " client="
                    + "\(resolution.candidates.first?.routeSource?.clientName ?? "不明")")
            if let candidate = resolution.candidates.first {
                Settings.musicStreamDebug +=
                    " probe="
                    + "\(probeStatus.map(String.init) ?? "不明")"
                    + " rotations=\(rotations)"
                    + " finalClient="
                    + "\(candidate.routeSource?.clientName ?? "不明")"
            }
        }
        if Task.isCancelled { return resolution }
        if !resolution.candidates.isEmpty {
            clearCooldown()
            resolution.timing = diags.map(\.line).joined(separator: " / ")
            recordResolveDiag(
                result: "成功", audioOnly: audioOnly,
                isPrefetch: isPrefetch,
                diags: diags)
            return resolution
        }

        // 圏外で全滅した時は診断文ではなく、メン限時と
        // 同じ形のオフライン注意文だけにする
        if diags.contains(where: { $0.isOfflineError }) {
            resolution.error = ResolveError.diagnostic(
                L("オフラインです") + "\n"
                + L("インターネット接続を確認してください"))
            recordResolveDiag(
                result: "オフライン", audioOnly: audioOnly,
                isPrefetch: isPrefetch, diags: diags)
            if audioOnly {
                recordMusicStreamFailure(
                    reason: "オフライン",
                    isPrefetch: isPrefetch, diags: diags)
            }
            resolution.timing =
                diags.map(\.line).joined(separator: " / ")
            return resolution
        }
        var lines = [L("再生できません"), Lf("診断: %@", "\(OAuth.diagnostic)")]
        lines.append(contentsOf: diags.map(\.line))
        if diags.contains(where: {
            $0.playability == "LOGIN_REQUIRED"
        }) {
            lines.append(L("bot判定のため、他の候補は試していません。"))
        }
        var startedCooldownMinutes: Int? = nil
        // bot判定で全滅したらクールダウン開始（再試行で悪化させない）
        if Settings.cooldownEnabled,
           diags.contains(where: { $0.playability == "LOGIN_REQUIRED" }) {
            let minutes = startCooldown()
            startedCooldownMinutes = minutes
            lines.append(Lf("bot判定のため、%@分間", "\(minutes)")
                         + L("playerリクエストを停止します。"))
        }
        if OAuth.lastRefreshError != nil {
            lines.append(L("ログインが無効な可能性があります。設定から再ログインしてください。"))
        } else if !loggedIn {
            lines.append(L("未ログインです。ログインすると再生できる場合があります。"))
        }
        resolution.error = ResolveError.diagnostic(
            lines.joined(separator: "\n"))
        var extra = "bot他候補試行=試さない（固定）"
        if let startedCooldownMinutes {
            extra += " クールダウン開始="
                + "\(startedCooldownMinutes)分"
        }
        recordResolveDiag(
            result: "失敗", audioOnly: audioOnly,
            isPrefetch: isPrefetch,
            diags: diags, extra: extra)
        if audioOnly {
            recordMusicStreamFailure(
                reason: "全候補失敗",
                isPrefetch: isPrefetch, diags: diags)
        }
        resolution.timing = diags.map(\.line).joined(separator: " / ")
        return resolution
    }

    /// playerリクエストの認証方式。
    /// PlaybackTrackingが保持するためprivateにしない
    enum PlayerAuth {
        case guest
        case oauth
        case cookie
        var label: String {
            switch self {
            case .guest: return L("ゲスト")
            case .oauth: return L("認証")
            case .cookie: return "Cookie"
            }
        }
    }

    private static func label(client: Client,
                              auth: PlayerAuth) -> String {
        "\(client.clientName)(\(auth.label))"
    }

    /// フォーマット情報から容量を推定する。contentLengthがあれば
    /// それを、無ければビットレート×長さで概算する。
    private static func estimatedBytes(_ format: [String: Any]) -> Int64? {
        if let text = format["contentLength"] as? String,
           let value = Int64(text), value > 0 {
            return value
        }
        if let value = format["contentLength"] as? Int, value > 0 {
            return Int64(value)
        }
        let bitrate = (format["bitrate"] as? Int) ?? 0
        let durationMs = Int((format["approxDurationMs"] as? String) ?? "") ?? 0
        guard bitrate > 0, durationMs > 0 else { return nil }
        return Int64(bitrate) * Int64(durationMs) / 8000
    }

    /// 形式のフレームレート。`fps`を優先し、無ければ
    /// qualityLabel（例: "1080p60"、"1080p60 HDR"）の
    /// 「高さp」の直後の数字から取る。取れなければnil
    private static func frameRate(_ format: [String: Any],
                                  height: Int) -> Int? {
        if let fps = format["fps"] as? Int, fps > 0 { return fps }
        if let fps = format["fps"] as? Double, fps > 0 {
            return Int(fps.rounded())
        }
        if let text = format["fps"] as? String,
           let fps = Int(text), fps > 0 { return fps }
        guard let label = format["qualityLabel"] as? String else {
            return nil
        }
        let prefix = "\(height)p"
        guard label.hasPrefix(prefix) else { return nil }
        let digits = label.dropFirst(prefix.count)
            .prefix { $0.isNumber }
        guard let fps = Int(digits), fps > 0 else { return nil }
        return fps
    }

    private static func qualityLabel(_ format: [String: Any]) -> String? {
        if let label = format["qualityLabel"] as? String, !label.isEmpty {
            return label
        }
        if let height = format["height"] as? Int, height > 0 {
            return "\(height)p"
        }
        return nil
    }

    private static func isPlayable(_ json: [String: Any]) -> Bool {
        let state = (json["playabilityStatus"]
            as? [String: Any])?["status"] as? String
        return state == nil || state == "OK"
    }

    /// 直近のダウンロード候補取得診断（候補ごとの
    /// client／HTTP／playability／形式なし理由）。
    /// Downloads側の最終結果記録へ埋め込むため保持する
    /// （Diag.downloadは1枠のため、取得失敗・検証の
    /// 記録で候補取得分が消えないようにする）。
    /// タイトル・動画IDは含めない
    private static let downloadDiagLock = NSLock()
    private static var downloadAttemptDiagStorage = ""

    static var lastDownloadAttemptDiag: String {
        downloadDiagLock.lock()
        defer { downloadDiagLock.unlock() }
        return downloadAttemptDiagStorage
    }

    /// 候補取得診断を保持し、Diag.downloadへも記録する
    private static func recordDownloadAttemptDiag(
        _ text: String) {
        downloadDiagLock.lock()
        downloadAttemptDiagStorage = text
        let combined = downloadAttemptDiagStorage
        downloadDiagLock.unlock()
        Diag.record(Diag.download, combined)
    }

    /// ダウンロード候補1件の要約（診断用。URLは含めない。
    /// Downloads側の最終結果記録でも使う）
    static func downloadCandidateSummary(
        _ candidate: StreamCandidate) -> String {
        let source = candidate.routeSource
        return "client=\(source?.clientName ?? "不明")"
            + " auth=\(source.map { "\($0.auth)" } ?? "不明")"
            + " kind=\(candidate.streamKind.map { "\($0)" } ?? "不明")"
            + " quality=\(candidate.qualityLabel ?? "不明")"
    }

    /// ダウンロード用プログレッシブ形式（音声+映像一体、平文URL）の候補一覧。
    /// 設定画質の優先itag（preferHighなら22、そうでなければ18）が
    /// 取れた時点で打ち切り、それ以降のplayerリクエストは送らない。
    /// 同じ応答内の非優先itagは追加リクエスト無しのフォールバックとして
    /// 保持する。非優先itagしか取れていない間は、優先itagを探して
    /// 次候補へ進む。候補はVISIONOSゲストのみ。
    /// bot判定が出たら止める（固定）。
    /// 止めた場合はbotStopped=trueで返す
    static func progressiveCandidates(videoID: String,
                                      preferHigh: Bool = true)
        async -> (candidates: [StreamCandidate], botStopped: Bool) {
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            recordDownloadAttemptDiag(
                "候補取得(progressive): 結果=クールダウン"
                    + " 残り約\(cooldown)分")
            return ([], false)
        }
        let attempts: [(Client, PlayerAuth)] =
            [(.visionOS, .guest)]
        let preferredItag = preferHigh ? 22 : 18
        let fallbackItag = preferHigh ? 18 : 22
        // 優先itagがまだ取れていない間に得た非優先itag候補。
        // 後段で優先itagが取れたら、その後ろへ回す
        var fallbackCandidates: [StreamCandidate] = []
        var botDetected = false
        // 候補ごとの結果（診断用。client／HTTP／
        // playability／形式なし理由）
        var attemptLines: [String] = []
        func recordAttempts(result: String,
                            candidates: [StreamCandidate]) {
            let summaries = candidates.map {
                downloadCandidateSummary($0)
            }.joined(separator: " / ")
            recordDownloadAttemptDiag(
                "候補取得(progressive): 結果=\(result)"
                    + " 候補数=\(candidates.count)"
                    + " bot判定=\(botDetected ? "有" : "無")"
                    + " 試行=[\(attemptLines.joined(separator: " / "))]"
                    + (summaries.isEmpty
                        ? "" : " 候補=[\(summaries)]"))
        }
        for (index, pair) in attempts.enumerated() {
            let (client, auth) = pair
            if Task.isCancelled {
                recordAttempts(result: "中断",
                               candidates: fallbackCandidates)
                return (fallbackCandidates, botDetected)
            }
            if index > 0, botDetected {
                if fallbackCandidates.isEmpty {
                    if Settings.cooldownEnabled {
                        startCooldown()
                    }
                } else {
                    clearCooldown()
                }
                attemptLines.append(
                    "bot判定後の他候補試行=試さない（固定）")
                recordAttempts(
                    result: fallbackCandidates.isEmpty
                        ? "候補なし" : "非優先itagのみ",
                    candidates: fallbackCandidates)
                return (fallbackCandidates, true)
            }

            let json: [String: Any]
            let routeSource: StreamCandidate.RouteSource
            var fetchedDiagLine = ""
            do {
                let fetched = try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth)
                json = fetched.json
                routeSource = StreamCandidate.RouteSource(
                    clientName: client.clientName,
                    auth: fetched.authApplied ? auth : .guest)
                if fetched.diag.playability == "LOGIN_REQUIRED" {
                    botDetected = true
                }
                fetchedDiagLine = fetched.diag.line
                    + " authApplied=\(fetched.authApplied)"
            } catch let failure as AttemptFailure {
                if failure.diag.playability == "LOGIN_REQUIRED" {
                    botDetected = true
                }
                attemptLines.append(failure.diag.line)
                continue
            } catch {
                attemptLines.append(
                    label(client: client, auth: auth)
                        + ": " + error.localizedDescription)
                continue
            }
            guard isPlayable(json) else {
                let state = (json["playabilityStatus"]
                    as? [String: Any])?["status"] as? String
                attemptLines.append(
                    fetchedDiagLine
                        + " 不採用=playability"
                        + "\(state ?? "不明")")
                continue
            }
            guard let streaming = json["streamingData"]
                    as? [String: Any] else {
                attemptLines.append(
                    fetchedDiagLine + " 形式なし=streamingData無し")
                continue
            }
            guard let formats = streaming["formats"]
                    as? [[String: Any]] else {
                attemptLines.append(
                    fetchedDiagLine
                        + " 形式なし=formats無し"
                        + "（adaptiveのみ等）")
                continue
            }
            // itag 22=720p / 18=360p。設定のダウンロード画質で優先順を変える。
            // playableでも対象itagの平文URLが無ければ成功扱いにしない
            func candidates(forItag itag: Int) -> [StreamCandidate] {
                var result: [StreamCandidate] = []
                for format in formats where (format["itag"] as? Int) == itag {
                    guard let urlText = format["url"] as? String,
                          let url = URL(string: urlText),
                          !result.contains(where: { $0.url == url })
                    else { continue }
                    result.append(StreamCandidate(
                        url: url, userAgent: client.userAgent,
                        routeSource: routeSource,
                        streamKind: .progressive,
                        qualityLabel: qualityLabel(format),
                        estimatedBytes: estimatedBytes(format)))
                }
                return result
            }
            let preferredCandidates = candidates(forItag: preferredItag)
            let responseFallbackCandidates =
                candidates(forItag: fallbackItag)
            if !preferredCandidates.isEmpty {
                // 優先itagが取れたら即返す。同じ応答内の非優先itagと、
                // それまでに集めたフォールバックは後ろへ回す。
                // 同じURLが重なる場合は優先側・同一応答側を残す
                let retainedFallbacks = fallbackCandidates.filter {
                    fallback in
                    !preferredCandidates.contains {
                        $0.url == fallback.url
                    } && !responseFallbackCandidates.contains {
                        $0.url == fallback.url
                    }
                }
                if botDetected { clearCooldown() }
                attemptLines.append(
                    fetchedDiagLine
                        + " 優先itag\(preferredItag)有")
                // bot判定が出ていた場合は、候補が取れていても
                // botStopped=trueで返す。候補ファイル取得に
                // 失敗した呼び出し側がadaptive取得でplayerを
                // 叩き直さないため
                let result = preferredCandidates
                    + responseFallbackCandidates
                    + retainedFallbacks
                recordAttempts(result: "優先itag取得",
                               candidates: result)
                return (result, botDetected)
            }
            if responseFallbackCandidates.isEmpty {
                let itags = formats.compactMap {
                    $0["itag"] as? Int
                }
                attemptLines.append(
                    fetchedDiagLine
                        + " 形式なし=対象itag"
                        + "(\(preferredItag)/\(fallbackItag))"
                        + "平文URL無し formats=\(formats.count)"
                        + " itags=\(itags)")
            } else {
                attemptLines.append(
                    fetchedDiagLine
                        + " 非優先itag\(fallbackItag)のみ")
            }
            for candidate in responseFallbackCandidates
            where !fallbackCandidates.contains(where: {
                $0.url == candidate.url
            }) {
                fallbackCandidates.append(candidate)
            }
        }
        // 最後の候補でbot判定になった場合や、確認後に全候補が
        // 失敗した場合もここへ来る。bot判定後はadaptive取得へ
        // 進ませず、候補が無ければクールダウンに入る。
        // 非優先itagフォールバックが取れていれば解除する
        if botDetected {
            if fallbackCandidates.isEmpty {
                if Settings.cooldownEnabled { startCooldown() }
            } else {
                clearCooldown()
            }
        }
        recordAttempts(
            result: fallbackCandidates.isEmpty
                ? "候補なし" : "非優先itagのみ",
            candidates: fallbackCandidates)
        return (fallbackCandidates, botDetected)
    }

    // MARK: - クライアント定義

    /// 定義はInnerTubeTransport.Profileへ集約済み。
    /// TVHTML5文脈のUA（PS4名乗り）もそちらが正で、
    /// ここは既存参照用の転送だけ残す
    private typealias Client = InnerTubeTransport.Profile

    // MARK: - 合流Taskのキャンセル応答

    /// 合流した共有Taskを待つ。呼び出し元がキャンセル
    /// されたら共有Taskの完了を待たずcancelledValueで
    /// 即座に戻る（共有Task自体は他の待ち手のために
    /// 止めない）。以前はtask.value直接待ちで、
    /// キャンセルしても取得完走まで目覚めなかった
    private final class CoalescedBox<T> {
        let lock = NSLock()
        var continuation: CheckedContinuation<T, Never>?
        var result: T?
        func resume(with value: T) {
            lock.lock()
            if result != nil {
                lock.unlock()
                return
            }
            result = value
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: value)
        }
    }

    private static func awaitCoalesced<T>(
        _ task: Task<T, Never>,
        cancelledValue: T) async -> T {
        if Task.isCancelled { return cancelledValue }
        let box = CoalescedBox<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation:
                    CheckedContinuation<T, Never>) in
                box.lock.lock()
                if let result = box.result {
                    box.lock.unlock()
                    continuation.resume(returning: result)
                    return
                }
                box.continuation = continuation
                box.lock.unlock()
                Task { box.resume(with: await task.value) }
            }
        } onCancel: {
            box.resume(with: cancelledValue)
        }
    }

    // MARK: - visitorData（ゲスト専用）

    private static let visitorFetchLock = NSLock()
    private static var visitorFetchTask:
        (id: UUID, task: Task<String, Never>)?
    private static var visitorFetchFailedAt: Date?

    /// ゲストvisitorDataを返す。無ければvisitor_idで
    /// 取得して保存する（同時取得は合流し、失敗時は
    /// 10分間再取得を止める）。bot判定後も回さない
    /// VM実測（2026-12-14）: WEB文脈で200、
    /// responseContextにvisitorData
    static func ensureVisitorData() async -> String {
        let existing = Settings.guestVisitorData
        if !existing.isEmpty { return existing }
        visitorFetchLock.lock()
        if let failedAt = visitorFetchFailedAt,
           Date().timeIntervalSince(failedAt) < 600 {
            let remaining = Int(ceil(
                600 - Date().timeIntervalSince(failedAt)))
            visitorFetchLock.unlock()
            Diag.record(
                Diag.token,
                "visitorData取得抑制中: context=guest"
                    + " 残り約\(remaining)秒"
                    + "（取得失敗後10分）")
            return ""
        }
        if let inFlight = visitorFetchTask {
            visitorFetchLock.unlock()
            let fetched = await awaitCoalesced(
                inFlight.task, cancelledValue: "")
            if fetched.isEmpty, !Task.isCancelled {
                Diag.record(
                    Diag.token,
                    "visitorData取得失敗: context=guest"
                        + "（10分抑制）")
            }
            return fetched
        }
        let id = UUID()
        // 後片付け（登録解除・失敗時刻）はTask自身が
        // 行う。所有者がキャンセルで先に離れても、
        // 失敗抑制が効かなくなることがない
        let task = Task<String, Never> {
            let fetched = await fetchVisitorData()
            visitorFetchLock.lock()
            if visitorFetchTask?.id == id {
                visitorFetchTask = nil
            }
            if fetched.isEmpty {
                visitorFetchFailedAt = Date()
            }
            visitorFetchLock.unlock()
            return fetched
        }
        visitorFetchTask = (id, task)
        visitorFetchLock.unlock()
        let fetched = await awaitCoalesced(
            task, cancelledValue: "")
        if fetched.isEmpty, !Task.isCancelled {
            Diag.record(
                Diag.token,
                "visitorData取得失敗: context=guest"
                    + "（10分抑制開始）")
        }
        return fetched
    }

    private static func fetchVisitorData(
        forceFresh: Bool = false) async -> String {
        guard let url = URL(string:
            "https://www.youtube.com/youtubei/v1/visitor_id")
        else { return "" }
        let request = InnerTubeTransport.makePost(
            url: url, profile: .web, body: [:],
            timeout: 10, includeUser: false)
        guard let fetched = try? await InnerTubeTransport
                .sendJSON(request),
              (fetched.response as? HTTPURLResponse)?
                .statusCode == 200,
              let visitor = (fetched.json?["responseContext"]
                as? [String: Any])?["visitorData"] as? String,
              !visitor.isEmpty else { return "" }
        if forceFresh {
            // 引き直し分は保存せず返す。通った個体だけを
            // 呼び出し側が保存する（駄目な個体で保存済みを
            // 上書きしない）
            return visitor
        }
        Settings.storeVisitorDataIfEmpty(visitor)
        return Settings.guestVisitorData
    }

    /// ゲストvisitorDataを新規に引き直す（保存はしない）。
    /// AAC末尾probeが403だった場合だけ呼ぶ
    private static func fetchFreshGuestVisitorData()
        async -> String {
        await fetchVisitorData(forceFresh: true)
    }

    /// visitor引き直しの予算。短時間に大量の別visitorに
    /// 見えるとbot判定が悪化するため、10分で最大4回まで
    private static let visitorRotationLock = NSLock()
    private static var visitorRotationAt: [Date] = []

    private static func claimVisitorRotation() -> Bool {
        visitorRotationLock.lock()
        defer { visitorRotationLock.unlock() }
        let cutoff = Date().addingTimeInterval(-600)
        visitorRotationAt = visitorRotationAt.filter {
            $0 > cutoff
        }
        guard visitorRotationAt.count < 4 else { return false }
        visitorRotationAt.append(Date())
        return true
    }

    // MARK: - AAC良好visitorの記憶

    /// 末尾probeを通ったvisitorの指紋と時刻。同じ
    /// visitorでは24時間probeを省略する（毎曲の
    /// Rangeリクエストと再生開始遅延を避けるため）。
    /// visitor自体は保存せず指紋だけ持つ
    private static let goodVisitorKey =
        "ytlite.aacGoodVisitorFingerprint"
    private static let goodVisitorAtKey =
        "ytlite.aacGoodVisitorAt"

    private static func visitorFingerprint(
        _ visitor: String) -> String {
        SHA256.hash(data: Data(visitor.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func isKnownGoodVisitor(
        _ visitor: String) -> Bool {
        guard !visitor.isEmpty else { return false }
        let defaults = UserDefaults.standard
        let at = defaults.double(forKey: goodVisitorAtKey)
        return Date().timeIntervalSince1970 - at
                < 24 * 3600
            && defaults.string(forKey: goodVisitorKey)
                == visitorFingerprint(visitor)
    }

    private static func rememberGoodVisitor(
        _ visitor: String) {
        guard !visitor.isEmpty else { return }
        let defaults = UserDefaults.standard
        defaults.set(visitorFingerprint(visitor),
                     forKey: goodVisitorKey)
        defaults.set(Date().timeIntervalSince1970,
                     forKey: goodVisitorAtKey)
    }

    private static func forgetGoodVisitor() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: goodVisitorKey)
        defaults.removeObject(forKey: goodVisitorAtKey)
    }

    /// 候補URLの末尾1バイトを取得できるか実測する。
    /// visitor割当が駄目な個体では先頭約1MiBだけ出て
    /// 以降403になるため、末尾probeで全長取得可否が
    /// 分かる。判定不能（通信エラー等）はnilで返し、
    /// 呼び出し側は候補をそのまま使う。応答ヘッダーで
    /// 即キャンセルし、Range無視の200でも全体を落とさない
    private static func probeMediaTail(
        candidate: StreamCandidate) async -> Int? {
        guard let total = candidate.contentLength,
              total > 1024 * 1024 else { return nil }
        var request = AppNetwork.request(url: candidate.url)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(candidate.userAgent,
                         forHTTPHeaderField: AppNetwork.userAgentHeader)
        request.setValue("bytes=\(total - 1)-\(total - 1)",
                         forHTTPHeaderField: "Range")
        // 共有probeセッション（接続再利用）。ヘッダーで
        // 即キャンセルする性質は旧自前delegateと同じ
        return await AppNetwork.probeStatus(request: request)
    }

    // MARK: - player 取得

    /// cpn（client playback nonce）: 公式クライアントが再生ごとに送る
    /// 16文字のランダム文字列。視聴記録のplayback/watchtimeでも
    /// 同じcpnを使い回すため、プレーヤー側からも生成できるようにする
    static func makeCPN() -> String {
        let alphabet = Array(
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var generator = SystemRandomNumberGenerator()
        return String((0..<16).map { _ in
            alphabet[Int(generator.next()
                % UInt64(alphabet.count))]
        })
    }

    // MARK: - 視聴記録（サーバー履歴）

    private static func parsePlaybackTracking(
        _ json: [String: Any],
        auth: PlayerAuth = .guest) -> PlaybackTracking? {
        guard let tracking = json["playbackTracking"] as? [String: Any]
        else { return nil }
        func baseURL(_ key: String) -> URL? {
            guard let node = tracking[key] as? [String: Any],
                  let text = node["baseUrl"] as? String,
                  let url = URL(string: text),
                  // OAuth Bearerを付けて送るため、想定外
                  // ホストへトークンが漏れないよう検証する
                  url.scheme == "https",
                  let host = url.host?.lowercased(),
                  host == "youtube.com"
                      || host.hasSuffix(".youtube.com")
            else { return nil }
            return url
        }
        let result = PlaybackTracking(
            playbackURL: baseURL("videostatsPlaybackUrl"),
            watchtimeURL: baseURL("videostatsWatchtimeUrl"),
            auth: auth)
        return result.playbackURL == nil && result.watchtimeURL == nil
            ? nil : result
    }

    /// tracking取得失敗の内訳。URL自体は出さず、キーと
    /// URLの有無・形式数だけを分けて残す
    /// （「tracking無し」だけでは、応答にplaybackTracking
    /// 自体が無いのか、watchtimeだけあるのか分からないため）
    private static func playbackTrackingDiag(
        _ json: [String: Any]) -> String {
        let streaming = json["streamingData"] as? [String: Any]
        let formatCount =
            ((streaming?["formats"] as? [Any])?.count ?? 0)
            + ((streaming?["adaptiveFormats"] as? [Any])?.count ?? 0)
        guard let tracking = json["playbackTracking"]
                as? [String: Any] else {
            let presence = json["playbackTracking"] == nil
                ? "無" : "形式違い"
            return "trackingキー=\(presence)"
                + " playback=無 watchtime=無"
                + " 形式=\(formatCount)"
        }
        func urlState(_ key: String) -> String {
            guard let node = tracking[key] else { return "キー無" }
            guard let dict = node as? [String: Any] else {
                return "形式違い"
            }
            guard let text = dict["baseUrl"] as? String else {
                return "URL無"
            }
            return URL(string: text) == nil ? "URL不正" : "有"
        }
        let sortedKeys = tracking.keys.sorted()
        let shownKeys = sortedKeys.prefix(12)
            .joined(separator: ",")
        let keySuffix = sortedKeys.count > 12
            ? ",…+\(sortedKeys.count - 12)" : ""
        return "trackingキー=有[\(shownKeys)\(keySuffix)]"
            + " playback=\(urlState("videostatsPlaybackUrl"))"
            + " watchtime=\(urlState("videostatsWatchtimeUrl"))"
            + " 形式=\(formatCount)"
    }

    /// サーバー履歴用のtrackingをTVHTML5＋OAuthのplayer応答
    /// から取る。再生自体はVISIONOSゲストのままで、履歴送信
    /// だけアカウント束縛のURLを使う（BoomTube方式）。
    /// 未ログインではサーバー履歴を送らない。TV取得はPS4 UA＋
    /// signatureTimestamp付き（fetchPlayerJSON参照）。
    /// 再生開始後（2秒視聴確認後）に裏で1回だけ呼ぶ想定で、
    /// 再生開始は止めない。botクールダウン中は叩かない
    static func authenticatedTracking(
        videoID: String) async -> PlaybackTracking? {
        // tracking取得の段階を診断へ残す（送信HTTPは
        // Player側担当が記録するため、ここは取得段階まで。
        // 失敗時は呼び出し側が送信しない）
        guard Settings.serverHistoryEnabled else {
            Diag.record(
                Diag.history,
                "tracking取得: 設定OFF（サーバー履歴OFF）")
            return nil
        }
        guard OAuth.isLoggedIn || CookieAuth.isLoggedIn else {
            Diag.record(
                Diag.history,
                "tracking取得: 未ログイン"
                    + "（サーバー履歴は送信しない）")
            return nil
        }
        let cooldown = cooldownRemainingMinutes
        guard cooldown == 0 else {
            Diag.record(
                Diag.history,
                "tracking取得: クールダウン中"
                    + " 残り約\(cooldown)分"
                    + "（サーバー履歴は送信しない）")
            return nil
        }
        if Task.isCancelled { return nil }
        // Cookie→TVの順で試す
        var attempts: [(Client, PlayerAuth)] = []
        if CookieAuth.isLoggedIn {
            attempts.append((.webData, .cookie))
        }
        if OAuth.isLoggedIn {
            attempts.append((.tv, .oauth))
        }
        var lastFailure: (String, Bool)?
        for (client, auth) in attempts {
            if let tracking = await trackingAttempt(
                    videoID: videoID, client: client,
                    auth: auth,
                    failure: &lastFailure) {
                return tracking
            }
            if Task.isCancelled { return nil }
        }
        return finishTrackingFailure(
            attemptLine: lastFailure?.0 ?? "試行なし",
            botDetected: lastFailure?.1 ?? false)
    }

    private static func trackingAttempt(
        videoID: String, client: Client, auth: PlayerAuth,
        failure: inout (String, Bool)?)
        async -> PlaybackTracking? {
        var attemptLine: String
        var botDetected = false
        do {
            let fetched = try await fetchPlayerJSON(
                videoID: videoID, client: client, auth: auth,
                minInterval: 2.0)
            if fetched.diag.playability == "LOGIN_REQUIRED" {
                botDetected = true
            }
            guard fetched.authApplied else {
                attemptLine = fetched.diag.line
                    + " authApplied=false"
                    + "（ゲスト扱いのため不使用）"
                failure = (attemptLine, botDetected)
                return nil
            }
            // LOGIN_REQUIREDはbot判定でゲスト同等なので使わない。
            // 一方TV＋OAuthは形式が取れずUNPLAYABLEでも、
            // 認証付き応答のplaybackTracking自体はアカウント
            // 束縛で返るため、履歴用途ではUNPLAYABLEでも使う
            // （再生候補としては使わない）
            let state = (fetched.json["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            guard state == nil || state == "OK"
                    || state == "UNPLAYABLE" else {
                attemptLine = fetched.diag.line
                    + " authApplied=true"
                    + " 不採用=playability"
                    + "\(state ?? "不明")"
                    + " " + playbackTrackingDiag(fetched.json)
                failure = (attemptLine, botDetected)
                return nil
            }
            if let tracking = parsePlaybackTracking(
                    fetched.json, auth: auth),
               tracking.playbackURL != nil {
                // UNPLAYABLEでのtracking採用だけではbot
                // クールダウンを解除しない（再生可否とは別）
                if state == nil || state == "OK" {
                    clearCooldown()
                }
                Diag.record(
                    Diag.history,
                    "tracking取得成功: \(fetched.diag.line)"
                        + " authApplied=true"
                        + (state == "UNPLAYABLE"
                            ? " UNPLAYABLEでもtracking採用" : "")
                        + " watchtimeURL="
                        + "\(tracking.watchtimeURL != nil)"
                        + "（ゲストtrackingは使わない）")
                return tracking
            }
            attemptLine = fetched.diag.line
                + " authApplied=true"
                + " " + playbackTrackingDiag(fetched.json)
        } catch let failure as AttemptFailure {
            if failure.diag.playability == "LOGIN_REQUIRED" {
                botDetected = true
            }
            attemptLine = failure.diag.line
        } catch {
            if Task.isCancelled { return nil }
            attemptLine = label(client: client, auth: auth)
                + ": " + error.localizedDescription
        }
        failure = (attemptLine, botDetected)
        return nil
    }

    private static func finishTrackingFailure(
        attemptLine: String,
        botDetected: Bool) -> PlaybackTracking? {
        var startedCooldownMinutes: Int? = nil
        if botDetected, Settings.cooldownEnabled {
            startedCooldownMinutes = startCooldown()
        }
        Diag.record(
            Diag.history,
            "tracking取得失敗: bot判定="
                + "\(botDetected ? "有" : "無")"
                + " 試行=[\(attemptLine)]"
                + (startedCooldownMinutes.map {
                    " クールダウン開始=\($0)分"
                  } ?? "")
                + "（サーバー履歴は送信しない）")
        return nil
    }

    /// 視聴記録を1回送る。isWatchtime=false は再生開始の記録
    /// （履歴に載る）、true は視聴位置の記録（途中までの進捗）。
    /// TVHTML5＋OAuth応答のtrackingだけを、TV文脈＋Bearerで
    /// 送る。ゲスト応答のURLは送信しない。
    /// 失敗しても再生には影響させない（呼び出し側は結果を見ない）
    static func reportWatchHistory(tracking: PlaybackTracking,
                                   cpn: String,
                                   currentTime: Double,
                                   segmentStart: Double,
                                   isWatchtime: Bool,
                                   isFinal: Bool) async {
        guard Settings.serverHistoryEnabled,
              tracking.auth == .oauth || tracking.auth == .cookie,
              tracking.auth == .cookie
                ? CookieAuth.isLoggedIn : OAuth.isLoggedIn,
              let base = isWatchtime ? tracking.watchtimeURL
                  : tracking.playbackURL
        else { return }
        // s.youtube.com は www.youtube.com へ寄せる（Playlet方式。
        // 認証ヘッダーのoriginと揃える）
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        // 送信直前にもホストを検証する（OAuth付与前）
        guard base.scheme == "https",
              let host = base.host?.lowercased(),
              host == "youtube.com"
                  || host.hasSuffix(".youtube.com")
        else { return }
        if components?.host == "s.youtube.com" {
            components?.host = "www.youtube.com"
        }
        var items = (components?.queryItems ?? []).filter {
            !["ver", "cpn", "cmt", "st", "et", "final", "c", "cver", "cbrver"]
                .contains($0.name)
        }
        let timeText = String(format: "%.3f", max(currentTime, 0))
        items.append(URLQueryItem(name: "ver", value: "2"))
        items.append(URLQueryItem(name: "cpn", value: cpn))
        items.append(URLQueryItem(name: "cmt", value: timeText))
        if isWatchtime {
            items.append(URLQueryItem(
                name: "st",
                value: String(format: "%.3f", max(segmentStart, 0))))
            items.append(URLQueryItem(name: "et", value: timeText))
        }
        if isFinal {
            items.append(URLQueryItem(name: "final", value: "1"))
        }
        components?.queryItems = items
        guard let url = components?.url else { return }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if tracking.auth == .cookie {
            CookieAuth.apply(to: &request)
        } else {
            guard await Auth.applyOAuth(to: &request)
            else { return }
        }
        let client = tracking.auth == .cookie
            ? Client.webData : Client.tv
        InnerTubeTransport.applyClientHeaders(
            to: &request, profile: client)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // クライアント文脈はTVに合わせる。元のURLの
        // c=VISIONOS のままだと認証と文脈が食い違う
        appendClientParams(&components, client: client)
        if let finalURL = components?.url {
            request.url = finalURL
        }
        _ = try? await AppNetwork.data(for: request)
    }

    private static func appendClientParams(
        _ components: inout URLComponents?, client: Client) {
        // 元URLにc/cver/cbrverが残っていると同名パラメータが
        // 重複し、どちらが効くか不明で認証文脈と食い違う
        // 可能性があるため、既存分を消してから付け直す
        var items = (components?.queryItems ?? []).filter {
            !["c", "cver", "cbrver"].contains($0.name)
        }
        items.append(URLQueryItem(name: "c", value: client.clientName))
        items.append(URLQueryItem(name: "cver", value: client.clientVersion))
        items.append(URLQueryItem(name: "cbrver", value: client.clientVersion))
        components?.queryItems = items
    }

    // MARK: - signatureTimestamp（履歴用TV）

    /// サーバー履歴用のTVHTML5＋OAuth取得に
    /// playbackContext.contentPlaybackContext.signatureTimestamp
    /// （現在のWebプレーヤーの版を表すsts）を付ける
    /// （Playlet／BoomTube方式）。値はホームページのytcfg
    /// （"STS":数値）から取る。ホーム取得は重いため12時間
    /// キャッシュし、履歴用TV取得へ実際に到達した時だけ
    /// 取得する（通常のVISIONOSゲスト再生では追加
    /// リクエストは発生しない）。取得失敗時は10分間
    /// 再取得を止め、古いキャッシュがあればそれを使う
    /// （無ければsts無しで従来通り送る）
    private static let signatureTimestampKey =
        "ytlite.webSignatureTimestamp"
    private static let signatureTimestampAtKey =
        "ytlite.webSignatureTimestampAt"
    private static let signatureTimestampLock = NSLock()
    private static var signatureTimestampTask:
        (id: UUID, task: Task<Int?, Never>)?
    private static var signatureTimestampFailedAt: Date?

    private static func signatureTimestamp() async -> Int? {
        let defaults = UserDefaults.standard
        let cached = defaults.integer(
            forKey: signatureTimestampKey)
        let cachedAt = defaults.double(
            forKey: signatureTimestampAtKey)
        let stale: Int? = cached > 0 ? cached : nil
        if let stale,
           Date().timeIntervalSince1970 - cachedAt < 12 * 3600 {
            return stale
        }
        signatureTimestampLock.lock()
        if let failedAt = signatureTimestampFailedAt,
           Date().timeIntervalSince(failedAt) < 600 {
            signatureTimestampLock.unlock()
            return stale
        }
        if let entry = signatureTimestampTask {
            signatureTimestampLock.unlock()
            return await awaitCoalesced(
                entry.task, cancelledValue: nil) ?? stale
        }
        let taskID = UUID()
        // 後片付けはTask自身が行う（所有者がキャンセルで
        // 先に離れても失敗抑制が効くように）
        let task = Task<Int?, Never> {
            let fetched = await fetchSignatureTimestamp()
            signatureTimestampLock.lock()
            if signatureTimestampTask?.id == taskID {
                signatureTimestampTask = nil
            }
            if fetched == nil {
                signatureTimestampFailedAt = Date()
            }
            signatureTimestampLock.unlock()
            return fetched
        }
        signatureTimestampTask = (id: taskID, task: task)
        signatureTimestampLock.unlock()
        return await awaitCoalesced(
            task, cancelledValue: nil) ?? stale
    }

    private static func fetchSignatureTimestamp()
        async -> Int? {
        guard let url = URL(
            string: "https://www.youtube.com/?hl=ja&gl=JP")
        else { return nil }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Client.web.userAgent,
                         forHTTPHeaderField: AppNetwork.userAgentHeader)
        request.setValue("ja-JP,ja;q=0.9",
                         forHTTPHeaderField: "Accept-Language")
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        guard let (data, response) = try? await AppNetwork.data(
                for: request, maxBytes: 8 * 1024 * 1024),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8)
        else { return nil }
        for pattern in ["\"STS\"\\s*:\\s*([0-9]{5,})",
                        "\"signatureTimestamp\"\\s*:\\s*([0-9]{5,})"] {
            guard let regex = try? NSRegularExpression(
                    pattern: pattern),
                  let match = regex.firstMatch(
                    in: html,
                    range: NSRange(
                        location: 0,
                        length: (html as NSString).length)),
                  match.numberOfRanges > 1,
                  let value = Int((html as NSString).substring(
                    with: match.range(at: 1))),
                  value > 0
            else { continue }
            let defaults = UserDefaults.standard
            defaults.set(value, forKey: signatureTimestampKey)
            defaults.set(Date().timeIntervalSince1970,
                         forKey: signatureTimestampAtKey)
            return value
        }
        return nil
    }

    /// 256kbps（Premium）形式の有無だけを
    /// WEB_REMIX＋Cookieで確認する診断
    private static func probeMusic256(
        videoID: String) async {
        do {
            let (json, diag, _) = try await fetchPlayerJSON(
                videoID: videoID, client: .webRemix,
                auth: .cookie, minInterval: 2.0)
            let adaptive = ((json["streamingData"]
                as? [String: Any])?["adaptiveFormats"]
                as? [[String: Any]]) ?? []
            let audio = adaptive.filter {
                (($0["mimeType"] as? String) ?? "")
                    .hasPrefix("audio/")
            }
            let summary = audio.map { format in
                let itag = (format["itag"] as? Int)
                    .map(String.init) ?? "?"
                let rate = ((format["bitrate"] as? Int)
                    ?? (format["averageBitrate"] as? Int)
                    ?? 0) / 1000
                let url = format["url"] as? String
                return "[\(itag) \(rate)kbps url="
                    + (url == nil ? "無" : "有") + "]"
            }.joined(separator: " ")
            let status = (json["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            Diag.record(
                Diag.musicFormats,
                "256確認: status=\(status ?? diag.playability ?? "?") "
                    + summary)
        } catch {
            Diag.record(
                Diag.musicFormats,
                "256確認: 失敗 \(error.localizedDescription)")
        }
    }

    private static func fetchPlayerJSON(
        videoID: String, client: Client, auth: PlayerAuth,
        retriedAfterRefresh: Bool = false,
        minInterval: TimeInterval = 0.8,
        restartedAfterAccountChange: Bool = false,
        visitorDataOverride: String? = nil
    ) async throws -> (json: [String: Any], diag: AttemptDiag,
                       authApplied: Bool) {
        try Task.checkCancellation()
        var diag = AttemptDiag(
            label: label(client: client, auth: auth))
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else {
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        // リクエスト生成はvisitorData・sts確定後にtransportで
        // 行う。認証ヘッダー自体は送信直前に付ける。ここでは
        // アカウント切替検知用にログイン状態だけ控える
        let loginScope = auth == .oauth ? Auth.loginScope : ""
        func accountChanged() -> Bool {
            auth == .oauth && Auth.loginScope != loginScope
        }
        var authApplied = (auth == .oauth && OAuth.isLoggedIn)
            || (auth == .cookie && CookieAuth.isLoggedIn)
        try Task.checkCancellation()
        // visitorDataはゲスト候補だけにゲスト用を付ける。
        // TV＋OAuthはvisitorDataを混ぜるとセッション不整合に
        // なるため従来通り外す（InnerTubeData側も同じ）
        let visitorData: String
        if let visitorDataOverride, auth == .guest {
            // AAC probe403で引き直した個体。保存済みは
            // 通った場合だけ呼び出し側が置き換える
            visitorData = visitorDataOverride
        } else if client == .tv || auth == .cookie {
            // TV文脈とCookie認証にはvisitorDataを付けない
            // （失敗時にゲスト用を混ぜない）
            visitorData = ""
        } else {
            visitorData = await ensureVisitorData()
            try Task.checkCancellation()
        }
        // signatureTimestamp（sts）はサーバー履歴用
        // TVHTML5＋OAuth取得だけに付ける。sts取得の
        // ホームページには認証を付けない。visitorDataも
        // 上の分岐通り付けない。stsが取れなければ付けずに
        // 送る（従来通り）
        var signatureTimestamp: Int? = nil
        if client == .tv, auth == .oauth, authApplied {
            signatureTimestamp = await Self.signatureTimestamp()
            try Task.checkCancellation()
            diag.requestShape = "UA=PS4 sts="
                + (signatureTimestamp == nil ? "無" : "有")
        }
        // 待ちの間にアカウントが変わっていたら、旧アカウント
        // 前提で送らず作り直す（1回だけ）
        if accountChanged() {
            if !restartedAfterAccountChange {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: retriedAfterRefresh,
                    minInterval: minInterval,
                    restartedAfterAccountChange: true,
                    visitorDataOverride: visitorDataOverride)
            }
            diag.detail = L("アカウント切替のため中止")
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }

        var contentPlaybackContext: [String: Any] = [
            "html5Preference": "HTML5_PREF_WANTS",
        ]
        if let signatureTimestamp {
            contentPlaybackContext["signatureTimestamp"] =
                signatureTimestamp
        }
        let body: [String: Any] = [
            "videoId": videoID,
            // 公式クライアントは再生ごとにcpn（client playback nonce）を
            // 送る。欠けていると非公式リクエストとして目立ちやすい。
            "cpn": Self.makeCPN(),
            "playbackContext": [
                "contentPlaybackContext": contentPlaybackContext
            ],
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        // 既定60秒だと詰まった時に候補切替まで長く待つため
        // playerは10秒。context・visitorData対・圧縮ヘッダーは
        // transportが付ける
        var request = InnerTubeTransport.makePost(
            url: url, profile: client, body: body,
            visitorData: visitorData.isEmpty ? nil : visitorData,
            timeout: 10)
        // サムネイル等の通常取得より優先させる（再生開始の要）
        request.networkServiceType = .responsiveData

        // レート制限: 直前のplayerリクエストから間隔を空ける
        let fetchStart = Date()
        try await waitForPlayerSlot(minInterval: minInterval)
        if accountChanged() {
            if !restartedAfterAccountChange {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: retriedAfterRefresh,
                    minInterval: minInterval,
                    restartedAfterAccountChange: true,
                    visitorDataOverride: visitorDataOverride)
            }
            diag.detail = L("アカウント切替のため中止")
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        // 認証は送信直前に付ける（.oauth候補はTV文脈固定で
        // Bearerだけを付け、更新失敗時はゲスト扱いにする）
        switch auth {
        case .guest:
            authApplied = false
        case .oauth:
            authApplied = await Auth.applyOAuth(
                to: &request, forceRefresh: retriedAfterRefresh)
            if !authApplied {
                diag.detail = L("トークン取得失敗（ゲスト扱い）")
            }
        case .cookie:
            authApplied = CookieAuth.isLoggedIn
            if authApplied {
                CookieAuth.apply(
                    to: &request,
                    origin: client == .webRemix
                        ? "https://music.youtube.com"
                        : Auth.origin)
            } else {
                diag.detail = "Cookie未ログイン（ゲスト扱い）"
            }
        }
        try Task.checkCancellation()
        // 解決開始時の確認だけでは、レート制限ゲートや
        // トークン更新を待つ間に始まったクールダウンを
        // すり抜けて送信してしまう。送信直前に再確認し、
        // クールダウン中なら送らずにbot判定として返す
        // （呼び出し側の固定停止・診断にそのまま乗る）
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            diag.playability = "LOGIN_REQUIRED"
            diag.detail = "bot判定のためクールダウン中"
                + "（あと約\(cooldown)分）"
            throw AttemptFailure(
                diag: diag, resolveError: .noStream)
        }
        let response: URLResponse
        let json: [String: Any]?
        do {
            (_, response, json) = try await InnerTubeTransport
                .sendJSON(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            diag.detail = error.localizedDescription
            if let urlError = error as? URLError {
                switch urlError.code {
                case .notConnectedToInternet,
                     .dataNotAllowed,
                     .internationalRoamingOff,
                     .networkConnectionLost:
                    diag.isOfflineError = true
                default:
                    break
                }
            }
            throw AttemptFailure(
                diag: diag, resolveError: .network(error.localizedDescription))
        }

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
            try Task.checkCancellation()
            if auth == .oauth, authApplied, !retriedAfterRefresh,
               httpStatus == 401 || httpStatus == 403 {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: true,
                    minInterval: minInterval,
                    restartedAfterAccountChange:
                        restartedAfterAccountChange)
            }
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? "HTTP \(httpStatus)"
            if diag.detail.isEmpty { diag.detail = message }
            throw AttemptFailure(diag: diag, resolveError: .network(message))
        }
        guard let json else {
            diag.detail = L("応答がJSONでない")
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        // 応答のvisitorDataはゲスト用へ、空の場合のみ保存する。
        // TV＋OAuth応答では保存しない
        if client != .tv, visitorDataOverride == nil,
           let visitor = (json["responseContext"]
               as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(visitor)
        }
        diag.detail = (diag.detail.isEmpty ? "" : diag.detail + " ")
            + String(format: L("%.2f秒"), Date().timeIntervalSince(fetchStart))
        return (json, diag, authApplied)
    }

    /// 音声のみ形式の実長（秒）。形式のapproxDurationMsを
    /// 最優先し、無ければURLのdur、videoDetailsの
    /// lengthSecondsの順で拾う（取れなければnil）
    private static func expectedDuration(
        from json: [String: Any], format: [String: Any],
        url: URL) -> Double? {
        if let ms = Int((format["approxDurationMs"] as? String) ?? "")
            ?? (format["approxDurationMs"] as? Int), ms > 0 {
            return Double(ms) / 1000
        }
        if let components = URLComponents(
            url: url, resolvingAgainstBaseURL: false),
           let dur = components.queryItems?
               .first(where: { $0.name == "dur" })?.value,
           let seconds = Double(dur), seconds > 0 {
            return seconds
        }
        if let details = json["videoDetails"] as? [String: Any],
           let seconds = Int((details["lengthSeconds"] as? String) ?? "")
               ?? (details["lengthSeconds"] as? Int), seconds > 0 {
            return Double(seconds)
        }
        return nil
    }

    /// 形式の全体長（contentLength）。推定ではなく
    /// サーバー申告の実値だけを返す
    private static func contentLength(
        of format: [String: Any]) -> Int64? {
        if let text = format["contentLength"] as? String,
           let value = Int64(text), value > 0 {
            return value
        }
        if let value = format["contentLength"] as? Int,
           value > 0 {
            return Int64(value)
        }
        return nil
    }

    /// Music再生解決で返ってきた音声形式の一覧を診断へ
    /// 記録する（itag・bitrate・mime・平文URL有無と、
    /// 実際に選んだ形式）。256kbps形式が応答に含まれるか
    /// 実機で切り分けるため、再生に使えないaudio/webm
    /// （Opus）や平文URLの無い形式も含めて全部出す。
    /// タイトル・動画ID・URL値は含めない
    private static func recordMusicAudioFormats(
        adaptive: [[String: Any]],
        selectedURL: String?) {
        func intValue(_ format: [String: Any],
                      _ key: String) -> Int? {
            if let value = format[key] as? Int {
                return value
            }
            if let text = format[key] as? String {
                return Int(text)
            }
            return nil
        }
        func bitrate(_ format: [String: Any]) -> Int {
            intValue(format, "bitrate")
                ?? intValue(format, "averageBitrate") ?? 0
        }
        let audioFormats = adaptive.filter {
            (($0["mimeType"] as? String) ?? "")
                .hasPrefix("audio/")
        }.sorted {
            if bitrate($0) != bitrate($1) {
                return bitrate($0) < bitrate($1)
            }
            return (intValue($0, "itag") ?? 0)
                < (intValue($1, "itag") ?? 0)
        }
        guard !audioFormats.isEmpty else {
            Diag.record(Diag.musicFormats, "音声形式なし")
            return
        }
        let lines = audioFormats.map { format -> String in
            let itag = intValue(format, "itag")
                .map(String.init) ?? "不明"
            let rate = bitrate(format)
            let rateText = rate > 0
                ? "\(Int((Double(rate) / 1000).rounded()))kbps"
                : "不明"
            let mime = (format["mimeType"] as? String)
                ?? "不明"
            let urlText = format["url"] as? String
            var line = "[itag=\(itag) bitrate=\(rateText)"
                + " mime=\(mime)"
                + " url=\(urlText == nil ? "無" : "有")"
            if let urlText, urlText == selectedURL {
                line += " 選択"
            }
            line += "]"
            return line
        }
        Diag.record(
            Diag.musicFormats,
            "\(audioFormats.count)件 "
                + lines.joined(separator: " "))
    }

    /// audioOnlyFormatはadaptiveFormatsの音声のみ形式を
    /// 選んだ場合だけtrue（Musicキャッシュ保存の判定用）。
    /// expectedDurationはその形式の実長（長さ2倍誤認の補正用）
    private static func streamURL(from json: [String: Any],
                                  diag: AttemptDiag,
                                  audioOnly: Bool = false) throws
        -> (url: URL, audioOnlyFormat: Bool,
            expectedDuration: Double?,
            kind: StreamCandidate.StreamKind,
            contentLength: Int64?) {
        // Music解決では、再生可否で落ちる応答も含めて
        // 音声形式一覧を先に診断へ残す（選択が決まったら
        // 下で選択印付きに上書きする）
        if audioOnly {
            let adaptive = ((json["streamingData"]
                as? [String: Any])?["adaptiveFormats"]
                as? [[String: Any]]) ?? []
            recordMusicAudioFormats(
                adaptive: adaptive, selectedURL: nil)
        }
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
            failureDiag.detail = L("streamingData無し")
            throw AttemptFailure(diag: failureDiag, resolveError: .noStream)
        }

        // Music再生は音声のみ形式を最優先する。AVPlayerで
        // 再生できるaudio/mp4（AAC）だけを対象にし、
        // audio/webm（Opus）は除外する。平文URLが無い応答では
        // 下の通常候補（HLS／プログレッシブ）へ落として、
        // 少なくとも再生は止めない
        if audioOnly,
           let adaptive = streaming["adaptiveFormats"]
               as? [[String: Any]] {
            // 設定の音質上限（kbps、0=最高）以下で最も高い形式。
            // bitrate表記は129kbps等と少しずれるため15%の余裕を見る。
            // 上限以下の形式が無ければ最も低い形式で再生を止めない
            func audioBitrate(_ format: [String: Any]) -> Int {
                (format["bitrate"] as? Int)
                    ?? (format["averageBitrate"] as? Int) ?? 0
            }
            let formats = adaptive.filter {
                let mime = ($0["mimeType"] as? String) ?? ""
                return mime.hasPrefix("audio/mp4")
                    && $0["url"] is String
            }.sorted { audioBitrate($0) < audioBitrate($1) }
            let capKbps = Settings.musicAudioQualityKbps
            let audio = capKbps > 0
                ? (formats.last {
                       audioBitrate($0) <= capKbps * 1150
                   } ?? formats.first)
                : formats.last
            if let audio,
               let urlText = audio["url"] as? String,
               let audioURL = URL(string: urlText) {
                recordMusicAudioFormats(
                    adaptive: adaptive, selectedURL: urlText)
                return (audioURL, true,
                        expectedDuration(from: json, format: audio,
                                         url: audioURL),
                        .audioOnly,
                        contentLength(of: audio))
            }
        }

        // HLS（ライブ・通常動画ともマニフェストで返る）
        if let hls = streaming["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hls) {
            return (hlsURL, false, nil, .hls, nil)
        }

        // プログレッシブ形式（音声+映像一体）。signatureCipher のものは使えない。
        if let formats = streaming["formats"] as? [[String: Any]] {
            // itag 22 (720p) を優先、次に 18 (360p)
            for preferred in [22, 18] {
                for format in formats where (format["itag"] as? Int) == preferred {
                    if let urlText = format["url"] as? String,
                       let streamURL = URL(string: urlText) {
                        return (streamURL, false, nil, .progressive,
                                contentLength(of: format))
                    }
                }
            }
            // それ以外の平文URL形式
            for format in formats {
                if let urlText = format["url"] as? String,
                   let streamURL = URL(string: urlText) {
                    return (streamURL, false, nil, .progressive,
                            contentLength(of: format))
                }
            }
        }

        var failureDiag = diag
        failureDiag.detail = streaming["dashManifestUrl"] != nil
            ? L("DASHのみ（AVPlayer不可）") : L("平文URL形式無し")
        throw AttemptFailure(diag: failureDiag, resolveError: .noStream)
    }

    // MARK: - 再生メタ情報（画質・字幕・プレミア）

    struct QualityOption: Identifiable, Hashable {
        var height: Int
        /// SDR形式の最高ビットレート（bps）
        var bitrate: Int
        /// フレームレート（取れた場合のみ）。画質選択で
        /// 「1080p60」のように表示する
        var fps: Int? = nil
        /// 同じ高さで再生可能なHDR形式（AV1・PQ/HLG・
        /// 平文URL）の最高ビットレート（bps）。無ければnil
        var hdrBitrate: Int? = nil
        /// 動画自体がこの高さでHDR対応か（VP9.2等の
        /// 再生不可形式も含む）。画質選択の「・HDR」は
        /// HDRトグルの状態ではなくこれで決める
        var isHDRSupported: Bool = false
        var id: Int { height }
        var label: String {
            if let fps, fps > 0 { return "\(height)p\(fps)" }
            return "\(height)p"
        }

        /// 画質選択の行表示。例: "1080p60・7.5Mbps・HDR"
        /// （「・HDR」は動画がその高さでHDR対応なら
        /// トグルの状態によらず付く。ビットレートは
        /// hdr=true＝HDR再生が有効な時だけHDR形式の値）
        func listLabel(hdr: Bool) -> String {
            var parts = [label]
            if let text = Self.bitrateText(effectiveBitrate(hdr: hdr)) {
                parts.append(text)
            }
            if isHDRSupported || hdrBitrate != nil {
                parts.append("HDR")
            }
            return parts.joined(separator: "・")
        }

        /// 画質選択の右端に出す推定通信量。例: "56 MB/分"。
        /// 映像ビットレートからの換算で、音声分は含まない
        func dataPerMinuteLabel(hdr: Bool) -> String? {
            let rate = effectiveBitrate(hdr: hdr)
            guard rate > 0 else { return nil }
            let megabytes = Double(rate) * 60 / 8 / 1_000_000
            let text: String
            if megabytes >= 10 {
                text = String(format: "%.0f", megabytes)
            } else {
                let formatted = String(format: "%.1f", megabytes)
                text = formatted.hasSuffix(".0")
                    ? String(formatted.dropLast(2)) : formatted
            }
            return Lf("%@ MB/分", text)
        }

        private func effectiveBitrate(hdr: Bool) -> Int {
            if hdr, let hdrBitrate { return hdrBitrate }
            return bitrate
        }

        private static func bitrateText(_ bitrate: Int) -> String? {
            guard bitrate > 0 else { return nil }
            if bitrate >= 1_000_000 {
                let mbps = Double(bitrate) / 1_000_000
                let text = String(format: "%.1f", mbps)
                let trimmed = text.hasSuffix(".0")
                    ? String(text.dropLast(2)) : text
                return "\(trimmed)Mbps"
            }
            return "\(bitrate / 1000)kbps"
        }
    }

    struct CaptionTrackInfo: Identifiable, Hashable {
        var languageCode: String
        var name: String
        var baseURL: URL
        var isAutoGenerated: Bool
        var id: String { languageCode + (isAutoGenerated ? ".asr" : "") }
        var label: String { isAutoGenerated ? Lf("%@（自動生成）", "\(name)") : name }
    }

    /// adaptiveFormatsの音声トラック（複数音声の吹き替え等）。
    /// 再生自体はHLS側の音声レンディション切替で行い、
    /// こちらは表示名（「日本語（オリジナル）」等）の
    /// 言語コード引き当てに使う
    struct AudioTrackInfo: Identifiable, Hashable {
        var id: String
        var displayName: String
        var isDefault: Bool
        var languageCode: String {
            String(id.split(separator: ".").first ?? "")
        }
    }

    struct PlaybackInfo {
        var qualities: [QualityOption] = []
        var captionTracks: [CaptionTrackInfo] = []
        var audioTracks: [AudioTrackInfo] = []
        var isLive: Bool = false
        var isUpcoming: Bool = false
        var premiereDate: Date? = nil
    }

    /// サーバー名末尾の自動生成表記を剥がす。表示側labelが
    /// 1回だけ付けるため、残すと「英語（自動生成）（自動生成）」
    /// のように重複する
    private static func strippedCaptionName(_ name: String) -> String {
        var result = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let pattern =
            "\\s*[（(]\\s*(自動生成|auto[-\\s]?generated)\\s*[）)]\\s*$"
        if let range = result.range(
            of: pattern,
            options: [.regularExpression, .caseInsensitive]) {
            result.removeSubrange(range)
            result = result.trimmingCharacters(
                in: .whitespacesAndNewlines)
        }
        return result.isEmpty ? name : result
    }

    private static func parsePlaybackInfo(_ json: [String: Any]) -> PlaybackInfo {
        var info = PlaybackInfo()
        if let details = json["videoDetails"] as? [String: Any] {
            info.isLive = (details["isLive"] as? Bool) ?? false
            info.isUpcoming = (details["isUpcoming"] as? Bool) ?? false
        }
        if let status = json["playabilityStatus"] as? [String: Any] {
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
            // 複数音声（吹き替え等）の表示名を言語ごとに拾う。
            // 同じトラックが音質違いで複数形式に付くためIDで重複除去
            var seenAudioTrackIDs = Set<String>()
            for format in adaptive {
                guard let track = format["audioTrack"]
                        as? [String: Any],
                      let id = track["id"] as? String,
                      !id.isEmpty,
                      seenAudioTrackIDs.insert(id).inserted
                else { continue }
                info.audioTracks.append(AudioTrackInfo(
                    id: id,
                    displayName: (track["displayName"] as? String)
                        ?? "",
                    isDefault: (track["audioIsDefault"] as? Bool)
                        ?? false))
            }
            // 高さごとにSDR最高ビットレートと、再生可能な
            // HDR形式（AV1・PQ/HLG・平文URL。同じ条件）の最高ビットレートを分けて持つ。
            // VP9.2等の再生不可HDR形式はビットレートには
            // 入れないが、動画のHDR対応有無としては記録する
            // （HLS variantのVIDEO-RANGE相当を、既に取得済みの
            // adaptiveFormatsのcolorInfo／qualityLabelで判定）
            var bestByHeight: [Int: QualityOption] = [:]
            for format in adaptive {
                guard let height = format["height"] as? Int, height > 0,
                      let mime = format["mimeType"] as? String,
                      mime.hasPrefix("video/") else { continue }
                let bitrate = (format["bitrate"] as? Int)
                    ?? (format["averageBitrate"] as? Int) ?? 0
                let fps = frameRate(format, height: height)
                let transfer = (((format["colorInfo"]
                    as? [String: Any])?["transferCharacteristics"]
                    as? String) ?? "").uppercased()
                let isHDR = transfer.contains("2084")
                    || transfer.contains("B67")
                    || transfer.contains("HLG")
                    || ((format["qualityLabel"] as? String) ?? "")
                        .contains("HDR")
                let isPlayableHDR = isHDR
                    && mime.hasPrefix("video/mp4")
                    && mime.contains("av01")
                    && format["url"] is String
                guard bitrate > 0, !isHDR || isPlayableHDR else {
                    // ビットレート対象外の形式（VP9.2等の再生不可
                    // HDR含む）からはfpsとHDR対応有無だけ補う
                    var best = bestByHeight[height]
                        ?? QualityOption(height: height, bitrate: 0)
                    if best.fps == nil { best.fps = fps }
                    if isHDR { best.isHDRSupported = true }
                    bestByHeight[height] = best
                    continue
                }
                var option = bestByHeight[height]
                    ?? QualityOption(height: height, bitrate: 0)
                if isHDR { option.isHDRSupported = true }
                if isPlayableHDR {
                    if bitrate > (option.hdrBitrate ?? 0) {
                        option.hdrBitrate = bitrate
                        if let fps { option.fps = fps }
                    }
                } else if bitrate > option.bitrate {
                    option.bitrate = bitrate
                    if let fps { option.fps = fps }
                }
                if option.fps == nil { option.fps = fps }
                bestByHeight[height] = option
            }
            // 再生不可HDR形式だけの高さは選択行にしない
            // （HDR対応の記録用に作った仮項目を除く）
            info.qualities = bestByHeight.values
                .filter { $0.bitrate > 0 || $0.hdrBitrate != nil }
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
                let isAuto = (track["kind"] as? String) == "asr"
                info.captionTracks.append(CaptionTrackInfo(
                    languageCode: lang,
                    name: isAuto ? strippedCaptionName(name) : name,
                    baseURL: url,
                    isAutoGenerated: isAuto))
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

    /// 成功した字幕キューのセッション内キャッシュと
    /// 取得中タスクの集約。字幕の付け外し・歌詞取得の
    /// 重なりで同じtimedtextを取り直さないため。
    /// 失敗（空）はキャッシュせず、次回取り直す。
    /// キーは動画ID＋言語＋自動生成有無。CaptionTrackInfoに
    /// videoIDが無いためbaseURLのvパラメータから取り、
    /// 取れなければ署名等の揮発パラメータを除いたURL形で代用する
    private static let captionCacheLock = NSLock()
    private static var captionCache: [String: [CaptionCue]] = [:]
    private static var captionCacheOrder: [String] = []
    private static var captionInFlight:
        [String: Task<[CaptionCue], Never>] = [:]

    private static func captionCacheKey(
        track: CaptionTrackInfo) -> String {
        let suffix = "|lang=\(track.languageCode)"
            + "|auto=\(track.isAutoGenerated)"
        let components = URLComponents(
            url: track.baseURL, resolvingAgainstBaseURL: false)
        if let videoID = components?.queryItems?
            .first(where: { $0.name == "v" })?.value,
           !videoID.isEmpty {
            return "v=\(videoID)" + suffix
        }
        // 署名・期限・IP等は取得のたびに変わり得るため除く。
        // 残り（lang／kind等）で別トラックと区別する
        let volatile: Set<String> = [
            "signature", "sig", "expire", "ip", "ipbits",
            "sparams", "fmt", "ei", "opi",
        ]
        let kept = (components?.queryItems ?? [])
            .filter { !volatile.contains($0.name) }
            .map { "\($0.name)=\($0.value ?? "")" }
            .sorted()
            .joined(separator: "&")
        let base = (components?.scheme ?? "") + "://"
            + (components?.host ?? "")
            + (components?.path ?? "")
        return base + "?" + kept + suffix
    }

    static func captionCues(track: CaptionTrackInfo)
        async -> [CaptionCue] {
        let key = captionCacheKey(track: track)
        captionCacheLock.lock()
        if let cached = captionCache[key] {
            // LRU: 使ったものを最近使用へ移す
            // （FIFOだと頻繁に使う字幕が先に落ちる）
            captionCacheOrder.removeAll { $0 == key }
            captionCacheOrder.append(key)
            captionCacheLock.unlock()
            return cached
        }
        if let inFlight = captionInFlight[key] {
            captionCacheLock.unlock()
            return await awaitCoalesced(
                inFlight, cancelledValue: [])
        }
        // 集約用タスクは呼び出し側のキャンセルで止めない
        // （合流した側まで空にならないため）。後片付けと
        // キャッシュ保存はTask自身が行う（所有者が
        // キャンセルで先に離れても保存されるように）
        let task = Task<[CaptionCue], Never> {
            let cues = await fetchCaptionCues(track: track)
            captionCacheLock.lock()
            captionInFlight[key] = nil
            if !cues.isEmpty {
                captionCacheOrder.removeAll { $0 == key }
                captionCacheOrder.append(key)
                captionCache[key] = cues
                // セッション内でも際限なく溜めない
                while captionCacheOrder.count > 32 {
                    let oldest =
                        captionCacheOrder.removeFirst()
                    captionCache[oldest] = nil
                }
            }
            captionCacheLock.unlock()
            return cues
        }
        captionInFlight[key] = task
        captionCacheLock.unlock()
        return await awaitCoalesced(
            task, cancelledValue: [])
    }

    /// timedtext（json3形式）を取得して字幕キューにする。
    /// 成否を診断へ記録する（HTTP／空／形状違い／成功件数。
    /// baseURLは動画IDを含むため記録せず、言語と
    /// 自動生成かどうかだけを残す）
    private static func fetchCaptionCues(
        track: CaptionTrackInfo) async -> [CaptionCue] {
        let trackLabel = "lang=\(track.languageCode)"
            + " auto=\(track.isAutoGenerated)"
        var components = URLComponents(url: track.baseURL, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        items.removeAll { $0.name == "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "json3"))
        components?.queryItems = items
        guard let url = components?.url else {
            Diag.record(
                Diag.subtitle,
                "字幕取得失敗: \(trackLabel) 理由=URL作成失敗")
            return []
        }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval =
            InnerTubeTransport.defaultTimeout
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.data(
                for: request, maxBytes: 8 * 1024 * 1024)
        } catch {
            // キャンセル（動画切替等）は取得失敗として
            // 記録せず、直前の実結果を残す
            if error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                return []
            }
            Diag.record(
                Diag.subtitle,
                "字幕取得失敗: \(trackLabel) 理由=通信エラー"
                    + " \(error.localizedDescription)")
            return []
        }
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        let httpLabel = httpStatus.map { "HTTP\($0)" } ?? "HTTP不明"
        guard let json = (try? JSONSerialization.jsonObject(
                with: data)) as? [String: Any] else {
            Diag.record(
                Diag.subtitle,
                "字幕取得失敗: \(trackLabel) \(httpLabel)"
                    + " 理由=JSON形状違い"
                    + "（オブジェクトでない） bytes=\(data.count)")
            return []
        }
        guard let events = json["events"] as? [[String: Any]] else {
            let keys = json.keys.sorted().prefix(8)
                .joined(separator: ",")
            Diag.record(
                Diag.subtitle,
                "字幕取得失敗: \(trackLabel) \(httpLabel)"
                    + " 理由=events無し／形状違い"
                    + " keys=[\(keys)] bytes=\(data.count)")
            return []
        }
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
        if cues.isEmpty {
            Diag.record(
                Diag.subtitle,
                "字幕取得失敗: \(trackLabel) \(httpLabel)"
                    + " 理由="
                    + (events.isEmpty
                        ? "events空"
                        : "有効キュー無し"
                            + "（segs／本文なし）")
                    + " events=\(events.count) cues=0"
                    + " bytes=\(data.count)")
        } else {
            Diag.record(
                Diag.subtitle,
                "字幕取得成功: \(trackLabel) \(httpLabel)"
                    + " cues=\(cues.count)"
                    + " events=\(events.count)"
                    + " bytes=\(data.count)")
        }
        return cues.sorted { $0.start < $1.start }
    }
}
