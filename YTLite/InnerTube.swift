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
        let url: URL
        let userAgent: String
        /// GVS（googlevideo取得）用セッション束縛PO Token。
        /// 取得できた候補ではストリームURLへ &pot= で付与する。
        var gvsPoToken: String? = nil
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
        /// 1080p超のSDR再生候補（AV1映像+AAC音声、高さ降順）。
        /// HLS内の1440p/2160p variantはVP9のみでAVPlayerが
        /// 無視し、H.264は1080pまでしか無いため、2160p等を
        /// 選んでもHLS経路では1080p止まりになる。HDRと同じ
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

    // MARK: - playerリクエストのレート制限

    /// playerリクエスト同士の最小間隔を保証するゲート。
    /// 短時間に連続解決するとbotフラグが付きやすいため、
    /// 先読み・フォールバック波も含めて間隔を空ける。
    private static let gateLock = NSLock()
    private static var lastPlayerRequestAt = Date.distantPast

    private static func waitForPlayerSlot(minInterval: TimeInterval) async throws {
        // 切替・先読み取消し後は枠を予約せず、後続候補も送らない
        try Task.checkCancellation()
        let minInterval = Settings.rateLimitEnabled ? minInterval : 0
        gateLock.lock()
        let now = Date()
        let earliest = lastPlayerRequestAt.addingTimeInterval(minInterval)
        let start = max(now, earliest)
        lastPlayerRequestAt = start
        gateLock.unlock()
        let wait = start.timeIntervalSinceNow
        if wait > 0 {
            // 待ち中の取消しを握り潰さない（以前はtry?で
            // キャンセル後もそのままplayerリクエストを送っていた）
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(wait * 1_000_000_000))
            } catch {
                // 自分が最後の予約なら枠を戻し、次動画の開始を
                // 送らなかったリクエスト分だけ遅らせない
                gateLock.lock()
                if lastPlayerRequestAt == start {
                    lastPlayerRequestAt =
                        start.addingTimeInterval(-minInterval)
                }
                gateLock.unlock()
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
    }

    /// 直近にplayerリクエストを送ったか（先読みの間引き判定用）
    static var secondsSinceLastPlayerRequest: TimeInterval {
        gateLock.lock()
        defer { gateLock.unlock() }
        return Date().timeIntervalSince(lastPlayerRequestAt)
    }

    /// audioOnly=true はMusic再生用。adaptiveFormatsの
    /// 音声のみ形式（audio/mp4）を選び、映像を取得しない。
    /// 音声形式が無い応答（ライブ等）では通常候補へ落とす
    static func resolvePlayback(videoID: String,
                                isPrefetch: Bool = false,
                                audioOnly: Bool = false) async -> PlaybackResolution {
        var resolution = PlaybackResolution()
        // クールダウン中はplayerリクエストを一切送らない
        let cooldown = cooldownRemainingMinutes
        if cooldown > 0 {
            resolution.error = ResolveError.diagnostic(
                L("再生できません\n診断: bot判定のためクールダウン中")
                + Lf("（あと約%@分playerリクエストを停止）\n", "\(cooldown)")
                + L("フラグが解けるまで待つか、回線を変えてください。"))
            return resolution
        }
        // 候補は逐次に試し、1本目で成功したら他を叩かない。
        // 以前は並行一斉取得で、動画1本に最大20回超のplayerリクエストが
        // 飛んでいた（botフラグの原因と推定）。
        let loggedIn = Settings.isLoggedIn
        // 認証付きはTVトークンと組み合わせが正しいTVHTML5のみ。
        // VISIONOS/IOS/ANDROID文脈+TVトークンはHTTP400確定（2026-12-14実機）。
        // Cookie認証はWEB文脈+SAPISIDHASH（yt-dlp系で最も確実とされる経路）。
        // VISIONOSゲストを先頭に。Cookie(WEB文脈)は通常動画だと
        // DASH/暗号化形式しか返らず平文ストリームが取れないことが多く、
        // 先頭に置くと毎回1リクエスト＋レート制限待ちを浪費して
        // 再生開始が遅れていた。bot判定時のフォールバックとして2番目に置く
        var wave1: [(Client, PlayerAuth)] = [(.visionOS, .guest)]
        if Settings.hasCookies { wave1.append((.web, .cookie)) }
        if OAuth.isLoggedIn { wave1.append((.tv, .oauth)) }
        var diags: [AttemptDiag] = []
        var tried = Set<String>()
        /// GVS用セッション束縛PO Tokenの並行発行（player取得と重ねる）
        var gvsMintTask: Task<String?, Never>? = nil
        // 解決を離れたら並行発行の待ちも止める。発行本体は
        // PoTokenGenerator側で裏継続し、完了分はキャッシュされる
        defer { gvsMintTask?.cancel() }

        /// 候補を1つずつ試し、成功したら即終了する
        func runWave(_ wave: [(Client, PlayerAuth)],
                     collectInfo: Bool, poToken: String? = nil,
                     gvsPoToken: String? = nil) async {
            for pair in wave {
                if Task.isCancelled { return }
                if !resolution.candidates.isEmpty { return }
                // Web(BotGuard)生成のPO Tokenはプラットフォーム束縛で、
                // IOS/ANDROID系クライアントには使えない（yt-dlp PO Token
                // Guide）。無効なattestationを付けると逆効果になり得るため、
                // Web系に近いVISIONOSにだけ付ける。
                let effectivePoToken = (pair.1 == .guest && pair.0 == .visionOS)
                    ? poToken : nil
                let key = label(client: pair.0, auth: pair.1,
                                poToken: effectivePoToken != nil)
                if tried.contains(key) { continue }
                tried.insert(key)
                do {
                    let (json, diag, authApplied) =
                        try await fetchPlayerJSON(
                            videoID: videoID, client: pair.0,
                            auth: pair.1,
                            poToken: effectivePoToken,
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
                    if collectInfo, pair.0 == .visionOS,
                       resolution.info == nil {
                        resolution.info = parsePlaybackInfo(json)
                    }
                    if resolution.tracking == nil {
                        // 認証を付けられなかった応答はゲスト扱い。
                        // ゲストtrackingは再生開始後に認証付き
                        // 応答のものへ差し替える
                        resolution.tracking = parsePlaybackTracking(
                            json, auth: authApplied ? pair.1 : .guest)
                    }
                    if !audioOnly, resolution.hdrCandidates.isEmpty {
                        resolution.hdrCandidates = hdrCandidates(
                            from: json,
                            userAgent: pair.0.userAgent,
                            gvsPoToken: gvsPoToken)
                    }
                    if !audioOnly, resolution.sdrHighCandidates.isEmpty {
                        resolution.sdrHighCandidates = hdrCandidates(
                            from: json,
                            userAgent: pair.0.userAgent,
                            gvsPoToken: gvsPoToken, hdr: false)
                    }
                    resolution.candidates.append(StreamCandidate(
                        url: stream.url, userAgent: pair.0.userAgent,
                        gvsPoToken: gvsPoToken,
                        audioOnlyFormat: stream.audioOnlyFormat,
                        expectedDuration: stream.expectedDuration))
                    // GVS用セッション束縛PO Tokenはplayerリクエストと
                    // 並行して発行中（gvsMintTask）。HDR／2160p等の
                    // 合成経路はトークン無しだと先頭約60秒分しか
                    // 取得できず403でSDRへ落ちるため、その候補が
                    // 使われ得る場合だけ発行完了まで待つ。
                    // HLSだけの再生は待たず、発行済みキャッシュが
                    // あればそれだけ受け取る（開始を止めない）
                    // 解決時点でGVS発行完了を待たない。
                    // HDR候補があるだけで最大10秒待つ形だと
                    // HDR開始が10秒超になる（実機報告）。
                    // VP9 HLS／従来HLSはトークン無しで開始でき、
                    // AV1合成へ落ちた場合はmakeHDRItem側で
                    // 発行を待つ（その頃にはキャッシュ済みの
                    // ことが多い）。ここでは発行済みだけ受け取る
                    var mintedToken: String? = nil
                    if Settings.poTokenEnabled, gvsPoToken == nil {
                        if !Settings.visitorData.isEmpty {
                            mintedToken = await PoTokenGenerator.shared
                                .cachedToken(
                                    identifier: Settings.visitorData)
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

        // visitorDataは安定した1つを使い続ける（公式クライアント同様）。
        // 無い場合だけ取得して保存する。毎回変えると同一IPから
        // 大量の別visitorに見えてbot判定されやすい。
        if Settings.visitorData.isEmpty {
            _ = await rotateVisitorData()
        }
        if Task.isCancelled { return resolution }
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
        // GVS用トークンはplayerリクエストの往復と並行して発行する
        // （成功後に直列で発行すると再生開始がその分遅れる）
        if Settings.poTokenEnabled, !Settings.visitorData.isEmpty {
            let visitorData = Settings.visitorData
            gvsMintTask = Task {
                // BotGuard初期化は数秒かかることがある。
                // 1秒で諦めるとHDR／2160p取得に必要な
                // GVS PO Tokenが付かないため長めに待つ
                // （playerリクエストと並行。待つかどうかは
                // 候補が揃った時点で決める）
                await PoTokenGenerator.shared.mintQuick(
                    identifier: visitorData, timeoutSeconds: 10)
            }
        }
        await runWave(wave1, collectInfo: true, poToken: contentPoToken)
        if Task.isCancelled { return resolution }
        if !resolution.candidates.isEmpty {
            clearCooldown()
            resolution.timing = diags.map(\.line).joined(separator: " / ")
            return resolution
        }

        // 第2波: まだ試していないゲスト文脈を逐次に（最大2本）
        await runWave([(.ios, .guest), (.androidVR, .guest)],
                      collectInfo: resolution.info == nil,
                      poToken: contentPoToken)
        if Task.isCancelled { return resolution }
        if !resolution.candidates.isEmpty {
            clearCooldown()
            return resolution
        }

        // bot判定時のvisitorDataローテーションはしない。
        // 調査結果（yt-dlp/他クライアント知見）: visitorDataは安定した
        // 1つを使い続けるのが正しく、判定後に新規visitorへ変えると
        // 同一IPから別visitorが現れた形になって悪化しやすい。
        // 追加のplayerリクエストも増えるため、ここで打ち切って
        // クールダウンに入る。
        // 最終手段: 最初のPO生成に失敗していた場合だけ、詳細診断付きで
        // 生成し直して再試行する（最初から付けている場合はここに来ない）
        if Settings.poTokenEnabled,
           resolution.candidates.isEmpty, contentPoToken == nil,
           diags.contains(where: { $0.playability == "LOGIN_REQUIRED" }) {
            let contentMint = await PoTokenGenerator.shared.mintDetailed(
                identifier: videoID, kind: "コンテンツ束縛")
            if Task.isCancelled { return resolution }
            diags.append(AttemptDiag(label: "PO Token",
                                     detail: contentMint.diagnostic))
            if let token = contentMint.token {
                await runWave([(.visionOS, .guest), (.ios, .guest)],
                              collectInfo: resolution.info == nil,
                              poToken: token)
            }
        }
        if Task.isCancelled { return resolution }
        if resolution.candidates.isEmpty {
            var lines = [L("再生できません"), Lf("診断: %@", "\(OAuth.diagnostic)")]
            lines.append(contentsOf: diags.map(\.line))
            // bot判定で全滅したらクールダウン開始（再試行で悪化させない）
            if Settings.cooldownEnabled,
               diags.contains(where: { $0.playability == "LOGIN_REQUIRED" }) {
                let minutes = startCooldown()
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
        } else {
            clearCooldown()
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


    /// ダウンロード用のPO Token（再生経路と同じ付け方）。
    /// 以前はダウンロードだけPO Token無しで、WEB(Cookie)候補の
    /// googlevideo URLをそのまま取得して403になっていた。
    private static func downloadPoTokens(videoID: String) async
        -> (content: String?, gvs: String?) {
        guard Settings.poTokenEnabled else { return (nil, nil) }
        let content = await PoTokenGenerator.shared.mintQuick(
            identifier: videoID)
        var gvs: String? = nil
        if !Settings.visitorData.isEmpty {
            gvs = await PoTokenGenerator.shared.mintQuick(
                identifier: Settings.visitorData)
        }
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

    /// ダウンロード用プログレッシブ形式（音声+映像一体、平文URL）の候補一覧。
    /// 1本目が403でも次を試せるよう、候補を全部返す。
    /// WEB(Cookie)はGVS PO Token必須で403になりやすいため最後に置く。
    static func progressiveCandidates(videoID: String,
                                      preferHigh: Bool = true)
        async -> [StreamCandidate] {
        if cooldownRemainingMinutes > 0 { return [] }
        let tokens = await downloadPoTokens(videoID: videoID)
        var attempts: [(Client, PlayerAuth)] = [
            (.visionOS, .guest), (.ios, .guest), (.androidVR, .guest),
        ]
        if Settings.hasCookies { attempts.append((.web, .cookie)) }
        var candidates: [StreamCandidate] = []
        var seen = Set<String>()
        for (client, auth) in attempts {
            if Task.isCancelled { return candidates }
            let poToken = (client == .visionOS && auth == .guest)
                ? tokens.content : nil
            guard let (json, _, _) = try? await fetchPlayerJSON(
                videoID: videoID, client: client, auth: auth,
                poToken: poToken),
                  isPlayable(json),
                  let streaming = json["streamingData"] as? [String: Any],
                  let formats = streaming["formats"] as? [[String: Any]]
            else { continue }
            // itag 22=720p / 18=360p。設定のダウンロード画質で優先順を変える
            for preferred in (preferHigh ? [22, 18] : [18, 22]) {
                for format in formats where (format["itag"] as? Int) == preferred {
                    if let urlText = format["url"] as? String,
                       let url = URL(string: urlText),
                       seen.insert(urlText).inserted {
                        candidates.append(StreamCandidate(
                            url: url, userAgent: client.userAgent,
                            gvsPoToken: tokens.gvs,
                            qualityLabel: qualityLabel(format),
                            estimatedBytes: estimatedBytes(format)))
                    }
                }
            }
        }
        return candidates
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
        if cooldownRemainingMinutes > 0 { return nil }
        let tokens = await downloadPoTokens(videoID: videoID)
        guard let (json, _, _) = try? await fetchPlayerJSON(
            videoID: videoID, client: .visionOS, auth: .guest,
            poToken: tokens.content),
              isPlayable(json),
              let streaming = json["streamingData"] as? [String: Any],
              let formats = streaming["adaptiveFormats"] as? [[String: Any]]
        else { return nil }
        func candidate(_ format: [String: Any]) -> StreamCandidate? {
            guard let urlText = format["url"] as? String,
                  let url = URL(string: urlText) else { return nil }
            return StreamCandidate(url: url,
                                   userAgent: Client.visionOS.userAgent,
                                   gvsPoToken: tokens.gvs,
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
              let audio = candidate(audioFormat) else { return nil }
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
        guard !Task.isCancelled,
              let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data))
                  as? [String: Any],
              let visitor = (json["responseContext"] as? [String: Any])?["visitorData"]
                  as? String, !visitor.isEmpty,
              !Task.isCancelled else { return false }
        Settings.visitorData = visitor
        return true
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
        guard Settings.serverHistoryEnabled, !Settings.historyPaused,
              Settings.isLoggedIn,
              cooldownRemainingMinutes == 0 else { return nil }
        var attempts: [(Client, PlayerAuth)] = []
        if Settings.hasCookies { attempts.append((.web, .cookie)) }
        if OAuth.isLoggedIn { attempts.append((.tv, .oauth)) }
        for (client, auth) in attempts {
            if Task.isCancelled { return nil }
            guard let (json, _, authApplied) =
                    try? await fetchPlayerJSON(
                        videoID: videoID, client: client, auth: auth,
                        minInterval: 2.0),
                  authApplied else { continue }
            // LOGIN_REQUIRED等の応答はゲスト同等なので使わない
            let state = (json["playabilityStatus"]
                as? [String: Any])?["status"] as? String
            guard state == nil || state == "OK" else { continue }
            if let tracking = parsePlaybackTracking(json, auth: auth),
               tracking.playbackURL != nil {
                return tracking
            }
        }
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
        var request = URLRequest(url: url)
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
        _ = try? await URLSession.shared.data(for: request)
    }

    private static func appendClientParams(
        _ components: inout URLComponents?, client: Client) {
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "c", value: client.clientName))
        items.append(URLQueryItem(name: "cver", value: client.clientVersion))
        items.append(URLQueryItem(name: "cbrver", value: client.clientVersion))
        components?.queryItems = items
    }

    private static func fetchPlayerJSON(
        videoID: String, client: Client, auth: PlayerAuth,
        retriedAfterRefresh: Bool = false, poToken: String? = nil,
        minInterval: TimeInterval = 0.8
    ) async throws -> (json: [String: Any], diag: AttemptDiag,
                       authApplied: Bool) {
        try Task.checkCancellation()
        var diag = AttemptDiag(label: label(client: client, auth: auth,
                                            poToken: poToken != nil))
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else {
            throw AttemptFailure(diag: diag, resolveError: .noStream)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // 既定60秒だと詰まった時に候補切替まで長く待つ
        request.timeoutInterval = 10
        // サムネイル等の通常取得より優先させる（再生開始の要）
        request.networkServiceType = .responsiveData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientNameHeader, forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")
        var authApplied = false
        switch auth {
        case .guest:
            break
        case .oauth:
            // .oauth候補はTV文脈固定。更新失敗時にCookieへ
            // 落とすとTV＋SAPISIDHASHの食い違いになるため、
            // Bearerだけを付け、失敗時はゲスト扱いにする
            // （Cookie候補はWEB文脈で別に試行済み）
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
            // 公式クライアントは再生ごとにcpn（client playback nonce）を
            // 送る。欠けていると非公式リクエストとして目立ちやすい。
            "cpn": Self.makeCPN(),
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

        // レート制限: 直前のplayerリクエストから間隔を空ける
        let fetchStart = Date()
        try await waitForPlayerSlot(minInterval: minInterval)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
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
                    minInterval: minInterval)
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

    /// audioOnlyFormatはadaptiveFormatsの音声のみ形式を
    /// 選んだ場合だけtrue（Musicキャッシュ保存の判定用）。
    /// expectedDurationはその形式の実長（長さ2倍誤認の補正用）
    private static func streamURL(from json: [String: Any],
                                  diag: AttemptDiag,
                                  audioOnly: Bool = false) throws
        -> (url: URL, audioOnlyFormat: Bool,
            expectedDuration: Double?) {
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
                                         url: audioURL))
            }
        }

        // HLS（ライブ・通常動画とも IOS 文脈で返ることが多い）
        if let hls = streaming["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hls) {
            return (hlsURL, false, nil)
        }

        // プログレッシブ形式（音声+映像一体）。signatureCipher のものは使えない。
        if let formats = streaming["formats"] as? [[String: Any]] {
            // itag 22 (720p) を優先、次に 18 (360p)
            for preferred in [22, 18] {
                for format in formats where (format["itag"] as? Int) == preferred {
                    if let urlText = format["url"] as? String,
                       let streamURL = URL(string: urlText) {
                        return (streamURL, false, nil)
                    }
                }
            }
            // それ以外の平文URL形式
            for format in formats {
                if let urlText = format["url"] as? String,
                   let streamURL = URL(string: urlText) {
                    return (streamURL, false, nil)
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
    /// hdr=false: HDRでない1080p超のSDR形式（HLSでは
    /// VP9 variantしか無く1080p止まりになる高さ用）。
    /// 音声は最高ビットレートのaudio/mp4（AAC）を全候補で共用。
    /// ライブは対象外。高さごとに最高ビットレート1件へ絞る
    private static func hdrCandidates(
        from json: [String: Any], userAgent: String,
        gvsPoToken: String?, hdr: Bool = true) -> [StreamCandidate] {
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
                // SDR高画質は1080p超だけ（以下はHLSで再生できる）
                guard !isHDR, height > 1080 else { continue }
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
                gvsPoToken: gvsPoToken,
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
