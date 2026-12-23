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


    /// 再生候補を優先順に全部返す（プレーヤー側で失敗したら次を試す）。
    /// IOS（HLS）→ ANDROID_VR（bot判定に強い）→ ANDROID の順。
    /// クライアント版が古くなると 400 FAILED_PRECONDITION で全滅するので、
    /// 版数は定期的に上げること（2026-12-14 実測で IOS 20.10.4 / ANDROID 20.10.38 が通った）。
    struct StreamCandidate {
        /// 候補URLがどの形式として選ばれたか。統計の再生経路表示で
        /// URL文字列から推測せず、候補生成時点で確定させる
        enum StreamKind {
            case hls
            case progressive
            case audioOnly
            case av1Composition
            case adaptive
        }

        /// この候補を返したplayer応答の解決元。統計表示用で、
        /// 再生候補の選択や取得経路には影響しない
        struct RouteSource {
            var clientName: String
            /// 実際に適用できた認証方式。CookieにSAPISIDが無い等で
            /// 認証を付けられなかった場合はゲストになる
            var auth: PlayerAuth
            /// playerリクエストへ実際に付けたコンテンツ束縛
            /// PO Tokenの生成文脈。付けていない場合はnil
            var contentPoTokenContext: PoTokenGenerator.Context?
        }

        let url: URL
        let userAgent: String
        var routeSource: RouteSource? = nil
        var streamKind: StreamKind? = nil
        /// GVS（googlevideo取得）用セッション束縛PO Token。
        /// 取得できた候補ではストリームURLへ &pot= で付与する。
        var gvsPoToken: String? = nil
        /// GVS PO Tokenを発行する文脈。Cookie候補のURLへ
        /// ゲスト文脈のトークンを付けないよう、候補の認証方式に
        /// 合わせて保持する（合成経路で後から発行する場合も同じ）
        var gvsPoTokenContext: PoTokenGenerator.Context = .guest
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
        /// 合成経路のローダーと同じ時間換算（約25秒分）で
        /// 決めるため、最初の要求の前から持つ
        var contentLength: Int64? = nil
        /// HDR再生候補（adaptiveFormatsのAV1 10bit映像のみ形式）。
        /// urlは映像、hdrAudioURLは合成するAAC音声のみ形式。
        /// HDRはまずこの映像+音声をアプリ側で合成して再生し、
        /// 失敗したらHLS内のVP9.2 HDR variant経路へ落とす
        var hdrAudioURL: URL? = nil
        var hdrHeight: Int? = nil
        var hdrLabel: String? = nil
        /// 合成候補の映像／音声形式の全体長（contentLength）。
        /// googlevideoの範囲要求には時間換算で約60秒分の
        /// 上限があり（VM実測2026-12-20、動画2Zhv7SjAKeg:
        /// 音声130kbpsは1MB=約62秒分まで206・1.1MBから403、
        /// 映像1080p60 HDRは44MB=約60秒分まで206・
        /// 45MBから403）、固定8MB区切りだと音声側が
        /// 約490秒分になって403で失敗し、HDRが再生されず
        /// SDRへ落ちていた。取得を時間換算で区切るため、
        /// 最初の要求の前から全体長が要る
        var hdrVideoContentLength: Int64? = nil
        var hdrAudioContentLength: Int64? = nil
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
        /// HLSマスターからavc1 SDR variantだけを残して
        /// 再生する候補の高さ上限（コーデック優先=
        /// avc1優先、1080p以下SDRのみ）。nil=通常候補。
        /// 絞り込みはVP9候補と同じくプロキシローダーが
        /// マスター取得時に行い、avc1 variantが無ければ
        /// 取得失敗にして従来HLS候補へ落とす
        var avc1HLSMaxHeight: Int? = nil
        var isAVC1HLS: Bool { avc1HLSMaxHeight != nil }
        /// マスター絞り込みが要るため必ずプロキシ経由に
        /// なるHLS候補か
        var isFilteredHLS: Bool { isVP9HLS || isAVC1HLS }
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
        /// HDR再生候補（AV1映像+AAC音声、高さ降順）。
        /// 成功したplayer応答から追加通信なしで抜く
        var hdrCandidates: [StreamCandidate] = []
        /// SDR再生候補（AV1映像+AAC音声、高さ降順）。
        /// 1080p超はHLS内の1440p/2160p variantがVP9のみで
        /// AVPlayerが無視し、H.264は1080pまでしか無いため、
        /// 2160p等を選んでもHLS経路では1080p止まりになる。
        /// 1080p以下はコーデック優先=VP9／AV1優先の時に
        /// VP9 HLSの受け皿として使う。HDRと同じ
        /// adaptiveFormatsのAV1+AAC合成で再生するための候補
        var sdrHighCandidates: [StreamCandidate] = []
    }

    // MARK: - botフラグ悪化防止（クールダウン）

    /// LOGIN_REQUIRED（bot判定）が出たら、しばらくplayerリクエストを
    /// 止める。再試行を繰り返すとフラグが長引くため。
    private static let cooldownKey = "ytlite.playerCooldownUntil"
    private static let cooldownStreakKey = "ytlite.playerCooldownStreak"
    private static let cooldownMinutes = 30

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

    private static func clearCooldown() {
        UserDefaults.standard.removeObject(forKey: cooldownKey)
        UserDefaults.standard.removeObject(forKey: cooldownStreakKey)
    }

    /// bot判定後に他候補を試すかのユーザー判断を動画ごとに
    /// 短時間共有する。再生本体で「試さない」と選んだ直後に
    /// サーバー履歴tracking取得が確認なしで追加playerを
    /// 叩かないため。「試す」の場合も、同じ動画のtrackingで
    /// 確認を出し直さない。非対話解決で自動的に止めた場合は
    /// ユーザー判断ではないため記録しない
    private static let botDecisionLock = NSLock()
    private static var botDecisions:
        [String: (approved: Bool, at: Date)] = [:]

    private static func recordBotDecision(videoID: String,
                                          approved: Bool) {
        botDecisionLock.lock()
        let cutoff = Date().addingTimeInterval(-600)
        botDecisions = botDecisions.filter { $0.value.at > cutoff }
        botDecisions[videoID] = (approved, Date())
        botDecisionLock.unlock()
    }

    private static func recentBotDecision(videoID: String) -> Bool? {
        botDecisionLock.lock()
        defer { botDecisionLock.unlock() }
        guard let decision = botDecisions[videoID],
              Date().timeIntervalSince(decision.at) < 600
        else { return nil }
        return decision.approved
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
    }
    private static var playerGateWaiters: [PlayerGateWaiter] = []
    private static var playerGateSequence = 0

    /// 未来時刻の枠を先に予約する方式だと、先読みが予約した
    /// 枠の後ろへ後から来た対話再生が並んでしまう。待ち行列
    /// 方式にし、送信可能になった時点で優先度の高い待ち手
    /// （同優先度では先着）から送る。キャンセルされた待ち手は
    /// 行列から外すため、送らなかった予約が後続を遅らせない
    private static func waitForPlayerSlot(minInterval: TimeInterval) async throws {
        // 切替・先読み取消し後は枠を予約せず、後続候補も送らない
        try Task.checkCancellation()
        let minInterval = Settings.rateLimitEnabled ? minInterval : 0
        let priority = minInterval <= 0.3 ? 2
            : (minInterval < 2.0 ? 1 : 0)
        let id = UUID()
        gateLock.lock()
        playerGateSequence += 1
        let sequence = playerGateSequence
        playerGateWaiters.append(PlayerGateWaiter(
            id: id, priority: priority,
            sequence: sequence,
            minInterval: minInterval))
        gateLock.unlock()
        do {
            while true {
                try Task.checkCancellation()
                gateLock.lock()
                let now = Date()
                let blockedByOther = playerGateWaiters.contains {
                    $0.id != id
                        && ($0.priority > priority
                            || ($0.priority == priority
                                && $0.sequence < sequence))
                }
                let earliest = lastPlayerRequestAt
                    .addingTimeInterval(minInterval)
                if !blockedByOther, now >= earliest {
                    playerGateWaiters.removeAll { $0.id == id }
                    lastPlayerRequestAt = now
                    gateLock.unlock()
                    return
                }
                gateLock.unlock()
                let wait = blockedByOther
                    ? 0.02
                    : min(max(earliest.timeIntervalSinceNow, 0.005),
                          0.05)
                try await Task.sleep(
                    nanoseconds: UInt64(wait * 1_000_000_000))
            }
        } catch {
            gateLock.lock()
            playerGateWaiters.removeAll { $0.id == id }
            gateLock.unlock()
            throw CancellationError()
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
        interactive: Bool, diags: [AttemptDiag],
        extra: String = "") {
        let bot = diags.contains {
            $0.playability == "LOGIN_REQUIRED"
        }
        let lines = diags.map(\.line).joined(separator: " / ")
        Diag.record(
            Diag.resolve,
            "結果=\(result) audioOnly=\(audioOnly)"
                + " prefetch=\(isPrefetch)"
                + " interactive=\(interactive)"
                + " bot判定=\(bot ? "有" : "無")"
                + " 候補=[\(lines.isEmpty ? "なし" : lines)]"
                + (extra.isEmpty ? "" : " " + extra))
    }

    /// Music再生候補診断の失敗記録。以前は解決成功時だけ
    /// 書かれて古い成功が残っていたため、Music解決失敗時も
    /// 失敗として上書きする（タイトル・動画IDは含めない）
    private static func recordMusicStreamFailure(
        reason: String, isPrefetch: Bool,
        diags: [AttemptDiag]) async {
        let bot = diags.contains {
            $0.playability == "LOGIN_REQUIRED"
        }
        let lines = diags.map(\.line).joined(separator: " / ")
        let guestMint = await PoTokenGenerator.shared
            .lastDiagnostic(context: .guest)
        let cookieMint = await PoTokenGenerator.shared
            .lastDiagnostic(context: .cookie)
        Settings.musicStreamDebug =
            "結果=失敗 理由=\(reason)"
            + " prefetch=\(isPrefetch)"
            + " bot判定=\(bot ? "有" : "無")"
            + " poEnabled=\(Settings.poTokenEnabled)"
            + " mintGuest=\(guestMint)"
            + " mintCookie=\(cookieMint)"
            + " 候補=[\(lines.isEmpty ? "なし" : lines)]"
    }

    /// audioOnly=true はMusic再生用。adaptiveFormatsの
    /// 音声のみ形式（audio/mp4）を選び、映像を取得しない。
    /// 音声形式が無い応答（ライブ等）では通常候補へ落とす。
    /// interactive=true（ユーザーが再生を始めた解決）では、
    /// bot判定（LOGIN_REQUIRED）後に他の候補へ進む前に確認を出す。
    /// 先読み・キャッシュ保存等の非対話解決では確認を出さず、
    /// bot判定の時点で他候補を試さずに止める（判定悪化防止）
    static func resolvePlayback(videoID: String,
                                isPrefetch: Bool = false,
                                audioOnly: Bool = false,
                                interactive: Bool = false)
        async -> PlaybackResolution {
        var resolution = PlaybackResolution()
        // クールダウン中はplayerリクエストを一切送らない
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            resolution.error = ResolveError.diagnostic(
                L("再生できません\n診断: bot判定のためクールダウン中")
                + Lf("（あと約%@分playerリクエストを停止）\n", "\(cooldown)")
                + L("フラグが解けるまで待つか、回線を変えてください。"))
            recordResolveDiag(
                result: "クールダウン", audioOnly: audioOnly,
                isPrefetch: isPrefetch, interactive: interactive,
                diags: [], extra: "残り約\(cooldown)分")
            if audioOnly {
                await recordMusicStreamFailure(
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
        // UNPLAYABLE・形式0件で、n/signature復号なしでは使えないため
        // （2026-12-22実機）。デバイスコードログイン自体と、
        // サーバー履歴用tracking取得（authenticatedTracking）は残す。
        // Cookie認証はWEB文脈+SAPISIDHASH（yt-dlp系で最も確実とされる経路）。
        // VISIONOSゲストを先頭に。Cookie(WEB文脈)は通常動画だと
        // DASH/暗号化形式しか返らず平文ストリームが取れないことが多く、
        // 先頭に置くと毎回1リクエスト＋レート制限待ちを浪費して
        // 再生開始が遅れていた。bot判定時のフォールバックとして2番目に置く
        var wave1: [(Client, PlayerAuth)] = [(.visionOS, .guest)]
        if Auth.hasCookieAuth { wave1.append((.web, .cookie)) }
        var diags: [AttemptDiag] = []
        var tried = Set<String>()
        /// ゲスト文脈GVS用セッション束縛PO Tokenの並行発行
        /// （player取得と重ねる）。Cookie文脈はアカウント汚染を
        /// 減らすため事前発行せず、WEB＋Cookie候補へ実際に
        /// 到達した時点（fetchPlayerJSON内）でのみ発行する
        var gvsMintTask: Task<String?, Never>? = nil
        // 解決を離れたら並行発行の待ちも止める。発行本体は
        // PoTokenGenerator側で裏継続し、完了分はキャッシュされる
        defer { gvsMintTask?.cancel() }
        // bot判定後の他候補試行の確認状態。この解決の中で
        // 一度「試す」と答えたら残り候補は確認なしで進み、
        // 「試さない」（非対話解決含む）なら以降は試さない
        var botFallbackApproved = false
        var botFallbackDeclined = false
        func mayProceedAfterBot() async -> Bool {
            if botFallbackApproved { return true }
            if botFallbackDeclined { return false }
            guard interactive else {
                botFallbackDeclined = true
                return false
            }
            let approved = await BotFallbackConfirmationCenter
                .shared.request()
            if !Task.isCancelled {
                recordBotDecision(videoID: videoID,
                                  approved: approved)
            }
            if approved {
                botFallbackApproved = true
            } else {
                botFallbackDeclined = true
            }
            return approved
        }

        /// 候補を1つずつ試し、成功したら即終了する
        func runWave(_ wave: [(Client, PlayerAuth)],
                     collectInfo: Bool,
                     guestPoToken: String? = nil,
                     cookiePoToken: String? = nil,
                     gvsPoToken: String? = nil) async {
            for pair in wave {
                if Task.isCancelled { return }
                if !resolution.candidates.isEmpty { return }
                // Web(BotGuard)生成のPO Tokenはプラットフォーム束縛で、
                // IOS/ANDROID系クライアントには使えない（yt-dlp PO Token
                // Guide）。無効なattestationを付けると逆効果になり得るため、
                // 本来のWEB（Cookie）と、Web系に近いVISIONOSゲストにだけ
                // 付ける。生成文脈も候補に合わせる。VISIONOSゲストへは
                // 未ログインWebView、WEB＋Cookieへは保存済みCookieを
                // 入れたログイン状態のWebViewで発行したトークンだけを
                // 渡す（食い違う文脈のトークンは付けない）。
                // WEB＋CookieはvisitorData・sts等と合わせて
                // 公式WEBのplayerリクエストの形に揃える（fetchPlayerJSON。
                // cookiePoTokenが無ければそちらでCookie文脈から発行する）
                let effectivePoToken: String?
                if pair.1 == .guest, pair.0 == .visionOS {
                    effectivePoToken = guestPoToken
                } else if pair.1 == .cookie, pair.0 == .web {
                    effectivePoToken = cookiePoToken
                } else {
                    effectivePoToken = nil
                }
                let key = label(client: pair.0, auth: pair.1,
                                poToken: effectivePoToken != nil)
                if tried.contains(key) { continue }
                // bot判定が出た後の他候補は、確認なしでは試さない。
                // 最後の候補でbot判定なら次が無いので確認も出ない
                if !tried.isEmpty,
                   diags.contains(where: {
                       $0.playability == "LOGIN_REQUIRED"
                   }),
                   !(await mayProceedAfterBot()) {
                    return
                }
                if Task.isCancelled { return }
                tried.insert(key)
                do {
                    let (json, diag, authApplied,
                         contentPoTokenContext) =
                        try await fetchPlayerJSON(
                            videoID: videoID, client: pair.0,
                            auth: pair.1,
                            poToken: effectivePoToken,
                            poTokenContext: pair.1 == .cookie
                                ? .cookie : .guest,
                            minInterval: isPrefetch ? 2.0 : 0.3)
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
                    if collectInfo, resolution.info == nil {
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
                    // 場合だけその方式にし、コンテンツPOは
                    // fetchPlayerJSONが実際に付けた文脈だけを持つ
                    // （WEB＋Cookieの内部発行もここへ反映される）
                    let routeSource = StreamCandidate.RouteSource(
                        clientName: pair.0.clientName,
                        auth: authApplied ? pair.1 : .guest,
                        contentPoTokenContext: contentPoTokenContext)
                    // GVSトークンの生成文脈と識別子（visitorData）は
                    // 実際に認証が付いたかどうかで決める。Cookie
                    // 保存済みでもSAPISIDが無くゲスト扱いなら
                    // ゲスト文脈＋ゲストvisitorData
                    let gvsContext: PoTokenGenerator.Context =
                        authApplied && pair.1 == .cookie
                        ? .cookie : .guest
                    let initialGvsPoToken =
                        gvsContext == .cookie ? nil : gvsPoToken
                    if !audioOnly, resolution.hdrCandidates.isEmpty {
                        resolution.hdrCandidates = hdrCandidates(
                            from: json,
                            userAgent: pair.0.userAgent,
                            gvsPoToken: initialGvsPoToken,
                            gvsPoTokenContext: gvsContext,
                            routeSource: routeSource)
                    }
                    if !audioOnly, resolution.sdrHighCandidates.isEmpty {
                        resolution.sdrHighCandidates = hdrCandidates(
                            from: json,
                            userAgent: pair.0.userAgent,
                            gvsPoToken: initialGvsPoToken,
                            gvsPoTokenContext: gvsContext,
                            hdr: false,
                            routeSource: routeSource)
                    }
                    resolution.candidates.append(StreamCandidate(
                        url: stream.url, userAgent: pair.0.userAgent,
                        routeSource: routeSource,
                        streamKind: stream.kind,
                        gvsPoToken: initialGvsPoToken,
                        gvsPoTokenContext: gvsContext,
                        audioOnlyFormat: stream.audioOnlyFormat,
                        expectedDuration: stream.expectedDuration,
                        contentLength: stream.contentLength))
                    // GVS用セッション束縛PO Tokenはplayerリクエストと
                    // 並行して発行中（gvsMintTask）。HDR／2160p等の
                    // 合成経路はトークン無しだと先頭約60秒分しか
                    // 取得できず403でSDRへ落ちるため、その候補が
                    // 使われ得る場合だけ発行完了まで待つ。
                    // HLSだけの再生は待たず、発行済みキャッシュが
                    // あればそれだけ受け取る（開始を止めない）
                    // ゲスト文脈は解決時点でGVS発行完了を待たず、
                    // 発行済みキャッシュだけ受け取る。HDR候補が
                    // あるだけで最大10秒待つ形だとHDR開始が
                    // 10秒超になる（実機報告）。VP9 HLS／従来HLSは
                    // トークン無しで開始でき、AV1合成へ落ちた
                    // 場合はmakeHDRItem側で発行を待つ。Cookie文脈
                    // だけは事前発行が無いため、下で採用後に
                    // 最大1秒だけ発行を待つ
                    // 例外はMusic音声（audioOnlyの非HLS候補）。
                    // 直接取得のURLはアイテム作成時に固定され、
                    // 後から発行が終わっても付け直せないため、
                    // トークン無しだと先頭約60秒分で取得が止まって
                    // 無音になる。候補確定後・アイテム作成前に
                    // 発行完了を最大6秒待つ（抑制中でも試みる）。
                    // 通常動画・ショートは従来通り待たない
                    var mintedToken: String? = nil
                    if initialGvsPoToken == nil {
                        if audioOnly, stream.kind != .hls {
                            // コンテンツPO発行と同じセッションで
                            // 直列のため、6秒だと発行待ちの列で
                            // 期限切れになりpot無しで始まって
                            // 約50秒で無音になる（実機報告）。
                            // Music音声だけ最大15秒待つ
                            mintedToken = await Self.gvsPoToken(
                                context: gvsContext,
                                timeoutSeconds: 15, waiting: true)
                        } else if gvsContext == .cookie {
                            // Cookie文脈は事前発行しないため、
                            // 候補採用後に実際に使う分だけここで
                            // 発行する。コンテンツPO発行でminterは
                            // 初期化済みのため通常はすぐ返る。
                            // 最大1秒で諦め、発行自体は裏で続く
                            // （AV1合成時はmakeHDRItem側でも待つ）
                            mintedToken = await Self.gvsPoToken(
                                context: .cookie, timeoutSeconds: 1)
                        } else {
                            mintedToken = await Self.gvsPoToken(
                                context: gvsContext)
                        }
                    }
                    if let token = mintedToken {
                        resolution.candidates[resolution.candidates.count - 1]
                            .gvsPoToken = token
                        for index in resolution.hdrCandidates.indices
                        where resolution.hdrCandidates[index]
                            .gvsPoToken == nil {
                            resolution.hdrCandidates[index]
                                .gvsPoToken = token
                        }
                        for index in resolution.sdrHighCandidates.indices
                        where resolution.sdrHighCandidates[index]
                            .gvsPoToken == nil {
                            resolution.sdrHighCandidates[index]
                                .gvsPoToken = token
                        }
                    }
                    if audioOnly {
                        let candidate = resolution.candidates[
                            resolution.candidates.count - 1]
                        let mintDiagnostic = await PoTokenGenerator
                            .shared.lastDiagnostic(context: gvsContext)
                        Settings.musicStreamDebug =
                            "結果=成功 client=\(routeSource.clientName)"
                            + " auth=\(routeSource.auth)"
                            + " kind=\(stream.kind)"
                            + " audioOnlyFormat="
                            + "\(candidate.audioOnlyFormat)"
                            + " pot=\(candidate.gvsPoToken != nil)"
                            + " potContext=\(gvsContext)"
                            + " poEnabled="
                            + "\(Settings.poTokenEnabled)"
                            + " mint="
                            + mintDiagnostic
                            + " prefetch=\(isPrefetch)"
                            + " interactive=\(interactive)"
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

        // visitorDataはゲスト用とアカウント用を分け、各文脈で
        // 安定した1つを使い続ける。ここではゲスト用だけを
        // Cookie無しで取得する（移行直後の初回解決で1回だけ
        // 追加リクエスト）。アカウント用はWEB＋Cookie候補へ
        // 実際に到達した時点でだけ取得し、ゲスト再生成功時に
        // アカウントを叩かない。毎回変えると同一IPから大量の
        // 別visitorに見えてbot判定されやすいため回さない
        _ = await ensureVisitorData(account: false)
        if Task.isCancelled { return resolution }
        // Cookie文脈PO Tokenはここでは発行しない。ゲスト候補が
        // 成功する通常再生・先読み・Musicキャッシュ解決でも
        // ログイン状態のBotGuardを回すとアカウント汚染になるため、
        // WEB＋Cookie候補へ実際に到達した時点でのみ発行する
        // （fetchPlayerJSON内のmintQuick最大3秒）
        // PO Tokenはbot判定後ではなく最初から付ける（attestation常時）。
        // Flow/yt-dlp系も通常リクエストに付与するのが前提で、
        // 無attestationのゲストplayerを繰り返す方がフラグが付きやすい。
        // 生成に失敗しても再生は止めず、トークン無しで進む。
        let contentPoToken = Settings.poTokenEnabled
            ? await PoTokenGenerator.shared.mintQuick(identifier: videoID)
            : nil
        if Task.isCancelled { return resolution }
        if Settings.poTokenEnabled, contentPoToken == nil {
            diags.append(AttemptDiag(
                label: "PO Token", detail: L("生成失敗のため無しで開始")))
        }
        // ゲストGVS用トークンはplayerリクエストの往復と並行して
        // 発行する（成功後に直列で発行すると再生開始がその分
        // 遅れる）。識別子はゲストvisitorData
        if Settings.poTokenEnabled {
            gvsMintTask = Task {
                // BotGuard初期化は数秒かかることがある。
                // 1秒で諦めるとHDR／2160p取得に必要な
                // GVS PO Tokenが付かないため長めに待つ
                // （playerリクエストと並行。待つかどうかは
                // 候補が揃った時点で決める）
                await Self.gvsPoToken(context: .guest,
                                      timeoutSeconds: 10)
            }
        }
        await runWave(wave1, collectInfo: true,
                      guestPoToken: contentPoToken)
        if Task.isCancelled { return resolution }
        if !resolution.candidates.isEmpty {
            clearCooldown()
            resolution.timing = diags.map(\.line).joined(separator: " / ")
            recordResolveDiag(
                result: "成功", audioOnly: audioOnly,
                isPrefetch: isPrefetch, interactive: interactive,
                diags: diags)
            return resolution
        }

        // 第2波: まだ試していないゲスト文脈を逐次に（最大2本）
        await runWave([(.ios, .guest), (.androidVR, .guest)],
                      collectInfo: resolution.info == nil,
                      guestPoToken: contentPoToken)
        if Task.isCancelled { return resolution }
        if !resolution.candidates.isEmpty {
            clearCooldown()
            recordResolveDiag(
                result: "成功", audioOnly: audioOnly,
                isPrefetch: isPrefetch, interactive: interactive,
                diags: diags)
            return resolution
        }

        // bot判定時のvisitorDataローテーションはしない。
        // 調査結果（yt-dlp/他クライアント知見）: visitorDataは
        // 文脈ごとに安定した1つを使い続けるのが正しく、判定後に
        // 新規visitorへ変えると
        // 同一IPから別visitorが現れた形になって悪化しやすい。
        // 追加のplayerリクエストも増えるため、ここで打ち切って
        // クールダウンに入る。
        // 最終手段: 最初のPO生成に失敗していた場合だけ、詳細診断付きで
        // 生成し直して再試行する（最初から付けている場合はここに来ない）。
        // Cookie候補がトークン無しで試行されていた場合は、ログイン
        // 状態の文脈で発行し直してCookie候補だけ再試行する
        if Settings.poTokenEnabled,
           resolution.candidates.isEmpty, Auth.hasCookieAuth,
           diags.contains(where: {
               $0.playability == "LOGIN_REQUIRED"
           }),
           !diags.contains(where: { $0.label == "WEB(Cookie+PO)" }),
           await mayProceedAfterBot() {
            let cookieMint = await PoTokenGenerator.shared
                .mintDetailed(identifier: videoID,
                              kind: "Cookieコンテンツ束縛",
                              context: .cookie)
            if Task.isCancelled { return resolution }
            diags.append(AttemptDiag(label: "PO Token",
                                     detail: cookieMint.diagnostic))
            if let token = cookieMint.token {
                await runWave([(.web, .cookie)],
                              collectInfo: resolution.info == nil,
                              cookiePoToken: token)
            }
        }
        if Task.isCancelled { return resolution }
        if Settings.poTokenEnabled,
           resolution.candidates.isEmpty, contentPoToken == nil,
           diags.contains(where: { $0.playability == "LOGIN_REQUIRED" }),
           await mayProceedAfterBot() {
            let contentMint = await PoTokenGenerator.shared.mintDetailed(
                identifier: videoID, kind: "コンテンツ束縛")
            if Task.isCancelled { return resolution }
            diags.append(AttemptDiag(label: "PO Token",
                                     detail: contentMint.diagnostic))
            if let token = contentMint.token {
                await runWave([(.visionOS, .guest), (.ios, .guest)],
                              collectInfo: resolution.info == nil,
                              guestPoToken: token)
            }
        }
        if Task.isCancelled { return resolution }
        if resolution.candidates.isEmpty {
            var lines = [L("再生できません"), Lf("診断: %@", "\(OAuth.diagnostic)")]
            lines.append(contentsOf: diags.map(\.line))
            if botFallbackDeclined {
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
            let authFailed = diags.contains {
                $0.label.contains("(認証)")
                    && ($0.httpStatus == 401 || $0.httpStatus == 403
                        || $0.detail.contains("トークン取得失敗"))
            }
            if authFailed || OAuth.lastRefreshError != nil {
                lines.append(L("ログインが無効な可能性があります。設定から再ログインしてください。"))
            } else if !loggedIn {
                lines.append(L("未ログインです。ログインすると再生できる場合があります。"))
            }
            resolution.error = ResolveError.diagnostic(
                lines.joined(separator: "\n"))
            var extra = "bot他候補試行="
                + (botFallbackDeclined ? "試さない"
                   : (botFallbackApproved ? "試す" : "確認なし"))
            if let startedCooldownMinutes {
                extra += " クールダウン開始="
                    + "\(startedCooldownMinutes)分"
            }
            recordResolveDiag(
                result: "失敗", audioOnly: audioOnly,
                isPrefetch: isPrefetch, interactive: interactive,
                diags: diags, extra: extra)
            if audioOnly {
                await recordMusicStreamFailure(
                    reason: "全候補失敗",
                    isPrefetch: isPrefetch, diags: diags)
            }
        } else {
            clearCooldown()
            recordResolveDiag(
                result: "成功", audioOnly: audioOnly,
                isPrefetch: isPrefetch, interactive: interactive,
                diags: diags)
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

    private static func label(client: Client, auth: PlayerAuth,
                              poToken: Bool = false) -> String {
        "\(client.clientName)(\(auth.label)\(poToken ? "+PO" : ""))"
    }

    /// GVS PO Token取得の共通経路。通常再生・Music再生・
    /// Musicキャッシュ・ダウンロードで識別子・文脈・発行方法を
    /// 揃えるための唯一の入口。識別子は候補の認証文脈に
    /// 合わせたvisitorData（ゲスト候補はゲスト用、Cookie候補は
    /// アカウント用）で、無ければ通常再生と同じ
    /// ensureVisitorDataで取得してから発行する。
    /// timeoutSeconds=nilは発行済みキャッシュだけ返す
    /// （HLS再生開始を止めない確認用）。waiting=trueは
    /// 抑制中でも発行完了まで待つ版で、待てる経路
    /// （Music音声の開始前・キャッシュ取得）だけで使う。
    /// fresh=trueはキャッシュを捨てて発行し直す
    /// （403で古いトークンが弾かれた場合の取り直し用）
    static func gvsPoToken(
        context: PoTokenGenerator.Context,
        timeoutSeconds: TimeInterval? = nil,
        waiting: Bool = false,
        fresh: Bool = false) async -> String? {
        // potが付かない理由を区別して診断へ残す。
        // 以前は設定OFF・visitorData空・抑制中・発行失敗・
        // タイムアウト・列待ち期限切れが全部「pot無し」に
        // 潰れていて切り分けられなかった
        // （トークン値・識別子は含めない）
        let contextLabel = context == .cookie ? "cookie" : "guest"
        guard Settings.poTokenEnabled else {
            Diag.record(
                Diag.token,
                "GVS pot無し: 理由=設定OFF"
                    + " context=\(contextLabel)")
            return nil
        }
        let identifier = await ensureVisitorData(
            account: context == .cookie)
        guard !identifier.isEmpty else {
            var detail = ""
            if context == .cookie, !Auth.hasCookieAuth {
                detail = " Cookie認証無し"
            } else if let remaining = visitorSuppressionRemaining(
                          account: context == .cookie) {
                detail = " visitorData取得抑制残り"
                    + "=\(remaining)秒"
            }
            Diag.record(
                Diag.token,
                "GVS pot無し: 理由=visitorData空"
                    + " context=\(contextLabel)\(detail)")
            return nil
        }
        let outcome: PoTokenGenerator.MintOutcome
        let route: String
        if fresh {
            route = "fresh(\(Int(timeoutSeconds ?? 30))秒)"
            outcome = await PoTokenGenerator.shared
                .mintFreshDetailed(
                    identifier: identifier,
                    timeoutSeconds: timeoutSeconds ?? 30,
                    context: context)
        } else if let timeoutSeconds {
            if waiting {
                route = "waiting(\(Int(timeoutSeconds))秒)"
                outcome = await PoTokenGenerator.shared
                    .mintWaitingDetailed(
                        identifier: identifier,
                        timeoutSeconds: timeoutSeconds,
                        context: context)
            } else {
                route = "quick(\(Int(timeoutSeconds))秒)"
                outcome = await PoTokenGenerator.shared
                    .mintQuickDetailed(
                        identifier: identifier,
                        timeoutSeconds: timeoutSeconds,
                        context: context)
            }
        } else {
            route = "cache確認"
            outcome = await PoTokenGenerator.shared
                .cachedTokenDetailed(
                    identifier: identifier, context: context)
        }
        // キャンセル（曲切替等）はpot無しの理由ではないため
        // 記録せず、直前の実結果を残す
        if outcome.reason != "キャンセル" {
            Diag.record(
                Diag.token,
                "GVS pot\(outcome.token != nil ? "有り" : "無し"):"
                    + " context=\(contextLabel) 経路=\(route)"
                    + " 理由=\(outcome.reason)")
        }
        return outcome.token
    }


    /// ダウンロード用のゲスト文脈PO Token（再生経路と同じ
    /// 付け方）。以前はダウンロードだけPO Token無しで、
    /// WEB(Cookie)候補のgooglevideo URLをそのまま取得して
    /// 403になっていた。Cookie文脈はアカウント汚染を減らす
    /// ため事前発行せず、WEB＋Cookie候補へ実際に到達した
    /// 時点でのみ発行する（コンテンツはfetchPlayerJSON内、
    /// GVSはprogressiveCandidates内で候補確定後）
    private static func downloadGuestPoTokens(videoID: String) async
        -> (content: String?, gvs: String?) {
        guard Settings.poTokenEnabled else { return (nil, nil) }
        // GVS発行をコンテンツ発行と並行に開始し、完了まで
        // 待つ。従来はコンテンツ発行の後ろで1秒だけ待ち、
        // 発行列に間に合わずpot無し候補になっていた。
        // ダウンロードは開始を急がないため最大15秒待つ
        // （抑制中でも試みる）
        let gvsTask = Task {
            await gvsPoToken(context: .guest,
                             timeoutSeconds: 15, waiting: true)
        }
        let content = await PoTokenGenerator.shared.mintQuick(
            identifier: videoID, context: .guest)
        let gvs = await gvsTask.value
        return (content, gvs)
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

    /// ダウンロード候補のGVS PO Tokenをキャッシュで補う。
    /// 発行開始時の待ち（最大1秒）に間に合わなくても、発行
    /// 自体は裏で続いてキャッシュへ入る。候補確定後・返却前に
    /// 再確認しないと、発行完了分が候補へ付かないままになる
    private static func refreshedDownloadCandidates(
        _ candidates: [StreamCandidate]) async -> [StreamCandidate] {
        guard Settings.poTokenEnabled,
              candidates.contains(where: { $0.gvsPoToken == nil })
        else { return candidates }
        var result = candidates
        for index in result.indices
        where result[index].gvsPoToken == nil {
            result[index].gvsPoToken = await gvsPoToken(
                context: result[index].gvsPoTokenContext,
                timeoutSeconds: 15, waiting: true)
        }
        return result
    }

    /// 直近のダウンロード候補取得診断（候補ごとの
    /// client／HTTP／playability／形式なし理由）。
    /// Downloads側の最終結果記録へ埋め込むため保持する
    /// （Diag.downloadは1枠のため、取得失敗・検証・合成の
    /// 記録で候補取得分が消えないようにする）。
    /// タイトル・動画ID・トークン値は含めない
    private static let downloadDiagLock = NSLock()
    private static var downloadAttemptDiagStorage = ""

    static var lastDownloadAttemptDiag: String {
        downloadDiagLock.lock()
        defer { downloadDiagLock.unlock() }
        return downloadAttemptDiagStorage
    }

    /// 候補取得診断を保持し、Diag.downloadへも記録する。
    /// append=true（adaptive取得）は前段のprogressive分へ
    /// 連結し、false（progressive取得）は置き換える
    private static func recordDownloadAttemptDiag(
        _ text: String, append: Bool) {
        downloadDiagLock.lock()
        if append, !downloadAttemptDiagStorage.isEmpty {
            downloadAttemptDiagStorage += " | " + text
        } else {
            downloadAttemptDiagStorage = text
        }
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
            + " pot=\(candidate.gvsPoToken != nil)"
            + " potContext=\(candidate.gvsPoTokenContext)"
            + " quality=\(candidate.qualityLabel ?? "不明")"
    }

    /// ダウンロード用プログレッシブ形式（音声+映像一体、平文URL）の候補一覧。
    /// 設定画質の優先itag（preferHighなら22、そうでなければ18）が
    /// 取れた時点で打ち切り、それ以降のplayerリクエストは送らない。
    /// 同じ応答内の非優先itagは追加リクエスト無しのフォールバックとして
    /// 保持する。非優先itagしか取れていない間は、優先itagを探して
    /// 次候補へ進む。WEB(Cookie)はGVS PO Token必須で403になりやすい
    /// ため最後に置く。
    /// bot判定が出たら、再生解決と同じく他候補へ進む前に確認する
    /// （interactive=falseでは確認を出さず止める）。止めた場合は
    /// botStopped=trueで返し、呼び出し側は合成用取得
    /// （adaptiveDownloadCandidate）へも進まない
    static func progressiveCandidates(videoID: String,
                                      preferHigh: Bool = true,
                                      interactive: Bool = false)
        async -> (candidates: [StreamCandidate], botStopped: Bool) {
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            recordDownloadAttemptDiag(
                "候補取得(progressive): 結果=クールダウン"
                    + " 残り約\(cooldown)分",
                append: false)
            return ([], false)
        }
        let guestTokens = await downloadGuestPoTokens(videoID: videoID)
        var attempts: [(Client, PlayerAuth)] = [
            (.visionOS, .guest), (.ios, .guest), (.androidVR, .guest),
        ]
        if Auth.hasCookieAuth { attempts.append((.web, .cookie)) }
        let preferredItag = preferHigh ? 22 : 18
        let fallbackItag = preferHigh ? 18 : 22
        // 優先itagがまだ取れていない間に得た非優先itag候補。
        // 後段で優先itagが取れたら、その後ろへ回す
        var fallbackCandidates: [StreamCandidate] = []
        var botDetected = false
        var botFallbackApproved = false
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
                        ? "" : " 候補=[\(summaries)]"),
                append: false)
        }
        for (index, pair) in attempts.enumerated() {
            let (client, auth) = pair
            if Task.isCancelled {
                recordAttempts(result: "中断",
                               candidates: fallbackCandidates)
                return (fallbackCandidates, botDetected)
            }
            if index > 0, botDetected, !botFallbackApproved {
                var approved = false
                if interactive {
                    approved = await BotFallbackConfirmationCenter
                        .shared.request()
                    if !Task.isCancelled {
                        recordBotDecision(videoID: videoID,
                                          approved: approved)
                    }
                }
                guard approved else {
                    // 候補が1つも無い時だけクールダウンに入る。
                    // 非優先itagのフォールバックが取れている場合は
                    // ダウンロード自体は成立するため、成功後まで
                    // player停止を残さない
                    if fallbackCandidates.isEmpty {
                        if Settings.cooldownEnabled {
                            startCooldown()
                        }
                    } else {
                        clearCooldown()
                    }
                    let refreshed = await refreshedDownloadCandidates(
                        fallbackCandidates)
                    attemptLines.append(
                        "bot判定後の他候補試行=試さない")
                    recordAttempts(
                        result: refreshed.isEmpty
                            ? "候補なし" : "非優先itagのみ",
                        candidates: refreshed)
                    return (refreshed, true)
                }
                botFallbackApproved = true
                if Task.isCancelled {
                    recordAttempts(result: "中断",
                                   candidates: fallbackCandidates)
                    return (fallbackCandidates, botDetected)
                }
            }
            // PO TokenはVISIONOSゲストとWEB＋Cookieだけ
            // （runWaveと同じ付け方。生成文脈も候補に合わせる）
            // Cookie候補のコンテンツPOはfetchPlayerJSON内で
            // 実際に到達した時点に発行されるため、ここでは
            // 渡さない（事前発行しない）
            let poToken: String? =
                (client == .visionOS && auth == .guest)
                ? guestTokens.content : nil
            let json: [String: Any]
            let routeSource: StreamCandidate.RouteSource
            // GVS文脈・識別子は実際に認証が付いたかで決める
            // （SAPISIDが無くゲスト扱いならゲスト側）
            var gvsContext: PoTokenGenerator.Context = .guest
            var gvsPoToken: String? = guestTokens.gvs
            var fetchedDiagLine = ""
            do {
                let fetched = try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    poToken: poToken,
                    poTokenContext: auth == .cookie
                        ? .cookie : .guest)
                json = fetched.json
                routeSource = StreamCandidate.RouteSource(
                    clientName: client.clientName,
                    auth: fetched.authApplied ? auth : .guest,
                    contentPoTokenContext:
                        fetched.contentPoTokenContext)
                if fetched.authApplied, auth == .cookie {
                    gvsContext = .cookie
                    gvsPoToken = nil
                }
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
            // Cookie文脈GVSは、対象itagの平文URLが実際に
            // 取れた場合だけ発行する（候補確定後の実使用分）
            if gvsContext == .cookie, Settings.poTokenEnabled,
               formats.contains(where: {
                   let itag = $0["itag"] as? Int
                   return (itag == preferredItag
                           || itag == fallbackItag)
                       && $0["url"] is String
               }) {
                gvsPoToken = await Self.gvsPoToken(
                    context: .cookie, timeoutSeconds: 15,
                    waiting: true)
                if Task.isCancelled {
                    attemptLines.append(fetchedDiagLine + " 中断")
                    recordAttempts(result: "中断",
                                   candidates: fallbackCandidates)
                    return (fallbackCandidates, botDetected)
                }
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
                        gvsPoToken: gvsPoToken,
                        gvsPoTokenContext: gvsContext,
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
                        + " 優先itag\(preferredItag)有"
                        + " pot=\(gvsPoToken != nil)"
                        + " potContext=\(gvsContext)")
                // bot判定が出ていた場合は、候補が取れていても
                // botStopped=trueで返す。候補ファイル取得に
                // 失敗した呼び出し側がadaptive取得でplayerを
                // 叩き直さないため
                let refreshed = await refreshedDownloadCandidates(
                    preferredCandidates
                    + responseFallbackCandidates
                    + retainedFallbacks)
                recordAttempts(result: "優先itag取得",
                               candidates: refreshed)
                return (refreshed, botDetected)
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
                        + " 非優先itag\(fallbackItag)のみ"
                        + " pot=\(gvsPoToken != nil)"
                        + " potContext=\(gvsContext)")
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
        let refreshed = await refreshedDownloadCandidates(
            fallbackCandidates)
        recordAttempts(
            result: refreshed.isEmpty
                ? "候補なし" : "非優先itagのみ",
            candidates: refreshed)
        return (refreshed, botDetected)
    }

    /// プログレッシブが全滅した時の最終手段: VISIONOSの
    /// adaptiveFormats（映像のみ+音声のみ、PO Token無しでも
    /// 配信される）を取得してアプリ側で合成する。
    struct AdaptiveDownload {
        var video: StreamCandidate
        var audio: StreamCandidate

        var qualityLabel: String? { video.qualityLabel }
        var estimatedBytes: Int64? {
            guard let videoBytes = video.estimatedBytes,
                  let audioBytes = audio.estimatedBytes else { return nil }
            return videoBytes + audioBytes
        }
    }

    static func adaptiveDownloadCandidate(videoID: String,
                                          preferHigh: Bool = true)
        async -> AdaptiveDownload? {
        // 候補取得診断は前段のprogressive分へ連結する
        func recordAdaptive(_ text: String) {
            recordDownloadAttemptDiag(
                "候補取得(adaptive): " + text, append: true)
        }
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            recordAdaptive(
                "結果=クールダウン 残り約\(cooldown)分")
            return nil
        }
        // 再生本体・ダウンロード候補取得で「試さない」と
        // 選ばれた動画では、合成用にplayerを叩き直さない
        if recentBotDecision(videoID: videoID) == false {
            recordAdaptive(
                "結果=候補なし 理由=bot判定後の他候補試行を"
                    + "断ったため取得せず")
            return nil
        }
        let guestTokens = await downloadGuestPoTokens(videoID: videoID)
        let fetched: (json: [String: Any], diag: AttemptDiag,
                      authApplied: Bool,
                      contentPoTokenContext:
                          PoTokenGenerator.Context?)
        do {
            fetched = try await fetchPlayerJSON(
                videoID: videoID, client: .visionOS, auth: .guest,
                poToken: guestTokens.content)
        } catch let failure as AttemptFailure {
            if failure.diag.playability == "LOGIN_REQUIRED",
               Settings.cooldownEnabled {
                startCooldown()
            }
            recordAdaptive(
                "結果=候補なし 試行=[\(failure.diag.line)]")
            return nil
        } catch {
            recordAdaptive(
                "結果=候補なし 試行=[VISIONOS(ゲスト): "
                    + error.localizedDescription + "]")
            return nil
        }
        let json = fetched.json
        let contentPoTokenContext = fetched.contentPoTokenContext
        if fetched.diag.playability == "LOGIN_REQUIRED" {
            if Settings.cooldownEnabled { startCooldown() }
            recordAdaptive(
                "結果=候補なし bot判定=有"
                    + " 試行=[\(fetched.diag.line)]")
            return nil
        }
        guard isPlayable(json) else {
            let state = (json["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            recordAdaptive(
                "結果=候補なし 試行=[\(fetched.diag.line)"
                    + " 不採用=playability\(state ?? "不明")]")
            return nil
        }
        guard let streaming = json["streamingData"]
                as? [String: Any] else {
            recordAdaptive(
                "結果=候補なし 試行=[\(fetched.diag.line)"
                    + " 形式なし=streamingData無し]")
            return nil
        }
        guard let formats = streaming["adaptiveFormats"]
                as? [[String: Any]] else {
            recordAdaptive(
                "結果=候補なし 試行=[\(fetched.diag.line)"
                    + " 形式なし=adaptiveFormats無し]")
            return nil
        }
        // player取得中にGVS発行が完了していたら付け直す
        var gvsPoToken = guestTokens.gvs
        if gvsPoToken == nil {
            gvsPoToken = await Self.gvsPoToken(
                context: .guest, timeoutSeconds: 15,
                waiting: true)
        }
        let routeSource = StreamCandidate.RouteSource(
            clientName: Client.visionOS.clientName,
            auth: .guest,
            contentPoTokenContext: contentPoTokenContext)
        func candidate(_ format: [String: Any]) -> StreamCandidate? {
            guard let urlText = format["url"] as? String,
                  let url = URL(string: urlText) else { return nil }
            return StreamCandidate(url: url,
                                   userAgent: Client.visionOS.userAgent,
                                   routeSource: routeSource,
                                   streamKind: .adaptive,
                                   gvsPoToken: gvsPoToken,
                                   qualityLabel: qualityLabel(format),
                                   estimatedBytes: estimatedBytes(format))
        }
        // 映像はmp4(avc1)優先。合成（passthrough）が通る組み合わせにする
        let maxHeight = preferHigh ? 720 : 360
        let videos = formats.filter {
            let mime = ($0["mimeType"] as? String) ?? ""
            return mime.hasPrefix("video/mp4") && $0["url"] is String
        }
        let avc = videos.filter {
            (($0["mimeType"] as? String) ?? "").contains("avc1")
        }
        let pool = avc.isEmpty ? videos : avc
        let within = pool.filter {
            (($0["height"] as? Int) ?? 0) <= maxHeight
        }
        let videoFormat = (within.isEmpty ? pool : within).max {
            let lh = ($0["height"] as? Int) ?? 0
            let rh = ($1["height"] as? Int) ?? 0
            if lh != rh { return lh < rh }
            return (($0["bitrate"] as? Int) ?? 0)
                < (($1["bitrate"] as? Int) ?? 0)
        }
        let audioFormat = formats.filter {
            let mime = ($0["mimeType"] as? String) ?? ""
            return mime.hasPrefix("audio/mp4") && $0["url"] is String
        }.max {
            (($0["bitrate"] as? Int) ?? 0) < (($1["bitrate"] as? Int) ?? 0)
        }
        guard let videoFormat, let audioFormat,
              let video = candidate(videoFormat),
              let audio = candidate(audioFormat) else {
            recordAdaptive(
                "結果=候補なし 試行=[\(fetched.diag.line)"
                    + " 形式なし=映像mp4平文URL"
                    + "\(videoFormat == nil ? "無し" : "有")"
                    + " 音声mp4平文URL"
                    + "\(audioFormat == nil ? "無し" : "有")"
                    + " adaptiveFormats=\(formats.count)]")
            return nil
        }
        clearCooldown()
        recordAdaptive(
            "結果=取得 試行=[\(fetched.diag.line)]"
                + " 映像=[\(downloadCandidateSummary(video))]"
                + " 音声=[\(downloadCandidateSummary(audio))]")
        return AdaptiveDownload(video: video, audio: audio)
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
                return PoTokenBrowserEnvironment.userAgent
            case .ios:
                return "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"
            case .android:
                return "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
            case .androidVR:
                return "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
            case .tv:
                return "Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15"
            case .web:
                // Cookie文脈PO Tokenの生成WebViewとUAを揃える。
                // 候補userAgentとしてCDN／ダウンロード取得へも
                // この値が伝播する
                return PoTokenBrowserEnvironment.userAgent
            case .webCreator:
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

    // MARK: - visitorData（ゲスト／アカウント分離）

    private static let visitorFetchLock = NSLock()
    /// キーはゲスト／アカウント＋Cookieアカウント識別子。
    /// アカウント切替後に旧アカウントの取得中タスクへ合流して
    /// 旧visitorDataを受け取らないため
    private static var visitorFetchTasks:
        [String: (id: UUID, task: Task<String, Never>)] = [:]
    private static var visitorFetchFailedAt: [String: Date] = [:]

    /// 文脈に一致するvisitorDataを返す。無ければ
    /// visitor_idで取得して保存する（同時取得は合流し、
    /// 失敗時は10分間再取得を止める）。
    /// ゲスト用はCookie無し、アカウント用は保存済みCookieの
    /// 認証付きで取る。アカウント用は実際にアカウント経路を
    /// 使う時点でのみ呼ぶこと（事前取得でアカウントを
    /// 叩かない）。bot判定後も回さない
    /// VM実測（2026-12-14）: WEB文脈で200、
    /// responseContextにvisitorData
    /// visitorData取得失敗後の10分抑制の残り秒
    /// （抑制中でなければnil。診断用）
    private static func visitorSuppressionRemaining(
        account: Bool) -> Int? {
        let fetchKey = account
            ? "account:\(Auth.cookieScope)" : "guest"
        visitorFetchLock.lock()
        defer { visitorFetchLock.unlock() }
        guard let failedAt = visitorFetchFailedAt[fetchKey]
        else { return nil }
        let remaining = 600 - Date().timeIntervalSince(failedAt)
        return remaining > 0 ? Int(ceil(remaining)) : nil
    }

    static func ensureVisitorData(account: Bool) async -> String {
        let existing = account ? Settings.accountVisitorData
            : Settings.guestVisitorData
        if !existing.isEmpty { return existing }
        let contextLabel = account ? "account" : "guest"
        if account, !Auth.hasCookieAuth {
            Diag.record(
                Diag.token,
                "visitorData取得不可: context=account"
                    + " 理由=Cookie認証無し")
            return ""
        }
        let accountScope = account ? Auth.cookieScope : ""
        let fetchKey = account ? "account:\(accountScope)" : "guest"
        visitorFetchLock.lock()
        if let failedAt = visitorFetchFailedAt[fetchKey],
           Date().timeIntervalSince(failedAt) < 600 {
            let remaining = Int(ceil(
                600 - Date().timeIntervalSince(failedAt)))
            visitorFetchLock.unlock()
            Diag.record(
                Diag.token,
                "visitorData取得抑制中: context=\(contextLabel)"
                    + " 残り約\(remaining)秒"
                    + "（取得失敗後10分）")
            return ""
        }
        if let inFlight = visitorFetchTasks[fetchKey] {
            visitorFetchLock.unlock()
            let fetched = await inFlight.task.value
            // 合流中にアカウントが変わっていたら旧値を返さない
            if account, Auth.cookieScope != accountScope {
                Diag.record(
                    Diag.token,
                    "visitorData取得中止: context=account"
                        + " 理由=アカウント切替")
                return ""
            }
            if fetched.isEmpty {
                Diag.record(
                    Diag.token,
                    "visitorData取得失敗: context=\(contextLabel)"
                        + "（10分抑制）")
            }
            return fetched
        }
        let id = UUID()
        let task = Task<String, Never> {
            await fetchVisitorData(account: account,
                                   accountScope: accountScope)
        }
        visitorFetchTasks[fetchKey] = (id, task)
        visitorFetchLock.unlock()
        let fetched = await task.value
        visitorFetchLock.lock()
        if visitorFetchTasks[fetchKey]?.id == id {
            visitorFetchTasks[fetchKey] = nil
        }
        if fetched.isEmpty {
            visitorFetchFailedAt[fetchKey] = Date()
        }
        visitorFetchLock.unlock()
        if account, Auth.cookieScope != accountScope {
            Diag.record(
                Diag.token,
                "visitorData取得中止: context=account"
                    + " 理由=アカウント切替")
            return ""
        }
        if fetched.isEmpty {
            Diag.record(
                Diag.token,
                "visitorData取得失敗: context=\(contextLabel)"
                    + "（10分抑制開始）")
        }
        return fetched
    }

    private static func fetchVisitorData(
        account: Bool, accountScope: String) async -> String {
        guard let url = URL(string:
            "https://www.youtube.com/youtubei/v1/visitor_id")
        else { return "" }
        var request = AppNetwork.request(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue(Client.web.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue("1",
                         forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Client.web.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
        let body: [String: Any] = ["context": ["client": [
            "clientName": "WEB",
            "clientVersion": Client.web.clientVersion,
            "hl": "ja", "gl": "JP",
        ]]]
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: body)
        if account {
            // アカウント用は認証付きで取る。付けられなければ
            // ゲスト取得した値をアカウント側へ保存しない。
            // SAPISIDHASHは送信直前に生成し、取得開始時から
            // アカウントが変わっていたら送らない
            guard Auth.cookieScope == accountScope,
                  Auth.applyCookie(to: &request) else { return "" }
            request.setValue("https://www.youtube.com",
                             forHTTPHeaderField: "Origin")
            request.setValue("https://www.youtube.com/",
                             forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await AppNetwork.session
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(
                with: data)) as? [String: Any],
              let visitor = (json["responseContext"]
                as? [String: Any])?["visitorData"] as? String,
              !visitor.isEmpty else { return "" }
        if account, Auth.cookieScope != accountScope {
            return ""
        }
        Settings.storeVisitorDataIfEmpty(
            visitor, account: account,
            expectedAccountScope: account ? accountScope : nil)
        if account, Auth.cookieScope != accountScope {
            return ""
        }
        return account ? Settings.accountVisitorData
            : Settings.guestVisitorData
    }

    // MARK: - player 取得

    /// cpn（client playback nonce）: 公式クライアントが再生ごとに送る
    /// 16文字のランダム文字列。視聴記録のplayback/watchtimeでも
    /// 同じcpnを使い回すため、プレーヤー側からも生成できるようにする
    static func makeCPN() -> String {
        let alphabet = Array(
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<16).map { _ in alphabet.randomElement()! })
    }

    // MARK: - 視聴記録（サーバー履歴）

    private static func parsePlaybackTracking(
        _ json: [String: Any],
        auth: PlayerAuth = .guest) -> PlaybackTracking? {
        guard let tracking = json["playbackTracking"] as? [String: Any]
        else { return nil }
        func baseURL(_ key: String) -> URL? {
            guard let node = tracking[key] as? [String: Any],
                  let text = node["baseUrl"] as? String else { return nil }
            return URL(string: text)
        }
        let result = PlaybackTracking(
            playbackURL: baseURL("videostatsPlaybackUrl"),
            watchtimeURL: baseURL("videostatsWatchtimeUrl"),
            auth: auth)
        return result.playbackURL == nil && result.watchtimeURL == nil
            ? nil : result
    }

    /// サーバー履歴用のtrackingを認証付きplayer応答から取る。
    /// 再生自体はVISIONOSゲストのままで、履歴送信だけ
    /// アカウント束縛のURLを使う（BoomTube方式）。
    /// Cookie（WEB文脈）を優先し、取れなければOAuth（TV文脈）。
    /// 再生開始後（2秒視聴確認後）に裏で1回だけ呼ぶ想定で、
    /// 再生開始は止めない。botクールダウン中は叩かない
    static func authenticatedTracking(
        videoID: String) async -> PlaybackTracking? {
        // tracking取得の段階を診断へ残す（送信HTTPは
        // Player側担当が記録するため、ここは取得段階まで。
        // 失敗時は呼び出し側がゲストtrackingで送る形になる）
        guard Settings.serverHistoryEnabled else {
            Diag.record(
                Diag.history,
                "tracking取得: 設定OFF（サーバー履歴OFF）")
            return nil
        }
        guard !Settings.historyPaused else {
            Diag.record(
                Diag.history,
                "tracking取得: 履歴一時停止中")
            return nil
        }
        guard Settings.isLoggedIn else {
            Diag.record(
                Diag.history,
                "tracking取得: 未ログイン")
            return nil
        }
        let cooldown = cooldownRemainingMinutes
        guard cooldown == 0 else {
            Diag.record(
                Diag.history,
                "tracking取得: クールダウン中"
                    + " 残り約\(cooldown)分"
                    + "（ゲストtrackingへフォールバック）")
            return nil
        }
        // 再生本体でbot判定後の他候補を「試さない」と選んだ
        // 動画では、履歴用にも追加playerを叩かない
        if recentBotDecision(videoID: videoID) == false {
            Diag.record(
                Diag.history,
                "tracking取得: bot判定後の他候補試行を"
                    + "断ったため取得せず"
                    + "（ゲストtrackingへフォールバック）")
            return nil
        }
        var attempts: [(Client, PlayerAuth)] = []
        if Auth.hasCookieAuth { attempts.append((.web, .cookie)) }
        if OAuth.isLoggedIn { attempts.append((.tv, .oauth)) }
        guard !attempts.isEmpty else {
            Diag.record(
                Diag.history,
                "tracking取得: 認証経路なし"
                    + "（Cookie認証／OAuthとも無し）"
                    + "（ゲストtrackingへフォールバック）")
            return nil
        }
        var attemptLines: [String] = []
        var botDetected = false
        var botFallbackApproved =
            recentBotDecision(videoID: videoID) == true
        for (index, pair) in attempts.enumerated() {
            let (client, auth) = pair
            if Task.isCancelled { return nil }
            // WEB Cookieがbot判定なら、確認なしにTVへ進まない。
            // バックグラウンド等で確認できない場合は
            // BotFallbackConfirmationCenterがfalseを返し止まる
            if index > 0, botDetected, !botFallbackApproved {
                let approved = await BotFallbackConfirmationCenter
                    .shared.request()
                if !Task.isCancelled {
                    recordBotDecision(videoID: videoID,
                                      approved: approved)
                }
                guard approved else {
                    Diag.record(
                        Diag.history,
                        "tracking取得失敗: bot判定後の"
                            + "他候補試行を断ったため中止"
                            + " 試行=[\(attemptLines.joined(separator: " / "))]"
                            + "（ゲストtrackingへフォールバック）")
                    return nil
                }
                botFallbackApproved = true
                if Task.isCancelled { return nil }
            }
            let fetched: (json: [String: Any], diag: AttemptDiag,
                          authApplied: Bool,
                          contentPoTokenContext:
                              PoTokenGenerator.Context?)
            do {
                fetched = try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    minInterval: 2.0)
            } catch let failure as AttemptFailure {
                if failure.diag.playability == "LOGIN_REQUIRED" {
                    botDetected = true
                }
                attemptLines.append(failure.diag.line)
                continue
            } catch {
                if Task.isCancelled { return nil }
                attemptLines.append(
                    label(client: client, auth: auth)
                        + ": " + error.localizedDescription)
                continue
            }
            if fetched.diag.playability == "LOGIN_REQUIRED" {
                botDetected = true
            }
            guard fetched.authApplied else {
                attemptLines.append(
                    fetched.diag.line
                        + " authApplied=false"
                        + "（ゲスト扱いのため不使用）")
                continue
            }
            // LOGIN_REQUIRED等の応答はゲスト同等なので使わない
            let state = (fetched.json["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            guard state == nil || state == "OK" else {
                attemptLines.append(
                    fetched.diag.line
                        + " authApplied=true"
                        + " 不採用=playability"
                        + "\(state ?? "不明")")
                continue
            }
            if let tracking = parsePlaybackTracking(
                    fetched.json, auth: auth),
               tracking.playbackURL != nil {
                clearCooldown()
                Diag.record(
                    Diag.history,
                    "tracking取得成功: \(fetched.diag.line)"
                        + " authApplied=true"
                        + " watchtimeURL="
                        + "\(tracking.watchtimeURL != nil)"
                        + "（ゲストtrackingは使わない）")
                return tracking
            }
            attemptLines.append(
                fetched.diag.line
                    + " authApplied=true"
                    + " tracking無し／playbackURL無し")
        }
        // 全候補が失敗しbot判定が出ていたらクールダウンに入る
        // （WEB・TV両方bot判定の場合を含む）。確認を断って
        // 途中で止めた場合はここへ来ない
        var startedCooldownMinutes: Int? = nil
        if botDetected, Settings.cooldownEnabled {
            startedCooldownMinutes = startCooldown()
        }
        Diag.record(
            Diag.history,
            "tracking取得失敗: bot判定="
                + "\(botDetected ? "有" : "無")"
                + " 試行=[\(attemptLines.joined(separator: " / "))]"
                + (startedCooldownMinutes.map {
                    " クールダウン開始=\($0)分"
                  } ?? "")
                + "（ゲストtrackingへフォールバック）")
        return nil
    }

    /// 視聴記録を1回送る。isWatchtime=false は再生開始の記録
    /// （履歴に載る）、true は視聴位置の記録（途中までの進捗）。
    /// 認証・クライアント文脈はtrackingを返した応答に合わせる
    /// （Cookie応答ならWEB+SAPISIDHASH、OAuth応答なら
    /// TVHTML5+Bearer）。ゲスト応答のURLしか無い場合は
    /// 従来通りCookie優先で付ける（残らない場合がある）。
    /// 失敗しても再生には影響させない（呼び出し側は結果を見ない）
    static func reportWatchHistory(tracking: PlaybackTracking,
                                   cpn: String,
                                   currentTime: Double,
                                   segmentStart: Double,
                                   isWatchtime: Bool,
                                   isFinal: Bool) async {
        guard Settings.serverHistoryEnabled, !Settings.historyPaused,
              Settings.isLoggedIn,
              let base = isWatchtime ? tracking.watchtimeURL
                  : tracking.playbackURL
        else { return }
        // s.youtube.com は www.youtube.com へ寄せる（Playlet方式。
        // 認証ヘッダーのoriginと揃える）
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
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
        // 認証方式はtrackingを返した応答に合わせる。
        // ゲスト応答のURLしか無い場合だけCookie優先で付ける
        let client: Client
        switch tracking.auth {
        case .cookie:
            guard Auth.applyCookie(to: &request) else { return }
            client = .web
        case .oauth:
            guard await Auth.applyOAuth(to: &request) else { return }
            client = .tv
        case .guest:
            if Auth.applyCookie(to: &request) {
                client = .web
            } else if await Auth.applyOAuth(to: &request) {
                client = .tv
            } else {
                return
            }
        }
        request.setValue(client.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientNameHeader,
                         forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(client.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // 視聴記録はアカウント経路。WEB＋Cookie時は
        // アカウントvisitorDataを併送する（TV＋OAuth時は付けない。
        // 取得はtracking取得側で済んでいるためここでは取らない）
        if client == .web, !Settings.accountVisitorData.isEmpty {
            request.setValue(Settings.accountVisitorData,
                             forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        if client == .web {
            // SAPISIDHASHのoriginと揃える。書き込み系は
            // Origin不一致で弾かれることがある（InnerTubeDataと
            // 同じ形。以前はOrigin/Referer無しで送っていた）
            request.setValue("https://www.youtube.com",
                             forHTTPHeaderField: "Origin")
            let docID = items.first { $0.name == "docid" }?.value
            request.setValue(
                docID.map { "https://www.youtube.com/watch?v=\($0)" }
                    ?? "https://www.youtube.com/",
                forHTTPHeaderField: "Referer")
        }
        // クライアント文脈は認証方式に合わせる。元のURLの
        // c=VISIONOS のままだと認証と文脈が食い違う
        appendClientParams(&components, client: client)
        if let finalURL = components?.url {
            request.url = finalURL
        }
        _ = try? await AppNetwork.session.data(for: request)
    }

    private static func appendClientParams(
        _ components: inout URLComponents?, client: Client) {
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "c", value: client.clientName))
        items.append(URLQueryItem(name: "cver", value: client.clientVersion))
        items.append(URLQueryItem(name: "cbrver", value: client.clientVersion))
        components?.queryItems = items
    }

    // MARK: - signatureTimestamp（WEB＋Cookie用）

    /// 公式WEBのplayerリクエストは
    /// playbackContext.contentPlaybackContext.signatureTimestamp
    /// （現在のWebプレーヤーの版を表すsts）を送る。欠けると
    /// UNPLAYABLE「ページを再読み込みする必要があります」に
    /// なることがある。値はホームページのytcfg（"STS":数値）
    /// から取る。ホーム取得は重いため12時間キャッシュし、
    /// WEB＋Cookie候補を試す時だけ取得する（通常のVISIONOS
    /// ゲスト再生では追加リクエストは発生しない）。
    /// 取得失敗時は10分間再取得を止め、古いキャッシュがあれば
    /// それを使う（無ければsts無しで従来通り送る）
    private static let signatureTimestampKey =
        "ytlite.webSignatureTimestamp"
    private static let signatureTimestampAtKey =
        "ytlite.webSignatureTimestampAt"
    private static let signatureTimestampLock = NSLock()
    private static var signatureTimestampTask: Task<Int?, Never>? = nil
    private static var signatureTimestampFailedAt = Date.distantPast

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
        if Date().timeIntervalSince(
            signatureTimestampFailedAt) < 600 {
            signatureTimestampLock.unlock()
            return stale
        }
        if let task = signatureTimestampTask {
            signatureTimestampLock.unlock()
            return await task.value ?? stale
        }
        let task = Task { await fetchSignatureTimestamp() }
        signatureTimestampTask = task
        signatureTimestampLock.unlock()
        let fetched = await task.value
        signatureTimestampLock.lock()
        signatureTimestampTask = nil
        if fetched == nil {
            signatureTimestampFailedAt = Date()
        }
        signatureTimestampLock.unlock()
        return fetched ?? stale
    }

    private static func fetchSignatureTimestamp() async -> Int? {
        guard let url = URL(
            string: "https://www.youtube.com/?hl=ja&gl=JP")
        else { return nil }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Client.web.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue("ja-JP,ja;q=0.9",
                         forHTTPHeaderField: "Accept-Language")
        // セッションのCookieを付けて、ログイン中のページの
        // ytcfgを読む（送信先はyoutube.comのみ）
        if Auth.hasCookieAuth {
            request.setValue(Settings.cookies,
                             forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await AppNetwork.session
                .data(for: request),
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

    private static func fetchPlayerJSON(
        videoID: String, client: Client, auth: PlayerAuth,
        retriedAfterRefresh: Bool = false, poToken: String? = nil,
        poTokenContext: PoTokenGenerator.Context = .guest,
        minInterval: TimeInterval = 0.8,
        restartedAfterAccountChange: Bool = false
    ) async throws -> (json: [String: Any], diag: AttemptDiag,
                       authApplied: Bool,
                       contentPoTokenContext:
                           PoTokenGenerator.Context?) {
        try Task.checkCancellation()
        var diag = AttemptDiag(label: label(client: client, auth: auth,
                                            poToken: poToken != nil))
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else {
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        var request = AppNetwork.request(url: url)
        request.httpMethod = "POST"
        // 既定60秒だと詰まった時に候補切替まで長く待つ
        request.timeoutInterval = 10
        // サムネイル等の通常取得より優先させる（再生開始の要）
        request.networkServiceType = .responsiveData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientNameHeader, forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        // 認証ヘッダー自体は送信直前に付ける。SAPISIDHASHは
        // timestamp入りで、visitorData取得・Cookie PO発行・
        // signatureTimestamp取得・レート制限待ちの前に作ると
        // 古いtimestampで送ることになるため。ここでは
        // visitorDataの文脈選択に使う見込みだけ判定する
        let accountScope = auth == .cookie ? Auth.cookieScope : ""
        let loginScope = auth == .oauth ? Auth.loginScope : ""
        func accountChanged() -> Bool {
            switch auth {
            case .cookie: return Auth.cookieScope != accountScope
            case .oauth: return Auth.loginScope != loginScope
            case .guest: return false
            }
        }
        var authApplied: Bool
        switch auth {
        case .guest:
            authApplied = false
        case .oauth:
            authApplied = OAuth.isLoggedIn
        case .cookie:
            authApplied = Auth.hasCookieAuth
        }
        try Task.checkCancellation()
        let isWebCookie = client == .web && auth == .cookie
        if client == .web {
            // 公式WEBと同じOrigin／Referer（末尾スラッシュ無しの
            // OriginはSAPISIDHASHのoriginと揃える）。データ取得側
            // （InnerTubeData）や視聴記録送信は付けていたが、
            // player経路だけ欠けていた
            request.setValue("https://www.youtube.com",
                             forHTTPHeaderField: "Origin")
            request.setValue(
                "https://www.youtube.com/watch?v=\(videoID)",
                forHTTPHeaderField: "Referer")
        }
        // visitorDataは実際に認証が付いたかで文脈を分ける。
        // WEB＋Cookie認証時はアカウント用（公式WEBは認証時も
        // 併送し、欠けるとUNPLAYABLE「ページを再読み込みする
        // 必要があります」になることがある。実測記録あり）、
        // ゲスト時はゲスト用。Cookie保存済みでもSAPISIDが無く
        // ゲスト扱いならゲスト用。TV＋OAuthだけはvisitorDataを
        // 混ぜるとセッション不整合になるため従来通り外す
        // （InnerTubeData側も同じ）。アカウント用が無い場合の
        // 取得は、候補へ実際に到達したここでのみ行う
        let visitorData: String
        if client == .tv {
            // TV文脈にはOAuth成功時も失敗時もvisitorDataを
            // 付けない（失敗時にゲスト用を混ぜない）
            visitorData = ""
        } else if authApplied, client != .web {
            visitorData = ""
        } else if authApplied {
            visitorData = await ensureVisitorData(account: true)
            try Task.checkCancellation()
        } else {
            visitorData = await ensureVisitorData(account: false)
            try Task.checkCancellation()
        }
        if !visitorData.isEmpty {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }

        // WEB＋Cookieだけ公式WEBの形に揃える残り2点:
        // signatureTimestamp（sts）とコンテンツ束縛PO Token。
        // PO Tokenは保存済みCookieを入れたログイン状態の
        // WebViewで発行したものだけを使う。呼び出し側から
        // 渡されたトークンは生成文脈をここで保証できないため
        // 使わず、Cookie文脈のキャッシュ／発行へ寄せる
        // （発行済みならキャッシュが即返る。サーバー履歴用
        // tracking取得もこの経路でログイン状態のトークンになる）。
        // PO Token設定OFF時は発行しない。stsが取れなければ
        // 付けずに送る（従来通り）
        var effectivePoToken = poToken
        var effectivePoTokenContext:
            PoTokenGenerator.Context? =
                poToken == nil ? nil : poTokenContext
        var signatureTimestamp: Int? = nil
        // SAPISIDが無くゲスト扱いのWEBでは、Cookie文脈POも
        // sts取得（Cookie付きホームページ）も行わない
        if isWebCookie, authApplied {
            effectivePoToken = nil
            effectivePoTokenContext = nil
            if Settings.poTokenEnabled {
                // Cookie文脈は事前発行しないため、候補へ実際に
                // 到達したここでログイン状態のminter初期化を
                // 最大3秒待つ。トークン無しのCookieリクエストを
                // 送るより、フォールバック候補で数秒待つ方が
                // bot判定を悪化させにくい
                effectivePoToken = await PoTokenGenerator.shared
                    .mintQuick(identifier: videoID,
                               timeoutSeconds: 3,
                               context: .cookie)
                if effectivePoToken != nil {
                    effectivePoTokenContext = .cookie
                }
                try Task.checkCancellation()
            }
            signatureTimestamp = await Self.signatureTimestamp()
            try Task.checkCancellation()
        }
        if effectivePoToken != nil {
            diag.label = label(client: client, auth: auth,
                               poToken: true)
        }
        // 待ちの間にアカウントが変わっていたら、旧アカウント
        // 前提のvisitorData・PO Tokenで送らず作り直す（1回だけ）
        if accountChanged() {
            if !restartedAfterAccountChange {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: retriedAfterRefresh,
                    poToken: poToken,
                    poTokenContext: poTokenContext,
                    minInterval: minInterval,
                    restartedAfterAccountChange: true)
            }
            diag.detail = L("アカウント切替のため中止")
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }

        var contextClient = client.contextClient
        if !visitorData.isEmpty {
            contextClient["visitorData"] = visitorData
        }
        var contentPlaybackContext: [String: Any] = [
            "html5Preference": "HTML5_PREF_WANTS",
        ]
        if let signatureTimestamp {
            contentPlaybackContext["signatureTimestamp"] =
                signatureTimestamp
        }
        var body: [String: Any] = [
            "context": ["client": contextClient,
                        "user": ["lockedSafetyMode": false]],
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
        if let effectivePoToken {
            body["serviceIntegrityDimensions"] =
                ["poToken": effectivePoToken]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        // レート制限: 直前のplayerリクエストから間隔を空ける
        let fetchStart = Date()
        try await waitForPlayerSlot(minInterval: minInterval)
        if accountChanged() {
            if !restartedAfterAccountChange {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: retriedAfterRefresh,
                    poToken: poToken,
                    poTokenContext: poTokenContext,
                    minInterval: minInterval,
                    restartedAfterAccountChange: true)
            }
            diag.detail = L("アカウント切替のため中止")
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        // 認証は送信直前に付ける（SAPISIDHASHのtimestampを
        // 新しく保つ。.oauth候補はTV文脈固定でBearerだけを
        // 付け、更新失敗時はCookieへ落とさずゲスト扱いにする）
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
            authApplied = Auth.applyCookie(to: &request)
            if !authApplied {
                diag.detail = L("CookieにSAPISIDが無い（ゲスト扱い）")
            }
        }
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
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
            try Task.checkCancellation()
            if auth == .oauth, authApplied, !retriedAfterRefresh,
               httpStatus == 401 || httpStatus == 403 {
                return try await fetchPlayerJSON(
                    videoID: videoID, client: client, auth: auth,
                    retriedAfterRefresh: true, poToken: poToken,
                    poTokenContext: poTokenContext,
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
        // 応答のvisitorDataは取得文脈に一致する側だけへ、
        // 空の場合のみ保存する。TV＋OAuth応答では保存しない
        if client != .tv,
           let visitor = (json["responseContext"]
               as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(
                visitor, account: authApplied,
                expectedAccountScope: authApplied && auth == .cookie
                    ? accountScope : nil)
        }
        diag.detail = (diag.detail.isEmpty ? "" : diag.detail + " ")
            + String(format: L("%.2f秒"), Date().timeIntervalSince(fetchStart))
        return (json, diag, authApplied, effectivePoTokenContext)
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
                return (audioURL, true,
                        expectedDuration(from: json, format: audio,
                                         url: audioURL),
                        .audioOnly,
                        contentLength(of: audio))
            }
        }

        // HLS（ライブ・通常動画とも IOS 文脈で返ることが多い）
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

    struct PlaybackInfo {
        var qualities: [QualityOption] = []
        var captionTracks: [CaptionTrackInfo] = []
        var isLive: Bool = false
        var isUpcoming: Bool = false
        var premiereDate: Date? = nil
    }

    /// 映像+音声合成の再生候補を抜く。映像はadaptiveFormatsの
    /// video/mp4・av01・平文URLのみ（VP9/VP9.2はAVPlayer
    /// 再生不可、webmも不可）。
    /// hdr=true: PQ/HLG（colorInfoの伝達関数）のHDR形式。
    /// hdr=false: HDRでないSDR形式（1080p超はHLSでは
    /// VP9 variantしか無く1080p止まりになる高さ用、
    /// 1080p以下はコーデック優先=VP9／AV1優先用）。
    /// 音声は最高ビットレートのaudio/mp4（AAC）を全候補で共用。
    /// ライブは対象外。高さごとに最高ビットレート1件へ絞る
    private static func hdrCandidates(
        from json: [String: Any], userAgent: String,
        gvsPoToken: String?,
        gvsPoTokenContext: PoTokenGenerator.Context = .guest,
        hdr: Bool = true,
        routeSource: StreamCandidate.RouteSource? = nil)
        -> [StreamCandidate] {
        if let details = json["videoDetails"] as? [String: Any],
           (details["isLive"] as? Bool) == true {
            return []
        }
        guard let streaming = json["streamingData"] as? [String: Any],
              let adaptive = streaming["adaptiveFormats"]
                  as? [[String: Any]] else { return [] }
        func bitrate(_ format: [String: Any]) -> Int {
            (format["bitrate"] as? Int)
                ?? (format["averageBitrate"] as? Int) ?? 0
        }
        guard let audio = adaptive.filter({
            (($0["mimeType"] as? String) ?? "").hasPrefix("audio/mp4")
                && $0["url"] is String
        }).max(by: { bitrate($0) < bitrate($1) }),
              let audioURLText = audio["url"] as? String,
              let audioURL = URL(string: audioURLText)
        else { return [] }
        func contentLength(_ format: [String: Any]) -> Int64? {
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
        let audioContentLength = contentLength(audio)
        // mimeTypeにcodecsが載らない応答でもAV1形式を
        // 取りこぼさないよう、既知のAV1 itagでも判定する
        // （SDR: 394〜401・571、HDR: 694〜702）
        let av1Itags: Set<Int> = [394, 395, 396, 397, 398, 399,
                                  400, 401, 571,
                                  694, 695, 696, 697, 698, 699,
                                  700, 701, 702]
        func formatHeight(_ format: [String: Any]) -> Int? {
            if let height = format["height"] as? Int, height > 0 {
                return height
            }
            if let height = format["height"] as? Double, height > 0 {
                return Int(height.rounded())
            }
            if let text = format["height"] as? String,
               let height = Int(text), height > 0 {
                return height
            }
            // heightが無い形式はqualityLabel（例: "2160p60"）から
            if let label = format["qualityLabel"] as? String {
                let digits = label.prefix { $0.isNumber }
                if let height = Int(digits), height > 0,
                   label.dropFirst(digits.count).hasPrefix("p") {
                    return height
                }
            }
            return nil
        }
        var bestByHeight: [Int: StreamCandidate] = [:]
        var bestBitrate: [Int: Int] = [:]
        for format in adaptive {
            let mime = (format["mimeType"] as? String) ?? ""
            let isAV1 = mime.contains("av01")
                || ((format["itag"] as? Int)
                    .map { av1Itags.contains($0) } ?? false)
            guard mime.hasPrefix("video/mp4"), isAV1,
                  let height = formatHeight(format),
                  let urlText = format["url"] as? String,
                  let url = URL(string: urlText) else { continue }
            let transfer = (((format["colorInfo"]
                as? [String: Any])?["transferCharacteristics"]
                as? String) ?? "").uppercased()
            let isHDR = transfer.contains("2084")
                || transfer.contains("B67")
                || transfer.contains("HLG")
                || ((format["qualityLabel"] as? String) ?? "")
                    .contains("HDR")
            let label: String?
            if hdr {
                guard isHDR else { continue }
                label = transfer.contains("2084") ? "PQ" : "HLG"
            } else {
                // SDRは全高さ分を候補に持つ。1080p以下を
                // 実際に使うのはコーデック優先=
                // VP9／AV1優先の時だけで、自動・avc1優先
                // では従来通りHLSで再生する
                guard !isHDR else { continue }
                label = nil
            }
            // bitrate表記が無い形式（0）でも候補から
            // 落とさない（同高さで表記のある形式があれば
            // そちらが勝つ）
            let rate = max(bitrate(format), 1)
            guard rate > (bestBitrate[height] ?? 0) else { continue }
            bestBitrate[height] = rate
            bestByHeight[height] = StreamCandidate(
                url: url, userAgent: userAgent,
                routeSource: routeSource,
                streamKind: .av1Composition,
                gvsPoToken: gvsPoToken,
                gvsPoTokenContext: gvsPoTokenContext,
                expectedDuration: expectedDuration(
                    from: json, format: format, url: url),
                hdrAudioURL: audioURL, hdrHeight: height,
                hdrLabel: label,
                hdrVideoContentLength: contentLength(format),
                hdrAudioContentLength: audioContentLength)
        }
        return bestByHeight.values.sorted {
            ($0.hdrHeight ?? 0) > ($1.hdrHeight ?? 0)
        }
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
            // 高さごとにSDR最高ビットレートと、再生可能な
            // HDR形式（AV1・PQ/HLG・平文URL。hdrCandidatesと
            // 同じ条件）の最高ビットレートを分けて持つ。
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

    /// timedtext（json3形式）を取得して字幕キューにする。
    /// 成否を診断へ記録する（HTTP／空／形状違い／成功件数。
    /// baseURLは動画IDを含むため記録せず、言語と
    /// 自動生成かどうかだけを残す）
    static func captionCues(track: CaptionTrackInfo) async -> [CaptionCue] {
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
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(
                for: AppNetwork.request(url: url))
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
