import SwiftUI
import Darwin
import Combine
import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// 再生位置だけを持つ小さな購読単位。0.25秒ごとの位置更新で
/// プレーヤー全体（PlayerView/MiniPlayerView）が
/// 再描画されないよう、シークバー・時間表示・プログレスだけが
/// これを購読する
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    /// バッファ済み割合 0〜1（公式のグレーのバッファバー用）
    @Published var bufferedFraction: Double = 0
    /// ライブ端からの遅れ（秒）。ライブ以外・不明時はnil
    @Published var liveBehind: Double? = nil
}

/// シークバーのドラッグ中位置だけを持つ小さな購読単位。
/// PlayerViewの@Stateに置くとドラッグのたびにプレーヤー全体
/// （ガラス・ジェスチャー層・オーバーレイ）が再評価され、
/// 指への追従自体が重くなるため、シークバーと時間表示だけが
/// これを購読する（PlaybackClockと同じ分離）。
/// PlayerView側は@Stateで参照だけ保持し購読しない。
/// 触るのはドラッグ処理と表示だけ（メインスレッド）なので
/// @MainActorは付けない（Viewの初期化から作るため）
final class ScrubState: ObservableObject {
    @Published var value: Double = 0
}

/// 現在の字幕行だけを持つ小さな購読単位。PlayerControllerの
/// @Publishedに置くと字幕が切り替わるたびにコントローラー
/// 購読者全員（プレーヤー全体・ミニプレーヤー・動画ページ）が
/// 再評価されるため、字幕オーバーレイだけがこれを購読する
/// （PlaybackClock／ScrubStateと同じ分離）
@MainActor
final class CaptionState: ObservableObject {
    @Published var text: String? = nil
}

/// AVPlayer の薄いラッパー。再生URL解決（InnerTube）から再生まで。
@MainActor
final class PlayerController: ObservableObject {
    @Published var isPlaying = false
    @Published var isLoading = false
    /// 再生開始後のバッファ待ちか（くるくる表示用）。
    /// サムネタップ直後の最初の読み込みでは表示せず、
    /// サムネイルを見せたまま繋ぐ（公式方式）。途中で
    /// バッファが切れた時だけ表示する
    @Published private(set) var isBuffering = false
    let clock = PlaybackClock()
    var currentTime: Double {
        get { clock.currentTime }
        set { clock.currentTime = newValue }
    }
    @Published var duration: Double = 0
    /// Music音声のみ形式の実長（秒、0=不明）。
    /// この形式（断片化MP4）はAVPlayerが長さを約2倍に
    /// 誤認し、曲が終わった後も無音のまま再生し続ける
    /// ことがあるため、表示長と終端を実長で補正する
    private var expectedDuration: Double = 0
    /// load時に曲情報から渡された実長（候補側で取れない時の予備）
    private var pendingExpectedDuration: Double = 0

    /// AVPlayerが返した長さを実長で補正する。
    /// 実長の1.5倍を超えていたら2倍誤認とみなして実長を返す
    private func correctedDuration(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 0 }
        if expectedDuration > 0, raw > expectedDuration * 1.5 {
            return expectedDuration
        }
        return raw
    }

    /// 再生位置を含む読み込み済み範囲の末尾（秒）。
    /// loadedTimeRangesの最後の範囲で計算すると、末尾の
    /// メタデータ等で遠い範囲が混ざった時に先読み量が
    /// 3000秒のように跳ね上がるため、位置を含む範囲だけ見る
    private func bufferedEnd(
        of item: AVPlayerItem, at time: Double) -> Double? {
        var result: Double? = nil
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = start + range.duration.seconds
            guard start.isFinite, end.isFinite,
                  start <= time + 1, end >= time else { continue }
            result = max(result ?? end, end)
        }
        return result
    }

    var bufferedFraction: Double {
        get { clock.bufferedFraction }
        set { clock.bufferedFraction = newValue }
    }
    @Published var errorMessage: String?
    @Published var rate: Float = Float(Settings.defaultRate)
    /// 実際に再生している速度（長押し2倍速中は2.0）。
    /// rateは選択中の速度で、長押し中も変わらないため、
    /// 弾幕の補間がこちらを見ないと1倍速で進んで0.25秒ごとに
    /// 位置補正で跳び、倍速時だけガタガタになっていた
    @Published private(set) var effectiveRate: Float =
        Float(Settings.defaultRate)
    /// 初回フレーム再生が始まったか（詳細取得を遅らせる判定用）
    @Published private(set) var playbackStarted = false
    @Published var qualities: [InnerTube.QualityOption] = []
    /// HDR再生が可能か（AV1 HDR形式、またはVP9 HW対応端末で
    /// HDR対応動画。端末のHDR表示対応も要る）。
    /// 画質選択のHDRトグルは常時表示し、falseの時は押せない
    @Published private(set) var hdrAvailable = false
    /// HDRトグルの現在値（設定に保存、初期ON）
    @Published private(set) var hdrEnabled = Settings.hdrPlayback
    /// 現在HDR経路で再生中ならその高さ（SDR経路ではnil）
    @Published private(set) var hdrActiveHeight: Int? = nil
    /// VP9 HLS経路が失敗して従来HLSへ落ちた動画では、
    /// 同じ再生で再試行しない（画質・HDRトグル・
    /// 再読み込みで解除）
    private var vp9Failed = false
    /// 候補試行の世代。画質／HDR切替で同じloadGenerationのまま
    /// 候補列を作り直すため、旧候補のKVO・タイムアウト・readyが
    /// 新候補を進めないようattempt単位で照合する
    private var attemptGeneration = 0
    /// 全候補が失敗したか。再読み込みで失効候補を繰り返さず
    /// 解決からやり直す判定に使う
    private var allAttemptsFailed = false
    private var candidatesResolvedAt: Date? = nil
    private var boosting = false
    private var boostWasPlaying = false
    @Published var selectedQualityHeight: Int? =
        Settings.defaultQualityHeight > 0 ? Settings.defaultQualityHeight : nil
    /// SponsorBlockのスキップ通知（表示用、数秒で消える）
    @Published var skipNotice: String? = nil
    /// SponsorBlock対象か（ショート側はOFFにする）
    var sponsorBlockEnabled = true
    private var sponsorSegments: [SponsorBlock.Segment] = []
    private var skipNoticeTask: Task<Void, Never>? = nil
    /// 候補準備タイムアウト。保持して候補切替・ready・
    /// 停止で取り消す（候補ごとにsleepタスクが積み上がらない）
    private var candidateTimeoutTask: Task<Void, Never>? = nil
    private var sponsorBlockTask: Task<Void, Never>? = nil
    private var captionTask: Task<Void, Never>? = nil
    private var delayedPlayTask: Task<Void, Never>? = nil
    private var mediaResetTask: Task<Void, Never>? = nil
    private var audioTracksTask: Task<Void, Never>? = nil

    /// 音声トラック一覧の取り直しを保持して行う。
    /// アイテム差し替えのたびに前の取り直しを取り消し、
    /// 古いアイテム向けの取得を積み上げない
    private func scheduleRefreshAudioTracks() {
        audioTracksTask?.cancel()
        audioTracksTask = Task { [weak self] in
            await self?.refreshAudioTracks()
        }
    }
    @Published var captionTracks: [InnerTube.CaptionTrackInfo] = []
    @Published var selectedCaptionID: String? = nil // nil=字幕OFF
    /// HLSマスターの音声レンディション（複数音声の吹き替え等）。
    /// AVPlayerのaudibleメディア選択グループから取るため、
    /// マニフェストに複数音声が含まれている場合だけ2件以上になる
    struct AudioTrackOption: Identifiable, Hashable {
        var id: String
        var label: String
        var languageCode: String?
    }
    @Published private(set) var audioTrackOptions:
        [AudioTrackOption] = []
    @Published private(set) var selectedAudioTrackID: String? = nil
    private var audibleGroup: AVMediaSelectionGroup?
    private var audibleMediaOptions:
        [String: AVMediaSelectionOption] = [:]
    /// ユーザーが選んだ音声トラック。画質／HDR切替・候補落下・
    /// 再読み込みでアイテムを作り直しても同じ言語へ戻す
    private var preferredAudioTrackID: String? = nil
    /// 再読み込みで解決からやり直す時に引き継ぐ音声トラック選択
    private var audioTrackRestoreID: String? = nil
    /// player応答adaptiveFormatsの音声トラック表示名（言語コード別）
    private var audioTrackInfoByLanguage:
        [String: InnerTube.AudioTrackInfo] = [:]
    let captionState = CaptionState()
    /// 字幕行の実体はcaptionState側（購読範囲を絞るため）。
    /// ここはコントローラー内部の読み書き用の転送だけ
    var currentCaption: String? {
        get { captionState.text }
        set { captionState.text = newValue }
    }
    @Published var chapters: [Chapter] = []
    @Published var ended = false
    @Published var premiereDate: Date? = nil
    @Published var isUpcoming = false
    private var captionCues: [InnerTube.CaptionCue] = []

    /// 本線プレーヤー。クロスフェード完了時は待機側
    /// プレーヤーがこちらへ昇格するため差し替え可能にする
    /// （映像レイヤー側は更新のたびに読み直す）
    private(set) var player = AVPlayer()

    /// 細かい音量のアプリ側ゲイン（0〜1）。
    /// 実効音量＝システム音量×この値。クロスフェード中は
    /// フェードの音量に掛け合わせる
    private(set) var appVolumeGain: Float = 1

    func setAppVolumeGain(_ gain: Float) {
        appVolumeGain = min(max(gain, 0), 1)
        if !musicCrossfadeActive {
            player.volume = effectiveVolumeGain
        }
    }

    /// 音量均一化のゲイン。目標より大きい分だけ下げる
    /// （小さい曲は上げない。公式と同じ方式）。
    /// 候補に値が無いキャッシュ再生は保存済みの値を使う
    private func loudnessGain(
        candidate: InnerTube.StreamCandidate?,
        videoID: String?) -> Float {
        guard Settings.musicLoudnessEnabled else { return 1 }
        let db = candidate?.loudnessDb ?? videoID.flatMap { id in
            MusicCacheStore.shared.items
                .first { $0.id == id }?.loudnessDb
        }
        guard let db, db > 0 else { return 1 }
        return Float(pow(10, -min(db, 24) / 20))
    }

    /// 細かい音量×音量均一化の実効ゲイン（本線用）
    var effectiveVolumeGain: Float {
        appVolumeGain * loudnessGain(
            candidate: currentStreamCandidate,
            videoID: currentVideoID)
    }

    /// 待機側（クロスフェード先）の実効ゲイン
    private var standbyVolumeGain: Float {
        appVolumeGain * loudnessGain(
            candidate: standby?.candidate,
            videoID: standby?.video.id)
    }

    /// 設定変更・候補切替時に本線の音量へ反映する
    func refreshVolumeGain() {
        if !musicCrossfadeActive {
            player.volume = effectiveVolumeGain
        }
    }
    /// 再生したい意図（ユーザーの再生/一時停止操作とautoplayで決まる）。
    /// isPlayingは実rate由来で、読み込み中・stall中はrate=0になり
    /// falseへ落ちるため、再開判定にisPlayingを使うと開始要求が
    /// 失われる（サムネタップで再生が始まらない不具合の真因）。
    private var wantsToPlay = false
    /// 再生中か（読み込み・stall中含む）。通信量HUDが
    /// バックグラウンドで加算するか判定するために使う。
    /// isPlayingは実rate由来でstall中にfalseへ落ちるため、
    /// 意図側（wantsToPlay）で見る
    var isPlaybackActive: Bool { wantsToPlay && !ended }
    /// シークの世代。古いシークの完了通知で再開判定しないため
    private var seekGeneration = 0
    /// 実行中シークの目標位置。完了前に位置監視（0.25秒ごと）が
    /// シーク前の位置を書き戻すと、バーが一度戻ってから進む
    /// ように見えて反応が悪く感じられるため、その間は
    /// 目標位置を保持する
    private var pendingSeekTarget: Double? = nil
    private var pendingSeekStartedAt = Date.distantPast
    /// シーク後の再開監視。automaticallyWaits=falseのため
    /// 未バッファ位置（10秒戻し等、後方セグメントは破棄
    /// 済み）へのシークではrateが落ちたまま戻らず、位置
    /// 監視（0.25秒ごと）は位置が止まると呼ばれないため
    /// 安全網も効かず止まり続ける。実際に再生状態になる
    /// まで短時間だけ見張って再開を掛け直す
    private var seekResumeTask: Task<Void, Never>? = nil
    /// ±10秒スキップ連打の保留目標。連打中は目標時刻だけ
    /// 加算し、0.3秒止まったら1回だけシークする（連打の
    /// たびに未バッファ位置への読み込みを始めないため）。
    /// 表示時刻は保留目標へ即追従させる
    private var coalescedSeekTarget: Double? = nil
    private var coalescedSeekTask: Task<Void, Never>? = nil
    private var coalescedSeekGeneration = 0

    /// 保留中の連打シークを破棄する（通常シーク・曲切替・
    /// 停止で、古い目標が後から効かないように）
    private func cancelCoalescedSeek() {
        coalescedSeekGeneration += 1
        coalescedSeekTask?.cancel()
        coalescedSeekTask = nil
        coalescedSeekTarget = nil
    }
    /// 無進捗監視。アイテムがreadyToPlayになっても
    /// 再生位置が進まない形で止まることがあり、準備
    /// タイムアウトはready前しか見ていないため、そのまま
    /// だと次の候補へ落ちずに止まり続ける。位置が進まない
    /// 状態が続いたら失敗として次の候補へ落とす
    private var stallWatchdogTask: Task<Void, Never>? = nil
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var candidates: [InnerTube.StreamCandidate] = []
    private var attempts: [(candidate: InnerTube.StreamCandidate, proxied: Bool)] = []
    /// 現在試している取得経路（再生開始診断の表示用）
    private var currentAttemptProxied = true
    /// 取得経路の切替で再生位置を失わないための復帰位置
    private var pendingResumeTime: Double = 0
    private var streamLoader: StreamProxyLoader?
    /// Musicキャッシュ流用キャプチャのローダー保持
    private var captureLoader: MusicCacheCaptureLoader?

    /// キャプチャローダーを手放す。URLSessionがdelegate
    /// （ローダー自身）を保持するため、nil代入だけでは
    /// 循環参照で解放されず取得も止まらない。手放す
    /// 箇所は必ずここを通す
    private func releaseCaptureLoader() {
        captureLoader?.invalidate()
        captureLoader = nil
    }
    /// Music再生のキャッシュ対象判定用コンテキスト。
    /// MusicViewがload時に渡し、通常再生ではnil
    private var musicCacheContext:
        (video: VideoItem, sourceBrowseID: String?)?
    private var lastLoaderStatus: String = ""
    /// lastLoaderStatusがどの候補の取得状態か。動画・候補を
    /// またいで前候補のHTTP状態を現在候補のものとして出さない
    private var lastLoaderStatusCandidateURL: URL? = nil
    private func loaderStatus(
        for attempt: (candidate: InnerTube.StreamCandidate,
                      proxied: Bool)) -> String {
        lastLoaderStatusCandidateURL == attempt.candidate.url
            ? lastLoaderStatus : ""
    }
    private var currentLoaderStatus: String {
        guard let candidate = currentStreamCandidate else { return "" }
        return lastLoaderStatusCandidateURL == candidate.url
            ? lastLoaderStatus : ""
    }
    /// VP9 HLS候補が失敗した時の理由と取得状態。
    private var vp9FailureStatus: String = ""
    /// 次候補へ落ちた時の再生エラー診断（errorCommentを
    /// 短縮したもの。sanitizedErrorComment参照）。
    /// VP9以外の候補（通常HLS等）が失敗して
    /// 次候補で再生できた場合、統計の「取得状態」が
    /// 次候補側のHTTP状態で上書きされ、なぜ落ちたか
    /// 分からなくなるため別に保持する
    private var lastFailureDiagnostic: String = ""
    private var candidateIndex = 0
    private var loadGeneration = 0
    /// stall／候補落下の診断用カウンタ（loadごとに数え直す）。
    /// 再生開始診断はready時だけ更新されていたため、止まった
    /// 場合に「開始は成功した」古い記録しか残らなかった
    private var stallCount = 0
    private var candidateFallCount = 0
    private var lastStallDiagAt = Date.distantPast

    /// 候補の診断表記（URL・ID・トークン値は含めない）
    private func attemptDiagText(
        _ attempt: (candidate: InnerTube.StreamCandidate,
                    proxied: Bool)) -> String {
        let candidate = attempt.candidate
        let kind: String
        if candidate.audioOnlyFormat {
            kind = "audioOnly"
        } else if candidate.isVP9HLS {
            kind = "vp9HLS"
        } else if candidate.isFilteredHLS {
            kind = "filteredHLS"
        } else {
            kind = "hls/progressive"
        }
        var text = kind
            + "/" + (effectiveProxied(attempt) ? "中継" : "直接")
        if let source = candidate.routeSource {
            let authName: String
            switch source.auth {
            case .guest: authName = "guest"
            case .oauth: authName = "oauth"
            case .cookie: authName = "cookie"
            }
            text += "/src=\(source.clientName)/\(authName)"
        }
        return text
    }

    /// 位置とバッファ量の診断表記
    private func bufferDiagText(item: AVPlayerItem?) -> String {
        let position = player.currentTime().seconds
        let positionText = position.isFinite
            ? String(format: "%.1f", position) : "不明"
        guard let item else {
            return "pos=\(positionText)s buffer=アイテム無し"
        }
        let ahead = position.isFinite
            ? bufferedEnd(of: item, at: position)
                .map { max($0 - position, 0) }
            : nil
        return "pos=\(positionText)s"
            + " bufferAhead="
            + (ahead.map { String(format: "%.1f", $0) }
               ?? "不明") + "s"
            + " empty=\(item.isPlaybackBufferEmpty)"
            + " likelyKeepUp="
            + "\(item.isPlaybackLikelyToKeepUp)"
    }

    /// errorLogの要約（errorCommentは短縮・伏字済みの形だけ）
    private func errorLogDiagText(item: AVPlayerItem?) -> String {
        guard let item, let log = item.errorLog(),
              let last = log.events.last else {
            return "errorLog=無し"
        }
        var text = "errorLog events=\(log.events.count)"
            + " last=\(last.errorDomain)"
            + "/\(last.errorStatusCode)"
        if let comment = Self.sanitizedErrorComment(
            last.errorComment) {
            text += " " + comment
        }
        return text
    }

    /// stall・候補落下・最終失敗をDiag.stallへ記録し、
    /// 再生開始診断（Diag.playback）も同じ内容で更新する
    /// （ready時の「準備完了」だけが残らないように）
    private func recordStallDiag(
        event: String,
        attempt: (candidate: InnerTube.StreamCandidate,
                  proxied: Bool),
        item: AVPlayerItem?, extra: String = "") {
        let loader = loaderStatus(for: attempt)
        let line = "\(event): stall回数=\(stallCount)"
            + " 落下回数=\(candidateFallCount)"
            + " 候補=\(attemptDiagText(attempt))"
            + " " + bufferDiagText(item: item)
            + " " + errorLogDiagText(item: item)
            + " loader=" + (loader.isEmpty ? "無し" : loader)
            + (extra.isEmpty ? "" : " " + extra)
        Diag.record(Diag.stall, line)
        Settings.playbackDebug = line
            + " / 解決: " + resolveTiming
    }

    /// 試した候補列の要約（最終状態の切り分け用）
    private func attemptsDiagText() -> String {
        attempts.map { attemptDiagText($0) }
            .joined(separator: " → ")
    }
    /// 再生開始の段階別計測（設定の再生開始診断用）
    private var loadStartedAt = Date()
    private var resolveFinishedAt: Date?
    private var readyAt: Date?
    private var resolveTiming = ""
    private var firstFrameRecorded = false
    /// 開始直後のビットレート上限を外すタスク（準備完了直後に
    /// 外すとvariant切替で初回セグメントを取り直し得るため遅らせる）
    private var uncapTask: Task<Void, Never>?
    /// 開始時画質制限（480p30上限）が効いているか。
    /// 再生開始から2秒で外し、通常の画質選択へ戻す
    private var startupCapActive = false
    private var startupCapTask: Task<Void, Never>?
    @Published private(set) var currentVideoID: String?
    /// 現在の再生が音声のみか（Music再生）。同じ動画でも
    /// 通常再生と音声のみでは候補が違うため、切替時は
    /// 同じIDでも読み直す。先読みキャッシュも分ける
    @Published private(set) var currentAudioOnly = false
    /// バックグラウンド音声継続のため映像トラックを
    /// 無効化中か。PiP無しのバックグラウンド移行では
    /// 映像描画が止まる切り替えで音声まで一瞬止まるため、
    /// 非アクティブ化の時点で先に映像だけ止める。
    /// アイテム差し替え（次動画・候補切替・再読み込み）でも
    /// 前面復帰までは無効化を維持するため、希望状態として持ち、
    /// 新アイテム・ready・再生中の定期確認で再適用する
    private(set) var videoTracksDisabledForBackground = false

    /// 映像トラックの無効化／再有効化を切り替える。
    /// 実際にトラックへ効いたかは診断に件数を残す
    /// （HLSではトラック一覧が空・assetTrack無しの
    /// 形があり、その場合は無効化できていない）
    func setVideoTracksDisabledForBackground(_ disabled: Bool) {
        let changed = videoTracksDisabledForBackground != disabled
        videoTracksDisabledForBackground = disabled
        let counts = applyVideoTrackState(to: player.currentItem)
        if changed {
            var line = "backgroundVideoTrack: "
                + (disabled ? "disable" : "enable")
                + " tracks=\(counts.total)"
                + " video=\(counts.video)"
                + " disabled=\(counts.disabled)"
            // 同じ枠に併記されたautoPiP行を上書きで
            // 消さない（設定OFFでもPiPが始まる事象の
            // 切り分けに必要だったが、enable記録で
            // 消えていた）
            if let existing = Diag.body(Diag.background),
               let autoPiP = existing
                   .components(separatedBy: " / ")
                   .first(where: {
                       $0.hasPrefix("autoPiP:")
                   }) {
                line += " / " + autoPiP
            }
            Diag.record(Diag.background, line)
        }
    }

    /// 希望状態をアイテムの映像トラックへ適用する
    @discardableResult
    private func applyVideoTrackState(
        to item: AVPlayerItem?
    ) -> (total: Int, video: Int, disabled: Int) {
        guard let item else { return (0, 0, 0) }
        var video = 0
        var disabled = 0
        for track in item.tracks {
            guard track.assetTrack?.mediaType == .video
            else { continue }
            video += 1
            let shouldEnable = !videoTracksDisabledForBackground
            if track.isEnabled != shouldEnable {
                track.isEnabled = shouldEnable
            }
            if !track.isEnabled { disabled += 1 }
        }
        return (item.tracks.count, video, disabled)
    }

    /// 現在試している再生候補。Musicのプレイリスト曲
    /// キャッシュが、解決済みの音声URLをそのまま使って
    /// 保存するために読む（追加のplayerリクエストを出さない）。
    /// ローカルファイル再生時はnil
    @Published private(set) var currentStreamCandidate:
        InnerTube.StreamCandidate?
    /// ローカルファイル再生中のファイルURL（再読み込みで
    /// 同じファイルをアイテムから作り直すため）。ストリーム
    /// 再生ではnil
    private var currentFileURL: URL?
    /// 再読み込みで解決からやり直す時に、読み直し後の
    /// 再生位置として引き継ぐ値（loadが捕捉して消費する）
    private var reloadResumeTime: Double?
    /// 引き継ぎ値（位置・字幕・音声トラック）の対象動画。
    /// 同一動画の早期returnでは消費せず残すため、別の
    /// 動画のloadへ誤って適用しないよう対象を保持する
    private var reloadHandoffVideoID: String?
    /// AVFoundation -11819（メディア基盤リセット）の自動再試行回数
    private var mediaResetRetryCount = 0
    /// 再読み込みで解決からやり直す時に引き継ぐ字幕選択。
    /// pending=trueの間だけ有効で、id=nilは字幕OFFの保持
    private var captionRestorePending = false
    private var captionRestoreID: String?
    /// 終端で頭に戻して再生し直す（ショート用）
    var loopEnabled = false
    private weak var readyHandledItem: AVPlayerItem?
    private weak var failedHandledItem: AVPlayerItem?
    /// 先読み済み再生解決結果（候補＋画質・字幕等のメタ情報）
    private var prefetched: [String: InnerTube.PlaybackResolution] = [:]
    /// 先読み・解決済み候補の取得時刻（再オープンの再利用期限判定）
    private var prefetchedAt: [String: Date] = [:]

    /// 解決キャッシュは32件まで持ち、超えたら古い順に
    /// 1件ずつ消す（全消しだとスキップ往復で再解決が
    /// 増えてbot判定に近づくため）
    private func trimPrefetched() {
        while prefetched.count > 32,
              let oldest = prefetchedAt.min(
                by: { $0.value < $1.value })?.key {
            prefetched[oldest] = nil
            prefetchedAt[oldest] = nil
        }
    }
    private var prefetching = Set<String>()
    private var prefetchTask: Task<Void, Never>? = nil

    // MARK: Musicクロスフェード＋次曲プリロード
    /// 待機側に読み込み済みの次曲。フェード完了で
    /// 待機側プレーヤーごと本線へ昇格する
    private struct StandbyTrack {
        var video: VideoItem
        /// キュー内の位置。同じ曲が複数ある場合に
        /// 昇格先を取り違えないよう曲IDと併せて持つ
        var queueIndex: Int
        var sourceBrowseID: String?
        var fileURL: URL?
        var expectedDuration: Double
        var candidate: InnerTube.StreamCandidate?
        var resolution: InnerTube.PlaybackResolution?
        /// 候補URLの解決時刻。解決キャッシュと同じ
        /// 600秒を過ぎたら古いURLとして使わない
        /// （キャッシュファイル再生はnilで期限なし）
        var resolvedAt: Date?
        var item: AVPlayerItem
        var loader: StreamProxyLoader?
        var isStale: Bool {
            guard fileURL == nil, let resolvedAt else {
                return false
            }
            return Date().timeIntervalSince(resolvedAt) >= 600
        }
    }
    private var standbyPlayer: AVPlayer?
    private var standby: StandbyTrack?
    private var standbyTask: Task<Void, Never>? = nil
    private var standbyTaskVideoID: String?
    private var standbyTaskQueueIndex: Int?
    private var standbyGeneration = 0
    private var standbyStatusObservation:
        NSKeyValueObservation?
    /// プリロード失敗の再試行抑制（解決の連打でbot判定に
    /// 近づかないよう、同じ曲は60秒空ける）
    private var standbyFailureAt: [String: Date] = [:]
    /// クロスフェード実行中か（音量ランプ中）
    private(set) var musicCrossfadeActive = false
    private var crossfadeTask: Task<Void, Never>? = nil
    private weak var fadingOutItem: AVPlayerItem?
    /// 昇格完了時にキュー側（MusicView）へ知らせる。
    /// 引数は昇格した曲IDとキュー位置（同じ曲が複数
    /// ある場合の取り違え防止）。キュー位置・セッション
    /// 表示の更新はキューを持つ側で行う
    var crossfadePromotionHandler: ((String, Int) -> Void)?
    /// シーク回数。MusicView側が終端へのシーク直後に
    /// クロスフェードを始めないよう照合に使う
    private(set) var seekCounter = 0
    /// 現在のloadの解決タスク。動画切替・停止・ローカル再生で
    /// キャンセルし、旧動画のplayerリクエストを次候補まで
    /// 進ませない（世代判定だけでは通信自体は止まらなかった）
    private var loadTask: Task<Void, Never>? = nil
    private var lastPrefetchAt = Date.distantPast
    /// 視聴記録（サーバー履歴）用。解決応答のplaybackTrackingと、
    /// 再生ごとに固定するcpn。設定OFF・未ログイン時は送らない
    /// （InnerTube.reportWatchHistory側でも判定する）
    private var tracking: InnerTube.PlaybackTracking?
    private var trackingCPN = ""
    private var trackingReported = false
    private var trackingTask: Task<Void, Never>? = nil
    private var lastWatchtimeReportAt = Date.distantPast
    private var lastWatchtimePosition: Double = 0

    /// 先読みキャッシュのキー。音声のみ（Music）と通常再生で
    /// 候補が違うため、同じ動画でも混ざらないようにする。
    /// Musicは音質設定を変えたら古い音質の先読みを使わない。
    /// ログイン状態も含め、アカウント切替後に
    /// 解決結果を再利用しない
    private static func prefetchKey(videoID: String,
                                    audioOnly: Bool) -> String {
        let base = audioOnly
            ? videoID + "#audio#\(Settings.musicAudioQualityKbps)"
            : videoID
        return base + "#" + Auth.loginScope
    }

    /// 次に再生する動画の解決結果だけを事前解決しておく。
    /// アイテム・ローダーまでは作らない（最小構成）。
    /// botフラグ対策で控えめに: 3秒待ってから、先読み同士は
    /// 10秒以上空け、直近にplayerリクエストを送っていたら見送る
    func prefetch(videoID: String, audioOnly: Bool = false) {
        let key = Self.prefetchKey(videoID: videoID,
                                   audioOnly: audioOnly)
        let suppress = Settings.prefetchSuppressionEnabled
        guard prefetched[key] == nil,
              prefetching.isEmpty,
              InnerTube.cooldownRemainingMinutes == 0,
              currentVideoID != videoID,
              !suppress
                || Date().timeIntervalSince(lastPrefetchAt) > 10
        else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            if suppress {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            guard let self, !Task.isCancelled,
                  self.currentVideoID != videoID,
                  InnerTube.cooldownRemainingMinutes == 0,
                  !suppress
                    || InnerTube.secondsSinceLastPlayerRequest > 5
            else { return }
            self.lastPrefetchAt = Date()
            self.prefetching.insert(key)
            let resolution = await InnerTube.resolvePlayback(
                videoID: videoID, isPrefetch: true,
                audioOnly: audioOnly)
            self.prefetching.remove(key)
            guard !Task.isCancelled,
                  !resolution.candidates.isEmpty else { return }
            self.prefetched[key] = resolution
            self.prefetchedAt[key] = Date()
            self.trimPrefetched()
        }
    }

    /// attempt指定だけでなく、VP9絞り込み・HDR variant
    /// 除外で強制的にプロキシ経由になる場合も中継として扱う
    private func effectiveProxied(
        _ attempt: (candidate: InnerTube.StreamCandidate,
                    proxied: Bool)) -> Bool {
        attempt.proxied || attempt.candidate.isFilteredHLS
            || excludesHDRVariants(attempt.candidate)
    }

    /// HDRオフ時に従来HLSマスターからHDR variantを外す
    /// 必要があるか。補助デコーダ登録後はVP9 HLS候補が失敗して従来HLSへ落ちてもAVPlayerが
    /// VP9.2 HDR variantを自分で選んで再生するため、
    /// 外さないとHDRオフでもHDR再生になる（2160p選択・
    /// HDRオフで映像コーデックVP9・PQ HDRの実機統計）。
    /// ショート・MusicはHDRトグル対象外なので除く。
    /// HDR対応が分かっている動画だけに絞り、SDR動画では
    /// 直接取得のままにする
    private func excludesHDRVariants(
        _ candidate: InnerTube.StreamCandidate) -> Bool {
        !hdrEnabled && sponsorBlockEnabled
            && !candidate.audioOnlyFormat
            && !candidate.isFilteredHLS
            && (candidate.url.path.contains("manifest")
                || candidate.url.pathExtension == "m3u8")
            && qualities.contains { $0.isHDRSupported }
    }

    /// 候補URLから再生アイテムを作る。VP9絞り込み・
    /// HDR variant除外の時だけ中継ローダー経由にする
    private func makeAsset(
        url: URL,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        forceProxy: Bool = false,
        captureWriter: MusicCacheCaptureWriter? = nil
    ) -> (AVURLAsset, StreamProxyLoader?) {
        let asset: AVURLAsset
        var loader: StreamProxyLoader?
        if let captureWriter {
            // Musicキャッシュ対象曲は再生取得を中継して
            // そのまま保存へ流用する（追加取得なし）
            let capture = MusicCacheCaptureLoader(
                candidate: attempt.candidate,
                writer: captureWriter)
            let candidateURL = attempt.candidate.url
            capture.onStatus = { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastLoaderStatus = status
                    self.lastLoaderStatusCandidateURL = candidateURL
                }
            }
            // 再読み込み等で同じwriterのままローダーだけ
            // 作り直す場合、旧ローダーを先に止める
            // （上書きだけだと旧sessionがリークする）
            releaseCaptureLoader()
            captureLoader = capture
            asset = AVURLAsset(
                url: MusicCacheCaptureLoader.proxied(url),
                options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        AppNetwork.userAgentHeader: attempt.candidate.userAgent,
                    ],
                    AVURLAssetHTTPCookiesKey: [HTTPCookie](),
                ])
            asset.resourceLoader.setDelegate(
                capture, queue: MusicCacheCaptureLoader.queue)
        } else if attempt.proxied || forceProxy {
            // マスター書き換えが要る候補だけURLSession経由の
            // プロキシローダーで取得する（APIと同じ経路・UA）
            let proxyLoader = StreamProxyLoader()
            proxyLoader.userAgent = attempt.candidate.userAgent
            // VP9候補はマスターの絞り込みが要るため、
            // 選択条件をローダーへ渡す（通常候補ではnil）
            if let vp9HDR = attempt.candidate.vp9HLSHDR {
                proxyLoader.hlsSelection = .vp9(
                    hdr: vp9HDR,
                    maxHeight: attempt.candidate.vp9MaxHeight)
            }
            // HDRオフの従来HLSは、マスターからHDR variantを
            // 外してSDRだけをAVPlayerへ渡す
            proxyLoader.excludeHDRVariants =
                excludesHDRVariants(attempt.candidate)
            let candidateURL = attempt.candidate.url
            proxyLoader.onStatus = { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastLoaderStatus = status
                    self.lastLoaderStatusCandidateURL = candidateURL
                }
            }
            loader = proxyLoader
            // プレイリスト内のセグメントはhttpsのまま残し
            // AVPlayerに直接取らせる（カスタムスキームの
            // セグメントは-12881で失敗するため）ので、
            // 直接取得時と同じUAをアセットにも載せる
            asset = AVURLAsset(
                url: StreamProxyLoader.proxied(url),
                options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        AppNetwork.userAgentHeader: attempt.candidate.userAgent,
                    ],
                    // 共有Cookieストアを読ませない明示。
                    // CDN取得にCookieは付けない（ゲスト／
                    // アカウントの結び付け防止）
                    AVURLAssetHTTPCookiesKey: [HTTPCookie](),
                ])
            asset.resourceLoader.setDelegate(
                proxyLoader, queue: StreamProxyLoader.queue)
        } else {
            asset = AVURLAsset(
                url: url,
                options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        AppNetwork.userAgentHeader: attempt.candidate.userAgent,
                    ],
                    // 共有Cookieストアを読ませない明示。
                    // CDN取得にCookieは付けない（ゲスト／
                    // アカウントの結び付け防止）
                    AVURLAssetHTTPCookiesKey: [HTTPCookie](),
                ])
        }
        return (asset, loader)
    }

    private func makeItem(
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        captureWriter: MusicCacheCaptureWriter? = nil
    ) -> (AVPlayerItem, StreamProxyLoader?) {
        // VP9候補は直接取得だとマスターを絞り込めず
        // AVPlayerが希望コーデックのvariantを選ばないため、
        // 必ずプロキシローダー経由にする。HDRオフで
        // HDR variantを外す場合も同じ理由でプロキシ経由に
        // する（直接取得だとマスターを書き換えられない）
        let (asset, loader) = makeAsset(
            url: attempt.candidate.url, attempt: attempt,
            forceProxy: attempt.candidate.isFilteredHLS
                || excludesHDRVariants(attempt.candidate),
            captureWriter: captureWriter)
        let item = AVPlayerItem(asset: asset)
        // 音声のみ形式は長さ2倍誤認で後半が無音再生になる
        // ため、実長で終端を切る（実長の僅かな切り捨てで
        // 末尾が欠けないよう0.5秒だけ余裕を持たせる）
        if attempt.candidate.audioOnlyFormat,
           let expected = attempt.candidate.expectedDuration,
           expected > 0 {
            item.forwardPlaybackEndTime = CMTime(
                seconds: expected + 0.5, preferredTimescale: 600)
        }
        // 開始直後は短めにして初回フレームを早くし、再生開始後に
        // 長くして安定させる。1秒まで縮めた回は開始が悪化した
        // （2.7秒→3.38秒）ため3秒へ戻す
        item.preferredForwardBufferDuration = 3
        applyQuality(to: item, candidate: attempt.candidate)
        return (item, loader)
    }

    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    init() {
        // バッファが十分になるまで待たず、最初のフレームで再生開始する
        // （trueだと開始が数秒遅れる。止まったらstall通知で再開する）
        player.automaticallyWaitsToMinimizeStalling = false
        attachTimeObserver()
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self,
                      let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem,
                      self.wantsToPlay else { return }
                // 最初の読み込み中（playbackStarted前）は出さない
                if self.playbackStarted {
                    self.isBuffering = true
                }
                self.stallCount += 1
                // stall通知が連続する場合は記録を間引く
                // （回数は次回記録に累計で出る）
                if self.stallCount == 1
                    || Date().timeIntervalSince(
                        self.lastStallDiagAt) >= 10 {
                    self.lastStallDiagAt = Date()
                    if self.attempts.indices
                        .contains(self.candidateIndex) {
                        self.recordStallDiag(
                            event: "stall",
                            attempt: self.attempts[
                                self.candidateIndex],
                            item: item,
                            extra: "audioOnly="
                                + "\(self.currentAudioOnly)"
                                + " started="
                                + "\(self.playbackStarted)")
                    } else {
                        Diag.record(
                            Diag.stall,
                            "stall: stall回数="
                                + "\(self.stallCount)"
                                + " 候補無し（ローカル再生等） "
                                + self.bufferDiagText(item: item)
                                + " "
                                + self.errorLogDiagText(item: item))
                    }
                }
                self.player.playImmediately(atRate: self.effectiveRate)
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self,
                      let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                // クロスフェード中の旧曲終了は昇格側で処理する
                // （endedにすると次曲へ二重に進んでしまう）
                if self.musicCrossfadeActive,
                   item === self.fadingOutItem { return }
                if self.loopEnabled {
                    // ループ後は視聴位置記録の区間も頭へ戻す
                    self.lastWatchtimePosition = 0
                    self.player.seek(to: .zero)
                    self.play()
                } else {
                    self.reportWatchtime(isFinal: true)
                    self.ended = true
                    self.wantsToPlay = false
                    self.isPlaying = false
                    self.isBuffering = false
                }
            }
        }
        // バッファ待ち表示は再生状態の変化でも更新する。
        // 位置監視（0.25秒ごと）は再生位置が止まっている間
        // 呼ばれないことがあり、くるくるが残る／出ないままに
        // なるため、状態変化を直接拾う
        attachTimeControlObservation()
        // 外部要因（他アプリ再生・着信等）で止められた時、
        // 実状態（isPlaying）だけ落ちて再生意図（wantsToPlay）が
        // 残ると、ボタンが再生中のままになり、1回タップしても
        // 一時停止として処理されて再開しない。意図も落とす。
        // 割り込み終了時の自動再開はしない（他アプリから
        // 戻った時に勝手に鳴り出すのを避ける）
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[
                AVAudioSessionInterruptionTypeKey] as? NSNumber)
                .flatMap {
                    AVAudioSession.InterruptionType(
                        rawValue: $0.uintValue)
                }
            guard type == .began else { return }
            Task { @MainActor [weak self] in
                self?.handleExternalStop()
            }
        }
        // イヤホンを外した時もシステムが止めるが、通知は
        // routeChange側で来る（oldDeviceUnavailable）
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[
                AVAudioSessionRouteChangeReasonKey] as? NSNumber)
                .flatMap {
                    AVAudioSession.RouteChangeReason(
                        rawValue: $0.uintValue)
                }
            guard reason == .oldDeviceUnavailable else { return }
            Task { @MainActor [weak self] in
                self?.handleExternalStop()
            }
        }
    }

    /// 位置監視（0.25秒ごと）を現在の本線プレーヤーへ付ける。
    /// クロスフェード昇格でプレーヤーが替わるため付け直せる形にする
    private func attachTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            // queue=.main なので MainActor 上。Task へのホップを挟まない。
            // @Published は同値代入でも通知が飛ぶため、変化したものだけ書く
            // （0.25秒ごとの再描画を最小化する）。
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = time.seconds.isFinite ? time.seconds : 0
                // シーク実行中は目標位置を保持する。完了前は
                // 監視がシーク前の位置を返し得るため、そのまま
                // 書くとバーが戻って見える。目標に近づいたか、
                // 長引いたら通常の位置更新へ戻す
                if let target = self.pendingSeekTarget {
                    if abs(now - target) <= 0.5
                        || Date().timeIntervalSince(
                            self.pendingSeekStartedAt) > 10 {
                        self.pendingSeekTarget = nil
                    }
                }
                if self.pendingSeekTarget == nil,
                   abs(now - self.currentTime) > 0.01 {
                    self.currentTime = now
                }
                if let item = self.player.currentItem {
                    let d = item.duration.seconds
                    // 音声のみ形式の長さ2倍誤認を実長へ補正する。
                    // 終端も実長で切らないと、曲の終わりから
                    // 無音のまま倍の時間まで再生が続いてしまう
                    // （キャッシュファイル再生はここで切る）
                    if self.expectedDuration > 0, d.isFinite,
                       d > self.expectedDuration * 1.5 {
                        let end = self.expectedDuration + 0.5
                        let currentEnd =
                            item.forwardPlaybackEndTime.seconds
                        if !currentEnd.isFinite || currentEnd > end + 1 {
                            item.forwardPlaybackEndTime = CMTime(
                                seconds: end, preferredTimescale: 600)
                        }
                    }
                    // ライブ端はシーク可能範囲の末尾
                    if let range = item.seekableTimeRanges
                        .last?.timeRangeValue {
                        let edge = range.start.seconds
                            + range.duration.seconds
                        let behind = edge.isFinite
                            ? max(edge - now, 0) : nil
                        if behind != self.clock.liveBehind {
                            self.clock.liveBehind = behind
                        }
                    }
                    let newDuration = self.correctedDuration(d)
                    if newDuration != self.duration {
                        self.duration = newDuration
                    }
                    if self.duration > 0,
                       let bufferedEnd = self.bufferedEnd(
                           of: item, at: now) {
                        let fraction = min(max(bufferedEnd / self.duration, 0), 1)
                        if abs(fraction - self.bufferedFraction) > 0.001 {
                            self.bufferedFraction = fraction
                        }
                    }
                }
                let playing = self.player.rate > 0
                    || (self.musicCrossfadeActive
                        && self.wantsToPlay)
                // rateが立っただけでは初回フレームが表示されて
                // いないことがある。その時点でサムネイル下敷きを
                // 外すと、フレーム待ちの間だけ真っ暗になり、
                // バッファ待ちのくるくるまで出てしまっていた。
                // 再生位置が実際に進むまでは開始扱いにしない
                if playing, now >= 0.2, !self.firstFrameRecorded,
                   self.currentVideoID != nil {
                    self.firstFrameRecorded = true
                    self.playbackStarted = true
                    let resolveSec = self.resolveFinishedAt.map {
                        $0.timeIntervalSince(self.loadStartedAt)
                    } ?? 0
                    let readySec = self.readyAt.map {
                        $0.timeIntervalSince(self.loadStartedAt)
                    } ?? 0
                    Settings.playbackDebug = String(
                        format: L("タップ→再生開始 %.2f秒")
                            + L("（解決%.2f秒/準備%.2f秒・%@）/ 解決: %@"),
                        Date().timeIntervalSince(self.loadStartedAt),
                        resolveSec, readySec,
                        self.currentAttemptProxied ? L("中継") : L("直接"),
                        self.resolveTiming)
                    if let videoID = self.currentVideoID {
                        self.scheduleWatchHistoryReport(videoID: videoID)
                    }
                    self.scheduleStartupCapRelease()
                }
                // 視聴位置の記録は30秒ごと（公式のwatchtime相当）。
                // 毎回の通信は小さいGET1回だけ
                if playing, self.trackingReported,
                   Date().timeIntervalSince(self.lastWatchtimeReportAt) >= 30 {
                    self.reportWatchtime(isFinal: false)
                }
                if playing != self.isPlaying {
                    self.isPlaying = playing
                }
                // バックグラウンド音声継続中は、variant切替等で
                // 映像トラックが作り直されても無効化を維持する
                if self.videoTracksDisabledForBackground {
                    self.applyVideoTrackState(
                        to: self.player.currentItem)
                }
                self.refreshBuffering()
                // 安全網: 再生意図があるのにrateが落ちたまま
                // （開始直後のstallやシーク後のバッファ待ちで
                // 開始要求が失われた場合）、データが届いていれば再開する。
                // isPlaybackLikelyToKeepUp だけを条件にすると、シーク先が
                // 未バッファの時にfalseのまま止まり続けることがある
                // （10秒スキップでいちいち止まる不具合）。
                if self.wantsToPlay, !playing, !self.ended,
                   !self.musicCrossfadeActive,
                   let item = self.player.currentItem,
                   item.status == .readyToPlay,
                   item.isPlaybackLikelyToKeepUp
                       || !item.isPlaybackBufferEmpty {
                    self.player.playImmediately(atRate: self.effectiveRate)
                }
                self.updateCaption(at: self.currentTime)
                // シーク実行中の旧位置でスポンサー判定すると
                // 飛ばし直しが重なるため、完了後だけ判定する
                if playing, self.pendingSeekTarget == nil {
                    self.skipSponsorIfNeeded(at: now)
                }
            }
        }
    }

    /// 再生状態変化の監視を現在の本線プレーヤーへ付ける
    /// （クロスフェード昇格時の付け直し用）
    private func attachTimeControlObservation() {
        timeControlObservation = player.observe(
            \.timeControlStatus, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 他アプリ再生等で外から止められた時も
                // 再生／一時停止表示を実状態へ合わせる
                let playing = self.player.timeControlStatus
                    == .playing
                    || (self.musicCrossfadeActive
                        && self.wantsToPlay)
                if playing != self.isPlaying,
                   self.player.currentItem != nil {
                    self.isPlaying = playing
                }
                self.refreshBuffering()
            }
        }
    }

    /// 外部要因で止められた時の後始末。再生意図も落として
    /// ボタン表示と次のタップ（再開）を実状態に合わせる
    private func handleExternalStop() {
        guard wantsToPlay || isPlaying else { return }
        if musicCrossfadeActive {
            standbyPlayer?.pause()
        }
        wantsToPlay = false
        isPlaying = false
        isBuffering = false
    }

    /// 音声セッションを有効化済みか。初回setActiveは数百msかかることが
    /// あり、再生開始の瞬間にメインスレッドでやると初回だけ引っかかる。
    /// タップ（load開始）時点で裏で済ませ、解決の待ち時間と重ねる
    private var audioSessionActivated = false
    private func activateAudioSessionEarly() {
        guard !audioSessionActivated else { return }
        audioSessionActivated = true
        DispatchQueue.global(qos: .userInitiated).async {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    // MARK: - 視聴記録（サーバー履歴）

    /// 初回フレーム後に少し置いて再生開始の記録を送る。
    /// 誤タップやショートの高速スワイプで一瞬映っただけの動画まで
    /// 履歴に載せないため、2秒経っても同じ動画で位置が進んで
    /// いる場合だけ送る。解決応答がゲスト（通常のVISIONOS）の
    /// trackingはアカウントに束縛されておらず履歴に残らない
    /// ため、2秒確認後に認証付きplayer応答のtrackingを取り直して
    /// 差し替える（取れなければ送信しない）。
    /// 取り直しは裏で行い、再生開始は止めない
    /// サーバー履歴の送信結果をDiag.historyへ記録する。
    /// tracking取得段階の記録（InnerTube側担当）を消さない
    /// よう、既存値へ「送信:」行を足す形で残す（古い送信行
    /// だけ差し替える）。HTTP状態はreportWatchHistory内で
    /// 完結しPlayer側では取得できないため、ここでは
    /// 認証付き／ゲストの別と送信条件を記録する
    private func recordHistorySendDiag(_ line: String) {
        // 前置なし本文を読む（value()だと前置が積み上がる）
        guard let existing = Diag.body(Diag.history) else {
            Diag.record(Diag.history, line)
            return
        }
        var lines = existing
            .components(separatedBy: "\n")
            .filter { !$0.hasPrefix("送信:") }
        lines.append(line)
        if lines.count > 6 {
            lines = Array(lines.suffix(6))
        }
        Diag.record(Diag.history,
                    lines.joined(separator: "\n"))
    }

    private func historySendLine(
        kind: String,
        tracking: InnerTube.PlaybackTracking?,
        position: Double) -> String {
        let authName: String
        switch tracking?.auth {
        case .guest: authName = "guest"
        case .oauth: authName = "oauth"
        case .cookie: authName = "cookie"
        case nil: authName = "無し"
        }
        return "送信: \(kind)"
            + " trackingAuth=" + authName
            + " 認証付き="
            + "\(tracking?.isAuthenticated ?? false)"
            + " serverHistory=\(Settings.serverHistoryEnabled)"
            + " login=\(OAuth.isLoggedIn)"
            + " pos=" + String(format: "%.1f", position) + "s"
    }

    private func scheduleWatchHistoryReport(videoID: String) {
        // ローカルファイル再生は従来通りサーバー履歴に送らない
        // Music再生はサーバー履歴に送らない
        guard !trackingReported, currentFileURL == nil,
              !currentAudioOnly else { return }
        trackingTask?.cancel()
        trackingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled,
                  self.currentVideoID == videoID,
                  !self.trackingReported,
                  self.currentTime >= 1 || self.isPlaying else { return }
            var effective = self.tracking
            // サーバー履歴はTV＋OAuth応答のtrackingだけを使う。
            // 再生解決（VISIONOSゲスト）のtrackingは送らず
            // TV応答を取り直す（OAuthが無ければ送信しない）
            if effective?.auth != .oauth {
                effective = await InnerTube.authenticatedTracking(
                    videoID: videoID)
            }
            guard !Task.isCancelled,
                  self.currentVideoID == videoID,
                  !self.trackingReported else { return }
            guard let tracking = effective,
                  tracking.auth == .oauth else {
                // ゲストtrackingではアカウント履歴に残らないため、
                // 認証付きtrackingが取れなければ送信しない
                self.tracking = nil
                self.recordHistorySendDiag(
                    self.historySendLine(
                        kind: "開始記録・認証付きtracking無しで中止",
                        tracking: nil,
                        position: self.currentTime))
                return
            }
            self.tracking = tracking
            self.trackingReported = true
            self.lastWatchtimeReportAt = Date()
            self.lastWatchtimePosition = self.currentTime
            let cpn = self.trackingCPN
            let position = self.currentTime
            await InnerTube.reportWatchHistory(
                tracking: tracking, cpn: cpn, currentTime: position,
                segmentStart: 0, isWatchtime: false, isFinal: false)
            // 送信後に記録する（InnerTube側がHTTP状態を
            // 記録していれば、それを残したまま足す）
            let gated = !Settings.serverHistoryEnabled
                || !OAuth.isLoggedIn
            self.recordHistorySendDiag(
                self.historySendLine(
                    kind: gated
                        ? "開始記録・条件不足で未送信"
                        : "開始記録・送信済み",
                    tracking: tracking, position: position))
        }
    }

    /// 視聴位置の記録を送る（30秒ごと／一時停止／終了／切替時）
    private func reportWatchtime(isFinal: Bool) {
        guard trackingReported, let tracking,
              !currentAudioOnly else { return }
        let position = duration > 0 ? min(currentTime, duration) : currentTime
        guard position > 0,
              abs(position - lastWatchtimePosition) >= 1 || !isFinal
        else { return }
        let segmentStart = lastWatchtimePosition
        lastWatchtimeReportAt = Date()
        lastWatchtimePosition = position
        let cpn = trackingCPN
        Task { [weak self] in
            await InnerTube.reportWatchHistory(
                tracking: tracking, cpn: cpn, currentTime: position,
                segmentStart: segmentStart, isWatchtime: true,
                isFinal: isFinal)
            // 30秒ごとのwatchtimeは記録しない（最終だけ）
            if isFinal {
                self?.recordHistorySendDiag(
                    self?.historySendLine(
                        kind: "watchtime最終・送信済み",
                        tracking: tracking,
                        position: position) ?? "")
            }
        }
    }

    /// 動画切替・停止前に、前の動画の視聴位置を確定送信して
    /// 記録用状態を捨てる。開始記録がまだ送られていない短い
    /// 視聴は履歴に載せない（schedule側の2秒待ちをキャンセル）
    private func flushWatchHistory() {
        trackingTask?.cancel()
        trackingTask = nil
        reportWatchtime(isFinal: true)
        tracking = nil
        trackingCPN = ""
        trackingReported = false
        lastWatchtimeReportAt = .distantPast
        lastWatchtimePosition = 0
    }

    /// バッファ待ち表示の更新。再生開始前（最初の読み込み）は
    /// 常にfalseで、サムネイル表示のまま繋ぐ。開始後に
    /// バッファが空／再生待ちになった時だけtrueにする
    private func refreshBuffering() {
        // isPlaybackBufferEmptyだけで判定すると、映像が流れて
        // いる間もtrueのままになる場合があり、くるくるが
        // 消えずに残っていた。実際に再生待ち状態の時だけ出す
        let buffering = playbackStarted && wantsToPlay && !ended
            && errorMessage == nil && player.currentItem != nil
            && player.timeControlStatus
                == .waitingToPlayAtSpecifiedRate
        if buffering != isBuffering {
            isBuffering = buffering
        }
    }

    /// audioOnly=true はMusic再生（音声のみ形式を取得する）。
    /// 同じ動画でも通常再生と音声のみの切替では読み直す。
    /// expectedDurationは曲情報側の実長（秒）で、音声のみ
    /// 形式の長さ2倍誤認を補正する予備に使う
    func load(videoID: String, autoplay: Bool = true,
              audioOnly: Bool = false,
              expectedDuration: Double = 0,
              force: Bool = false,
              musicCacheVideo: VideoItem? = nil,
              musicCacheSourceBrowseID: String? = nil) {
        cancelMusicCrossfade(discardStandby: true)
        if autoplay { activateAudioSessionEarly() }
        guard force || currentVideoID != videoID
                || currentAudioOnly != audioOnly else {
            // 同一動画の早期returnでは再読み込みの引き継ぎ値を
            // 消費しない（このloadでは使われないため、後続の
            // 実際の再読み込みで使えるよう残す）
            if autoplay && player.rate == 0,
               errorMessage == nil { play() }
            return
        }
        // 再読み込みの引き継ぎ値は対象動画のloadでだけ消費する。
        // 別の動画へ切り替わった場合は適用せず捨てる
        let handoffApplies = reloadHandoffVideoID == videoID
        let resumeOverride = handoffApplies
            ? reloadResumeTime : nil
        reloadResumeTime = nil
        let captionRestore: (pending: Bool, id: String?) =
            handoffApplies
            ? (captionRestorePending, captionRestoreID)
            : (false, nil)
        captionRestorePending = false
        captionRestoreID = nil
        let audioTrackRestore = handoffApplies
            ? audioTrackRestoreID : nil
        audioTrackRestoreID = nil
        reloadHandoffVideoID = nil
        if let previousID = currentVideoID {
            MusicCacheStore.shared
                .cancelPlaybackCapture(videoID: previousID)
        }
        releaseCaptureLoader()
        musicCacheContext = audioOnly
            ? musicCacheVideo.map {
                (video: $0,
                 sourceBrowseID: musicCacheSourceBrowseID)
            } : nil
        loadTask?.cancel()
        loadTask = nil
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        sponsorBlockTask?.cancel()
        sponsorBlockTask = nil
        captionTask?.cancel()
        captionTask = nil
        delayedPlayTask?.cancel()
        delayedPlayTask = nil
        mediaResetTask?.cancel()
        mediaResetTask = nil
        flushWatchHistory()
        // 画面が先に次の動画／曲へ変わるため、解決が終わるまで
        // 前のアイテムを残すと新画面で旧動画が流れ、位置監視が
        // 新動画の視聴として履歴まで送り得る。通常・Shorts・
        // Musicとも読み込み開始時点で止めて外す
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        statusObservation?.invalidate()
        statusObservation = nil
        isPlaying = false
        boosting = false
        boostWasPlaying = false
        // 長押し2倍速中に切り替えた場合、effectiveRateに
        // 2.0が残ると新曲の再開処理が2倍速で始めてしまう
        effectiveRate = rate
        if currentVideoID != videoID {
            mediaResetRetryCount = 0
        }
        currentVideoID = videoID
        currentAudioOnly = audioOnly
        currentStreamCandidate = nil
        currentFileURL = nil
        wantsToPlay = autoplay
        prefetchTask?.cancel()
        seekResumeTask?.cancel()
        seekResumeTask = nil
        // 旧曲のシーク完了が新曲を再生しないよう世代を
        // 進める（完了側のitem照合と二重に守る）
        seekGeneration += 1
        pendingSeekTarget = nil
        cancelCoalescedSeek()
        isLoading = true
        isBuffering = false
        errorMessage = nil
        currentTime = 0
        // 前動画のバッファ割合・ライブ遅れを持ち越さない
        bufferedFraction = 0
        clock.liveBehind = nil
        duration = 0
        self.expectedDuration = 0
        pendingExpectedDuration = audioOnly ? expectedDuration : 0
        ended = false
        chapters = []
        sponsorSegments = []
        skipNotice = nil
        // 画質は動画ごとにデフォルトへ戻す（設定のデフォルト画質）
        selectedQualityHeight = Settings.defaultQualityHeight > 0
            ? Settings.defaultQualityHeight : nil
        // 開始時画質制限は動画の頭からの再生だけ
        // （Music・途中位置からの再開・再読み込みは対象外）
        startupCapTask?.cancel()
        startupCapTask = nil
        startupCapActive = Settings.startupQualityCap
            && !audioOnly && resumeOverride == nil
        qualities = []
        hdrAvailable = false
        hdrEnabled = Settings.hdrPlayback
        hdrActiveHeight = nil
        vp9Failed = false
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        allAttemptsFailed = false
        candidatesResolvedAt = nil
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
        resetAudioTracks()
        if let audioTrackRestore {
            preferredAudioTrackID = audioTrackRestore
        }
        premiereDate = nil
        isUpcoming = false
        candidates = []
        candidateIndex = 0
        loadStartedAt = Date()
        resolveFinishedAt = nil
        readyAt = nil
        resolveTiming = ""
        firstFrameRecorded = false
        playbackStarted = false
        stallCount = 0
        candidateFallCount = 0
        lastStallDiagAt = .distantPast
        uncapTask?.cancel()
        // 解決（playerリクエスト）の待ち時間と重ねてマニフェスト
        // ホストへ事前接続し、解決後のマニフェスト取得で
        // DNS+TLSをやり直さないようにする
        StreamProxyLoader.preconnect(manifestOnly: true)
        loadGeneration += 1
        let generation = loadGeneration
        loadTask = Task { [weak self] in
            guard let self else { return }
            // 候補とメタ情報は同じ player 応答から取る（以前は2回取得していた）
            var resolution: InnerTube.PlaybackResolution
            // 解決済み候補は10分間再利用する（同じ動画の再オープンで
            // playerリクエストからやり直さない。URL期限切れ回避のため
            // 長くは保持しない）
            let cacheKey = Self.prefetchKey(videoID: videoID,
                                            audioOnly: audioOnly)
            // オフラインモード中は解決キャッシュも使わない
            // （使うとストリーム取得の通信が始まってしまう。
            // 解決側で圏外エラーになり警告表示に乗る）
            if !Settings.offlineModeEnabled,
               let cached = prefetched[cacheKey],
               let at = prefetchedAt[cacheKey],
               Date().timeIntervalSince(at) < 600 {
                resolution = cached
            } else {
                // detachedにすると動画切替時のキャンセルが
                // 解決へ伝わらないため、loadTaskの子として
                // そのまま待つ（resolvePlaybackはnonisolatedで
                // 通信・解析はメインスレッドを塞がない）
                resolution = await InnerTube.resolvePlayback(
                    videoID: videoID, audioOnly: audioOnly)
            }
            guard !Task.isCancelled else { return }
            resolveTiming = resolution.timing
            resolveFinishedAt = Date()
            guard generation == loadGeneration, currentVideoID == videoID else { return }
            // 次回の再オープン用に解決結果を保持する
            if !resolution.candidates.isEmpty {
                prefetched[cacheKey] = resolution
                prefetchedAt[cacheKey] = Date()
                trimPrefetched()
            }
            if let info = resolution.info {
                // ライブには開始時画質制限を適用しない
                if info.isLive { startupCapActive = false }
                qualities = info.qualities
                captionTracks = info.captionTracks
                audioTrackInfoByLanguage = Dictionary(
                    info.audioTracks
                        .filter { !$0.languageCode.isEmpty }
                        .map { ($0.languageCode, $0) },
                    uniquingKeysWith: { first, _ in first })
                premiereDate = info.premiereDate
                isUpcoming = info.isUpcoming
            }
            // 視聴記録用URLはまず解決応答のものを持つ。
            // ゲスト応答分は再生開始後に認証付き応答のものへ
            // 差し替える（scheduleWatchHistoryReport参照）
            tracking = resolution.tracking
            trackingCPN = InnerTube.makeCPN()
            let urls = resolution.candidates
            guard !urls.isEmpty else {
                isLoading = false
                isPlaying = false
                wantsToPlay = false
                // プレミア待機中はエラーではなく待機画面を出す
                if isUpcoming {
                    stallWatchdogTask?.cancel()
                    stallWatchdogTask = nil
                    return
                }
                allAttemptsFailed = true
                stallWatchdogTask?.cancel()
                stallWatchdogTask = nil
                let error = resolution.error ?? InnerTube.ResolveError.noStream
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                return
            }
            candidates = urls
            candidatesResolvedAt = Date()
            hdrAvailable = hdrIsAvailable(audioOnly: audioOnly)
            pendingResumeTime = resumeOverride ?? 0
            // 再生プランはbuildAttemptsで確定する
            // （VP9 HLS→通常候補、MusicはAAC→HLS）
            attempts = buildAttempts()
            // まず再生開始を走らせる。字幕取得・SponsorBlockの
            // タスク生成を先にやると、その分だけマニフェスト取得の
            // 開始が遅れる（字幕は通信も始まる）
            startCandidate(autoplay: autoplay, generation: generation)
            startSideTasks(resolution: resolution, videoID: videoID,
                           audioOnly: audioOnly,
                           captionRestore: captionRestore)
        }
    }

    /// 再生開始後に走らせる字幕選択とSponsorBlock取得。
    /// 再生開始より先にやるとマニフェスト取得と競合するため分ける
    private func startSideTasks(
        resolution: InnerTube.PlaybackResolution,
        videoID: String, audioOnly: Bool,
        captionRestore: (pending: Bool, id: String?) =
            (false, nil)) {
        if captionRestore.pending, !audioOnly {
            // 再読み込み前の字幕選択（OFF含む）をそのまま戻す。
            // デフォルトONの自動選択で上書きしない
            let track = captionRestore.id.flatMap { id in
                resolution.info?.captionTracks.first { $0.id == id }
            }
            selectCaption(track)
        } else if let info = resolution.info, !audioOnly,
           Settings.captionsDefault, !info.captionTracks.isEmpty {
            // 字幕デフォルトONなら表示言語優先で自動選択
            let preferred = Settings.isEnglish ? "en" : "ja"
            let track = info.captionTracks.first {
                $0.languageCode.hasPrefix(preferred)
                    && !$0.isAutoGenerated
            } ?? info.captionTracks.first {
                $0.languageCode.hasPrefix(preferred)
            } ?? info.captionTracks.first
            if let track { selectCaption(track) }
        }
        if sponsorBlockEnabled {
            sponsorBlockTask?.cancel()
            sponsorBlockTask = Task { [weak self] in
                // 初回セグメント取得と帯域・接続を取り合わないよう
                // 再生が実際に始まってから取る（最大2秒待ち）。
                // 準備完了（isLoading解除）時点では初回セグメント
                // 取得の最中なので、そこで始めると競合する
                for _ in 0..<20 {
                    guard let self, self.currentVideoID == videoID else { return }
                    // 再生がエラーで止まったら取得しない
                    // （表示されない区間の取得で帯域を使わない）
                    if self.errorMessage != nil { return }
                    if self.playbackStarted { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let self, self.currentVideoID == videoID,
                      self.errorMessage == nil else { return }
                let segments = await SponsorBlock.segments(videoID: videoID)
                guard self.currentVideoID == videoID else { return }
                self.sponsorSegments = segments
            }
        }
    }

    /// 候補URLで再生開始。アイテムが失敗したら次の候補へ自動で切り替える。
    private func startCandidate(autoplay: Bool, generation: Int) {
        guard candidateIndex < attempts.count else {
            isLoading = false
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            stallWatchdogTask?.cancel()
            stallWatchdogTask = nil
            if let lastAttempt = attempts.last {
                recordStallDiag(
                    event: "最終失敗（候補尽き）",
                    attempt: lastAttempt,
                    item: player.currentItem,
                    extra: "audioOnly=\(currentAudioOnly)"
                        + " 試行列=[\(attemptsDiagText())]")
            }
            if errorMessage == nil {
                errorMessage = L("再生できませんでした（ストリーム取得は成功、再生開始に失敗）")
            }
            return
        }
        attemptGeneration += 1
        let attempt = attempts[candidateIndex]
        currentAttemptProxied = effectiveProxied(attempt)
        currentStreamCandidate = attempt.candidate
        refreshVolumeGain()
        // 音声のみ形式だけ実長で補正する（HLS等は誤認しない）。
        // 候補側で実長が取れなければ曲情報側の値を使う
        // VP9 HLSのHDR variant経路をHDR再生として表示する
        // （高さは上限値で、実際のvariant高さは統計の
        // 解像度側に出る）
        hdrActiveHeight = attempt.candidate.vp9HLSHDR == true
            ? attempt.candidate.vp9MaxHeight : nil
        expectedDuration = attempt.candidate.audioOnlyFormat
            ? (attempt.candidate.expectedDuration
               ?? pendingExpectedDuration) : 0
        if expectedDuration > 0 {
            // アイテム準備前から実長を表示する
            // （2倍の長さが一瞬でも出ないように）
            duration = expectedDuration
        }
        if attempt.candidate.isVP9HLS {
            vp9FailureStatus = ""
        }
        var captureWriter: MusicCacheCaptureWriter?
        if currentAudioOnly, attempt.candidate.audioOnlyFormat,
           let context = musicCacheContext,
           context.video.id == currentVideoID {
            captureWriter = MusicCacheStore.shared
                .beginPlaybackCapture(
                    video: context.video,
                    candidate: attempt.candidate,
                    sourceBrowseID: context.sourceBrowseID)
            if captureWriter != nil {
                currentAttemptProxied = true
            }
        }
        if captureWriter == nil {
            // キャプチャ対象でない候補へ移る場合、旧
            // ローダーを残さない（makeAsset側はキャプチャ
            // 時の差し替えだけを見るため）
            releaseCaptureLoader()
        }
        let (item, loader) = makeItem(
            attempt: attempt, captureWriter: captureWriter)
        streamLoader = loader
        attach(item: item, attempt: attempt,
               autoplay: autoplay, generation: generation)
    }

    /// 候補失敗時の共通処理（HDR構築失敗・アイテム失敗・
    /// 準備タイムアウトから使う）
    private func advanceAfterFailure(
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        autoplay: Bool, generation: Int, reason: String = "",
        diagnostic: String = "") {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        // 診断（短縮済みerrorComment）は失敗理由の一部として
        // 統計「取得状態」に残す。どのURL種別で失敗したかを
        // 次候補で再生できた後でも切り分けられるようにする
        let failureReason = [reason, diagnostic]
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        candidateFallCount += 1
        let nextAttempt = candidateIndex + 1 < attempts.count
            ? attempts[candidateIndex + 1] : nil
        recordStallDiag(
            event: nextAttempt == nil
                ? "候補落下（落下先なし・最終）" : "候補落下",
            attempt: attempt, item: player.currentItem,
            extra: "理由="
                + (failureReason.isEmpty
                   ? "不明" : failureReason)
                + " 次候補="
                + (nextAttempt.map { attemptDiagText($0) }
                   ?? "なし")
                + " audioOnly=\(currentAudioOnly)"
                + (nextAttempt == nil
                   ? " 試行列=[\(attemptsDiagText())]"
                   : ""))
        if !diagnostic.isEmpty {
            lastFailureDiagnostic = failureReason
        }
        if attempt.candidate.isVP9HLS {
            vp9FailureStatus =
                [failureReason, loaderStatus(for: attempt)]
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        }
        // VP9 HLSが失敗したら覚えて、従来HLSへ落とす
        // （同じ再生でVP9を繰り返し試さない）
        if attempt.candidate.isVP9HLS,
           !attempts.dropFirst(candidateIndex + 1).contains(
               where: { $0.candidate.isVP9HLS }) {
            vp9Failed = true
        }
        if attempt.candidate.audioOnlyFormat,
           let videoID = currentVideoID {
            MusicCacheStore.shared
                .cancelPlaybackCapture(videoID: videoID)
            releaseCaptureLoader()
        }
        if currentTime > 1 {
            pendingResumeTime = currentTime
        }
        candidateIndex += 1
        if candidateIndex < attempts.count {
            startCandidate(autoplay: autoplay, generation: generation)
        } else {
            isLoading = false
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            if errorMessage == nil {
                // 打ち切り系はオフライン注意文が出る文言にする
                if reason.contains("タイムアウト")
                    || reason.contains("無進捗") {
                    errorMessage = L(
                        "再生できませんでした（オフラインの可能性があります）")
                } else {
                    errorMessage = L("再生できませんでした")
                        + L("（ストリーム取得は成功、再生開始に失敗）")
                }
            }
        }
    }

    /// アイテムを本プレーヤーに付けて再生開始する
    private func attach(
        item: AVPlayerItem,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        autoplay: Bool, generation: Int) {
        let currentAttemptGeneration = attemptGeneration
        let attemptIndex = candidateIndex
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, generation == self.loadGeneration,
                      currentAttemptGeneration == self.attemptGeneration,
                      attemptIndex == self.candidateIndex,
                      item === self.player.currentItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.handleItemReady(item: item, attempt: attempt,
                                         generation: generation)
                case .failed:
                    self.handleItemFailed(item: item, attempt: attempt,
                                          autoplay: autoplay,
                                          generation: generation)
                default:
                    break
                }
            }
        }
        player.replaceCurrentItem(with: item)
        // バックグラウンド音声継続中の差し替え（次動画・
        // 候補切替・再読み込み）でも映像無効化を維持する
        applyVideoTrackState(to: item)
        // Musicの円形波形用。音声のみ再生の時は表示の
        // オン／オフに関わらず解析タップを常時付ける
        // （FFT解析は波形が見えている時だけ、それ以外は素通り）
        if currentAudioOnly {
            WaveformAnalyzer.shared.itemChanged(item)
        }
        if item.status == .readyToPlay {
            handleItemReady(item: item, attempt: attempt,
                            generation: generation)
        } else if item.status == .failed {
            handleItemFailed(item: item, attempt: attempt,
                             autoplay: autoplay, generation: generation)
            return
        } else if autoplay, wantsToPlay, !currentAudioOnly {
            // Musicはready後の開始遅延で冒頭を守るため、
            // 準備前の再生開始はしない
            play()
        }
        // 途中での候補切替（再生開始後）ならバッファ待ちを表示し、
        // 最初の読み込みなら表示しない（refreshBuffering側で判定）
        refreshBuffering()
        // 通常HLS・プログレッシブ・Music音声も、ready後に
        // 位置が進まないまま止まる形があるため全候補に
        // 無進捗監視を付ける（一時停止・シーク中は
        // 監視側で数えない。最後の候補は
        // 落とさず再開試行だけ続ける）
        startStallWatchdog(
            item: item, attempt: attempt,
            autoplay: autoplay, generation: generation)
        // 一定時間 readyToPlay にならなければ次の候補を試す。
        // VP9 HLS（高variantの初回セグメントが大きい）は
        // 6秒、それ以外は4秒まで待つ。最後の候補は
        // 低速回線で誤って打ち切らないよう、通常取得の
        // タイムアウト（15秒）に合わせて長く待ってから
        // エラー化する（無限ローディング防止）
        let hasNext = candidateIndex + 1 < attempts.count
        let timeout: TimeInterval = hasNext
            ? (attempt.candidate.isFilteredHLS ? 6 : 4)
            : 15
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = Task { [weak self] in
            // 一時停止中は数えない。固定sleepで待つと、読み込み中に
            // 一時停止→タイムアウト経過→再開の順で発火時の
            // wantsToPlay判定に落ちて監視自体が消え、readyに
            // ならない候補で無限ローディングになっていた
            var waited: TimeInterval = 0
            var lastTick = Date()
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: self?.wantsToPlay == true
                        ? 250_000_000 : 500_000_000)
                guard let self, !Task.isCancelled,
                      generation == self.loadGeneration,
                      currentAttemptGeneration
                        == self.attemptGeneration,
                      attemptIndex == self.candidateIndex,
                      item === self.player.currentItem,
                      item.status != .readyToPlay else { return }
                let now = Date()
                if self.wantsToPlay {
                    waited += now.timeIntervalSince(lastTick)
                }
                lastTick = now
                guard waited >= timeout else { continue }
                self.advanceAfterFailure(
                    attempt: attempt, autoplay: autoplay,
                    generation: generation,
                    reason: "準備タイムアウト")
                return
            }
        }
    }

    private func handleItemReady(
        item: AVPlayerItem,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        generation: Int) {
        guard generation == loadGeneration,
              item === player.currentItem,
              attempts.indices.contains(candidateIndex),
              attempts[candidateIndex].candidate.url
                == attempt.candidate.url,
              readyHandledItem !== item else { return }
        readyHandledItem = item
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        isLoading = false
        readyAt = Date()
        // トラック一覧はready後に揃うことがあるため、
        // バックグラウンド音声継続中はここでも適用する
        applyVideoTrackState(to: item)
        // 音声レンディション一覧はアイテム準備後にしか
        // 取れないため、ready時点で取り直す
        scheduleRefreshAudioTracks()
        Settings.playbackDebug = String(
            format: L("タップ→準備完了 %.2f秒（%@）/ 解決: %@"),
            Date().timeIntervalSince(loadStartedAt),
            effectiveProxied(attempt) ? L("中継") : L("直接"),
            resolveTiming)
        errorMessage = nil
        let resumed = pendingResumeTime > 0
        if pendingResumeTime > 0 {
            // 取得経路の切替・再読み込みで頭に戻らないよう位置を復帰
            let resume = pendingResumeTime
            pendingResumeTime = 0
            seek(to: resume)
        }
        // playImmediatelyはアイテム準備前に呼ぶと開始要求が
        // 失われることがある（automaticallyWaits=false時）。
        // 準備完了時点で再生意図があれば確実に開始する
        if wantsToPlay, player.rate == 0 {
            if currentAudioOnly, !resumed {
                // 曲冒頭が音声経路の立ち上がりに食われない
                // よう、開始だけ少し遅らせる
                delayedPlayTask?.cancel()
                delayedPlayTask = Task { [weak self] in
                    try? await Task.sleep(
                        nanoseconds: 250_000_000)
                    guard let self,
                          generation == self.loadGeneration,
                          item === self.player.currentItem,
                          self.wantsToPlay,
                          self.player.rate == 0 else { return }
                    self.play()
                }
            } else {
                play()
            }
        }
        // ビットレート上限とバッファ拡大は再生開始から
        // 少し置いてから。準備完了直後に上限を外すと
        // 高variantへの切替が初回表示前に走り、取得済みの
        // 低variantセグメントを捨てて取り直しになり得る
        uncapTask?.cancel()
        let currentAttemptGeneration = attemptGeneration
        uncapTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled,
                  generation == self.loadGeneration,
                  currentAttemptGeneration == self.attemptGeneration,
                  item === self.player.currentItem else { return }
            if self.selectedQualityHeight == nil,
               !self.startupCapActive {
                item.preferredPeakBitRate = 0
                // 絞り込みHLSの自動画質上限は外さない
                // （VP9自動HDRは上限無しだと4320pを掴み得る。
                // VP9上限を外さない）
                if let cap = attempt.candidate.vp9MaxHeight,
                   attempt.candidate.isFilteredHLS {
                    item.preferredMaximumResolution = CGSize(
                        width: CGFloat(cap) * 16.0 / 9.0,
                        height: CGFloat(cap))
                } else {
                    item.preferredMaximumResolution = .zero
                }
            }
            item.preferredForwardBufferDuration = 10
        }
    }

    /// errorLogのerrorCommentを表示・統計コピー用に短縮する。
    /// -12881（CoreMediaErrorDomain）等はerrorCommentに
    /// 「custom url not redirect uri=<カスタムスキームURL>」
    /// の形で失敗したURLが入り、どのURL種別（マスター／
    /// variant／セグメント／音声等）で起きたかの切り分けに
    /// 使える。ただし生URLはクエリにトークン・署名を含む
    /// ため、URL部分は scheme://host とパス種別が分かる
    /// 識別子（manifest／hls_variant／playlist／
    /// videoplayback／sq等）だけに切り詰め、クエリ文字列と
    /// 長いトークン列は含めない。コメントが無ければnil
    /// （従来表示のまま）
    private static func sanitizedErrorComment(
        _ comment: String?) -> String? {
        guard let comment else { return nil }
        let trimmed = comment.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var result = ""
        var rest = Substring(trimmed)
        while let schemeEnd = rest.range(of: "://") {
            // "://" の直前を遡ってスキーム部分を取り出す
            // （"uri=ytproxy://…" の "=" 等で止まる）
            let prefix = rest[..<schemeEnd.lowerBound]
            var schemeStart = prefix.endIndex
            while schemeStart > prefix.startIndex {
                let previous = prefix.index(before: schemeStart)
                let character = prefix[previous]
                guard character.isLetter || character.isNumber
                    || character == "+" || character == "-"
                    || character == "."
                else { break }
                schemeStart = previous
            }
            guard schemeStart < prefix.endIndex else {
                // スキームが無い "://" はそのまま写して進める
                result += redactingLongTokens(
                    String(rest[..<schemeEnd.upperBound]))
                rest = rest[schemeEnd.upperBound...]
                continue
            }
            result += redactingLongTokens(
                String(prefix[..<schemeStart]))
            let scheme = String(prefix[schemeStart...])
                .lowercased()
            let tail = rest[schemeEnd.upperBound...]
            // URLは空白・引用符・括弧で終わるものとして切る
            let urlEnd = tail.firstIndex(where: {
                $0.isWhitespace || "\"'<>)]}`".contains($0)
            }) ?? tail.endIndex
            result += shortenedURL(
                scheme: scheme,
                afterScheme: String(tail[..<urlEnd]))
            rest = tail[urlEnd...]
        }
        result += redactingLongTokens(String(rest))
        // 改行・連続空白を1つの空白に畳み、長すぎる分は切る
        let collapsed = result
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > 180
            ? String(collapsed.prefix(180)) + "…"
            : collapsed
    }

    /// URL（スキーム以降）から scheme://host とパス種別の
    /// 識別子だけを残す。クエリ・フラグメント・ユーザー情報・
    /// 識別子以外のパス要素（期限・IP・動画ID・署名等）は
    /// すべて落とし、落とした区間は「…」で示す
    private static func shortenedURL(
        scheme: String, afterScheme: String) -> String {
        var remainder = Substring(afterScheme)
        // ユーザー情報（user:pass@）は落とす
        if let at = remainder.firstIndex(of: "@"),
           remainder[..<at].contains(where: { $0 == "/" }) == false {
            remainder = remainder[remainder.index(after: at)...]
        }
        let hostEnd = remainder.firstIndex(where: {
            $0 == "/" || $0 == "?" || $0 == "#"
        }) ?? remainder.endIndex
        let host = String(remainder[..<hostEnd].filter {
            $0.isLetter || $0.isNumber || $0 == "." || $0 == "-"
                || $0 == ":" || $0 == "[" || $0 == "]"
        })
        var shortened = scheme + "://" + host
        guard hostEnd < remainder.endIndex,
              remainder[hostEnd] == "/"
        else { return shortened }
        let pathEnd = remainder[hostEnd...].firstIndex(where: {
            $0 == "?" || $0 == "#"
        }) ?? remainder.endIndex
        let components = remainder[hostEnd..<pathEnd]
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).lowercased() }
        // パス種別が分かる識別子だけ残す
        let identifiers: Set<String> = [
            "api", "manifest", "hls_variant", "hls_playlist",
            "hls", "playlist", "videoplayback", "sq", "itag",
            "init", "segment", "segments", "chunk", "fragment",
            "timedtext", "caption", "captions", "subtitle",
            "subtitles", "audio", "video", "dash", "mpd",
            "live", "vod", "file", "media", "stream",
            "playback", "master.m3u8", "index.m3u8",
        ]
        let extensions = [".m3u8", ".mpd", ".ts", ".mp4",
                          ".m4a", ".webm", ".vtt"]
        var kept: [String] = []
        var droppedRun = false
        for (index, component) in components.enumerated() {
            // sq／itagの直後の数字（セグメント番号・形式ID）は
            // 種別の切り分けに使え、トークンではないため残す
            let isNumberAfterKey = index > 0
                && (components[index - 1] == "sq"
                    || components[index - 1] == "itag")
                && component.count <= 10
                && component.allSatisfy { $0.isNumber }
            let keptComponent: String?
            if identifiers.contains(component) || isNumberAfterKey {
                keptComponent = component
            } else if let ext = extensions.first(where: {
                component.hasSuffix($0)
            }) {
                // 長いファイル名はトークンの可能性があるため
                // 拡張子だけ残す
                keptComponent = component.count - ext.count <= 12
                    ? component : "…" + ext
            } else {
                keptComponent = nil
            }
            if let keptComponent {
                if droppedRun, !kept.isEmpty {
                    kept.append("…")
                }
                kept.append(keptComponent)
                droppedRun = false
            } else {
                droppedRun = true
            }
        }
        if kept.isEmpty {
            // 種別が分からないパスは有無だけ示す
            if !components.isEmpty {
                shortened += "/…"
            }
        } else {
            shortened += "/" + kept.joined(separator: "/")
            if droppedRun {
                shortened += "/…"
            }
        }
        return shortened
    }

    /// URL外に現れた長いトークン列（署名・pot等）を伏せる。
    /// 通常の単語・ドメイン名程度の長さは残す
    private static func redactingLongTokens(
        _ text: String) -> String {
        var result = ""
        var run = ""
        func flushRun() {
            result += run.count >= 24 ? "…" : run
            run = ""
        }
        for character in text {
            if character.isLetter || character.isNumber
                || "-_~%+/=.".contains(character) {
                run.append(character)
            } else {
                flushRun()
                result.append(character)
            }
        }
        flushRun()
        return result
    }

    private func handleItemFailed(
        item: AVPlayerItem,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        autoplay: Bool, generation: Int) {
        guard generation == loadGeneration,
              item === player.currentItem,
              attempts.indices.contains(candidateIndex),
              attempts[candidateIndex].candidate.url
                == attempt.candidate.url,
              failedHandledItem !== item else { return }
        failedHandledItem = item
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        // 失敗したURL種別の切り分け用（無ければ従来表示のまま）
        let diagnostic = Self.sanitizedErrorComment(
            item.errorLog()?.events.last?.errorComment)
        if candidateIndex + 1 < attempts.count {
            let nsError = item.error as NSError?
            advanceAfterFailure(
                attempt: attempt, autoplay: autoplay,
                generation: generation,
                reason: nsError.map {
                    "再生エラー \($0.domain) \($0.code)"
                } ?? "再生エラー",
                diagnostic: diagnostic ?? "")
        } else {
            if attempt.candidate.isVP9HLS {
                vp9Failed = true
            }
            let nsError = item.error as NSError?
            // メディア基盤リセットの自動再試行が控えている間は
            // 再生意図を消さない。消すとreloadCurrentPlaybackが
            // shouldPlay=falseで読み直し、再生中だったのに
            // 一時停止で戻ってしまう。再試行までの間にユーザーが
            // 一時停止すればpause()側で意図が消え、そちらが勝つ
            let willRetryMediaReset = nsError?.code == -11819
                && mediaResetRetryCount < 2
            isLoading = false
            isBuffering = false
            isPlaying = false
            if !willRetryMediaReset {
                wantsToPlay = false
            }
            allAttemptsFailed = true
            stallWatchdogTask?.cancel()
            stallWatchdogTask = nil
            recordStallDiag(
                event: "最終失敗（アイテム失敗）",
                attempt: attempt, item: item,
                extra: "理由="
                    + (nsError.map {
                        "再生エラー \($0.domain) \($0.code)"
                    } ?? "再生エラー")
                    + (diagnostic.map { " / " + $0 } ?? "")
                    + " audioOnly=\(currentAudioOnly)"
                    + " 試行列=[\(attemptsDiagText())]")
            // メディア基盤リセットはアイテム作り直しで
            // 直ることが多いため、2回まで自動で再試行する
            if willRetryMediaReset {
                mediaResetRetryCount += 1
                errorMessage = nil
                mediaResetTask?.cancel()
                mediaResetTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(
                        nanoseconds: 500_000_000)
                    guard !Task.isCancelled else { return }
                    self?.reloadCurrentPlayback()
                }
                return
            }
            // オフライン起因の失敗は生のエラー文ではなく、
            // 解決失敗時と同じ注意文（理由だけ）にする。
            // 診断は上のrecordStallDiagに残っている
            if Settings.offlineModeEnabled {
                errorMessage = L("オフラインモードです") + "\n"
                    + L("オフラインモードのため再生できません")
            } else if OfflineState.shared.isOffline {
                errorMessage = L("オフラインです") + "\n"
                    + L("インターネット接続を確認してください")
            } else {
                let status = loaderStatus(for: attempt)
                errorMessage = L("再生エラー: ")
                    + (item.error?.localizedDescription ?? L("不明"))
                    + (nsError.map {
                        " (\($0.domain) \($0.code))"
                    } ?? "")
                    + (status.isEmpty
                       ? "" : Lf(" / 取得: %@", "\(status)"))
                    + (diagnostic.map {
                        Lf(" / 詳細: %@", "\($0)")
                    } ?? "")
            }
        }
    }

    /// 無進捗監視。readyToPlay後も再生位置が
    /// 進まないまま10秒経ったら、この候補は再生できない
    /// ものとして次の候補へ落とす。一時停止中・シーク中・終端付近では
    /// 数えず、途中で再開を数回試みる。次の候補が無い
    /// 場合は落とさず、再開試行だけ続ける
    private func startStallWatchdog(
        item: AVPlayerItem,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        autoplay: Bool, generation: Int) {
        stallWatchdogTask?.cancel()
        let attemptIndex = candidateIndex
        let currentAttemptGeneration = attemptGeneration
        stallWatchdogTask = Task { [weak self] in
            var lastPosition: Double? = nil
            var lastAdvanceAt = Date()
            var lastRetryAt = Date.distantPast
            var lastDiagAt = Date.distantPast
            // 確認間隔は状態で変える。位置が進んでいる間は
            // 1秒、一時停止中は2秒に落とし、無進捗を数えて
            // いる間だけ従来の0.5秒で見る（再開直後の
            // 数え始めが最大2秒遅れる代わりに、常時0.5秒
            // 起床し続けない。4秒再開試行・10秒落下の
            // 閾値自体は変えない）
            var interval: UInt64 = 500_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard let self, !Task.isCancelled,
                      generation == self.loadGeneration,
                      currentAttemptGeneration == self.attemptGeneration,
                      attemptIndex == self.candidateIndex,
                      item === self.player.currentItem
                else { return }
                let position = self.player.currentTime().seconds
                let now = Date()
                // 数えない状態では起点を今へ移す
                guard self.wantsToPlay, !self.ended,
                      self.errorMessage == nil,
                      self.pendingSeekTarget == nil,
                      item.status == .readyToPlay,
                      position.isFinite,
                      !(self.duration > 0
                        && position >= self.duration - 0.5)
                else {
                    lastPosition = position.isFinite ? position : nil
                    lastAdvanceAt = now
                    interval = self.wantsToPlay
                        ? 500_000_000 : 2_000_000_000
                    continue
                }
                // Shortsのループ等で位置が頭へ戻ったら数え直す
                // （戻った後の再生を無進捗と誤判定しない）
                if let last = lastPosition, position < last - 1 {
                    lastPosition = position
                    lastAdvanceAt = now
                    interval = 1_000_000_000
                    continue
                }
                if let last = lastPosition,
                   position > last + 0.25 {
                    lastPosition = position
                    lastAdvanceAt = now
                    interval = 1_000_000_000
                    continue
                }
                if lastPosition == nil {
                    lastPosition = position
                    lastAdvanceAt = now
                    interval = 1_000_000_000
                    continue
                }
                // 無進捗を数えている間は0.5秒間隔に戻す
                interval = 500_000_000
                let frozen = now.timeIntervalSince(lastAdvanceAt)
                if frozen >= 10 {
                    if attemptIndex + 1 < self.attempts.count {
                        self.advanceAfterFailure(
                            attempt: attempt, autoplay: autoplay,
                            generation: generation, reason: "無進捗")
                        return
                    }
                    // 落ち先が無い場合は再開試行を続けつつ、
                    // 30秒無進捗なら打ち切ってエラー化する
                    // （低速回線の回復待ちを潰さない長さ）
                    if frozen >= 30 {
                        self.advanceAfterFailure(
                            attempt: attempt, autoplay: autoplay,
                            generation: generation,
                            reason: "無進捗タイムアウト")
                        return
                    }
                    if now.timeIntervalSince(lastDiagAt) >= 10 {
                        lastDiagAt = now
                        self.recordStallDiag(
                            event: "無進捗（落下先なし・停止継続）",
                            attempt: attempt, item: item,
                            extra: "audioOnly="
                                + "\(self.currentAudioOnly)"
                                + " 試行列="
                                + "[\(self.attemptsDiagText())]")
                    }
                }
                if frozen >= 4,
                   now.timeIntervalSince(lastRetryAt) >= 4 {
                    lastRetryAt = now
                    self.player.playImmediately(
                        atRate: self.effectiveRate)
                    self.refreshBuffering()
                }
            }
        }
    }

    /// HDRトグルを押せるか。ショート（sponsorBlockEnabled
    /// =false）とMusic（音声のみ）は対象外。端末がHDR表示
    /// 非対応なら押せない（トグル自体は常時表示）。
    /// HDR経路はVP9 HLSだけなので、VP9のHWデコードが
    /// 使える端末で動画がHDR対応の時だけ押せる
    private func hdrIsAvailable(audioOnly: Bool) -> Bool {
        !audioOnly && sponsorBlockEnabled
            && AVPlayer.eligibleForHDRPlayback
            && VideoDecoderSupport.vp9HardwareSupported
            && qualities.contains { $0.isHDRSupported }
    }

    /// 画質選択のビットレート／通信量をHDR形式の値で
    /// 出してよいか（HDR失敗でSDRへ落ちた動画ではSDR値）。
    /// 行の「・HDR」自体は動画のHDR対応有無で決まるため、
    /// トグルOFFでも消えない
    var hdrQualityLabelEnabled: Bool {
        hdrAvailable && hdrEnabled && !vp9Failed
    }

    /// 再生候補の試行順を決める材料
    private struct AttemptContext {
        var candidates: [InnerTube.StreamCandidate]
        var qualities: [InnerTube.QualityOption]
        var selectedQualityHeight: Int?
        var hdrEnabled: Bool
        /// 通常動画か（ショート・Musicはfalse）
        var isNormalVideo: Bool
        var audioOnly: Bool
        var vp9Failed: Bool
    }

    private var currentAttemptContext: AttemptContext {
        AttemptContext(
            candidates: candidates, qualities: qualities,
            selectedQualityHeight: selectedQualityHeight,
            hdrEnabled: hdrEnabled,
            isNormalVideo: sponsorBlockEnabled,
            audioOnly: currentAudioOnly,
            vp9Failed: vp9Failed)
    }

    /// HDR経路（VP9.2 HLS）を使いたい状態か。
    /// ショート・MusicはHDR対象外
    private func hdrPlaybackWanted(
        _ context: AttemptContext) -> Bool {
        context.isNormalVideo && !context.audioOnly
            && context.hdrEnabled
            && AVPlayer.eligibleForHDRPlayback
            && context.qualities.contains { $0.isHDRSupported }
    }

    /// 絞り込み候補の元になるHLS候補
    private func baseHLSCandidate(
        _ context: AttemptContext)
        -> InnerTube.StreamCandidate? {
        context.candidates.first(where: {
            !$0.audioOnlyFormat
                && ($0.url.path.contains("manifest")
                    || $0.url.pathExtension == "m3u8")
        })
    }

    /// HLSマスターからVP9 variantだけを残して再生する候補。
    /// 使うのは、HDRオンで動画がHDR対応の時（VP9.2 HDR）と
    /// 1080p超を選んだ時（VP9 SDR。従来HLSはH.264が
    /// 1080pまでしか無く、VP9 variantはAVPlayerが
    /// 選ばなかった）だけ。VP9のHWデコードが無い端末と
    /// Music・ショートでは使わない
    private func vp9Candidate(
        context: AttemptContext? = nil)
        -> InnerTube.StreamCandidate? {
        let context = context ?? currentAttemptContext
        guard context.isNormalVideo, !context.audioOnly,
              !context.vp9Failed,
              VideoDecoderSupport.vp9HardwareSupported
        else { return nil }
        let hdrWanted = hdrPlaybackWanted(context)
        let highWanted = (context.selectedQualityHeight ?? 0) > 1080
            && context.qualities.contains { $0.height > 1080 }
        guard hdrWanted || highWanted,
              var candidate = baseHLSCandidate(context)
        else { return nil }
        candidate.vp9HLSHDR = hdrWanted
        candidate.vp9MaxHeight =
            context.selectedQualityHeight ?? 1080
        return candidate
    }

    /// 再生プラン（最小構成）: HDR／1080p超は
    /// VP9 HLS→通常候補、通常は通常候補だけ、
    /// MusicはAAC→HLS（解決側で候補順を確定済み）。
    /// 直接／中継の二重試行はしない（VP9絞り込みと
    /// HDRオフのvariant除外だけ中継が要る）
    private func buildAttempts(
        context: AttemptContext? = nil)
        -> [(candidate: InnerTube.StreamCandidate, proxied: Bool)] {
        let context = context ?? currentAttemptContext
        var result: [(candidate: InnerTube.StreamCandidate,
                      proxied: Bool)] = []
        if let vp9 = vp9Candidate(context: context) {
            result.append((vp9, true))
        }
        result += context.candidates.map { ($0, false) }
        return result
    }

    /// HDRトグル切替。位置を保持して経路を作り直す
    func setHDR(enabled: Bool) {
        Settings.hdrPlayback = enabled
        hdrEnabled = enabled
        vp9Failed = false
        guard hdrAvailable, !candidates.isEmpty else { return }
        if currentTime > 1 { pendingResumeTime = currentTime }
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        allAttemptsFailed = false
        attempts = buildAttempts()
        candidateIndex = 0
        ended = false
        errorMessage = nil
        isLoading = true
        startCandidate(autoplay: wantsToPlay,
                       generation: loadGeneration)
    }

    func setQuality(height: Int?) {
        // 手動指定は開始時画質制限より優先する
        startupCapTask?.cancel()
        startupCapTask = nil
        startupCapActive = false
        // 画質を変えたらVP9経路の失敗記憶を解除する
        if height != selectedQualityHeight {
                vp9Failed = false
            }
        selectedQualityHeight = height
        // 先頭候補が変わる場合だけ作り直す（2160p選択で
        // VP9が先頭になる、VP9上限が変わる等）。先頭が
        // 同じ従来HLSのままならアイテムの上限変更だけ
        func identity(
            _ candidate: InnerTube.StreamCandidate) -> String {
            "\(candidate.url.absoluteString)"
                + "|\(candidate.vp9HLSHDR.map { "\($0)" } ?? "-")"
                + "|\(candidate.vp9MaxHeight ?? -1)"
        }
        let newAttempts = buildAttempts()
        let firstChanged = newAttempts.first.map {
            identity($0.candidate)
        } != currentStreamCandidate.map(identity)
        if firstChanged, !candidates.isEmpty {
            if currentTime > 1 { pendingResumeTime = currentTime }
                stallWatchdogTask?.cancel()
            stallWatchdogTask = nil
            statusObservation?.invalidate()
            statusObservation = nil
            allAttemptsFailed = false
            attempts = newAttempts
            candidateIndex = 0
            ended = false
            errorMessage = nil
            isLoading = true
            startCandidate(autoplay: wantsToPlay,
                           generation: loadGeneration)
            return
        }
        if let item = player.currentItem {
            applyQuality(to: item, candidate: currentStreamCandidate)
        }
    }

    /// 再読み込みボタンを押せるか（再生中の動画がある時だけ）
    var canReload: Bool { currentVideoID != nil }

    /// 現在の動画を再読み込みする。再生位置・再生／一時停止・
    /// 画質・HDR・字幕・チャプターは保持し、バッファは捨てて
    /// アイテムから作り直す。終了済みの場合は頭から再生する。
    /// 通常は解決済み候補を使い追加のplayerリクエストを出さない。
    /// 全候補失敗後、またはエラー中で候補が10分を超えた時だけ
    /// 失効候補を繰り返さず解決からやり直す
    func reloadCurrentPlayback() {
        guard let videoID = currentVideoID else { return }
        let position = ended ? 0 : max(currentTime, 0)
        let shouldPlay = ended || wantsToPlay
        if let fileURL = currentFileURL {
            // ダウンロード済み／Musicキャッシュ。同じファイルを
            // 新しいアイテムで開き直す（位置は後から戻すが、
            // 一時停止状態は再生開始前に渡し一瞬鳴らさない）
            let savedChapters = chapters
            let savedDuration = duration
            let savedAudioTrackID = preferredAudioTrackID
            loadFile(url: fileURL, videoID: videoID,
                     audioOnly: currentAudioOnly,
                     expectedDuration: expectedDuration,
                     autoplay: shouldPlay)
            preferredAudioTrackID = savedAudioTrackID
            scheduleRefreshAudioTracks()
            chapters = savedChapters
            if savedDuration > 0 { duration = savedDuration }
            bufferedFraction = 0
            if position > 0 { seek(to: position) }
            currentTime = position
            return
        }
        let candidateExpired = candidatesResolvedAt.map {
            Date().timeIntervalSince($0) >= 600
        } ?? false
        let needsResolveAgain = allAttemptsFailed
            || (errorMessage != nil && candidateExpired)
        if !candidates.isEmpty, !needsResolveAgain {
            // 解決済み候補でアイテムだけ作り直す。旧アイテムを
            // 外した時点でそのバッファは捨てられ、マニフェスト・
            // セグメントを取り直す。VP9の失敗記憶も
            // 消して、VP9経路から試し直す
            pendingResumeTime = position
            pendingSeekTarget = position > 0 ? position : nil
            pendingSeekStartedAt = Date()
                vp9Failed = false
                    attempts = buildAttempts()
            candidateIndex = 0
            ended = false
            errorMessage = nil
            isLoading = true
            isBuffering = false
            bufferedFraction = 0
            wantsToPlay = shouldPlay
            seekResumeTask?.cancel()
            seekResumeTask = nil
                stallWatchdogTask?.cancel()
            stallWatchdogTask = nil
            statusObservation?.invalidate()
            statusObservation = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            streamLoader = nil
                        currentTime = position
            startCandidate(autoplay: shouldPlay,
                           generation: loadGeneration)
            return
        }
        // 候補が無い（解決失敗・解決中）場合は解決からやり直す。
        // 先読み済み解決結果は使わず、画質・
        // チャプター・字幕・位置は引き継ぐ
        let savedQuality = selectedQualityHeight
        let savedChapters = chapters
        let savedDuration = duration
        let cacheKey = Self.prefetchKey(videoID: videoID,
                                        audioOnly: currentAudioOnly)
        prefetched[cacheKey] = nil
        prefetchedAt[cacheKey] = nil
        reloadResumeTime = position > 0 ? position : nil
        reloadHandoffVideoID = videoID
        captionRestorePending = true
        captionRestoreID = selectedCaptionID
        audioTrackRestoreID = preferredAudioTrackID
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        streamLoader = nil
        load(videoID: videoID, autoplay: shouldPlay,
             audioOnly: currentAudioOnly,
             expectedDuration: expectedDuration, force: true)
        selectedQualityHeight = savedQuality
        chapters = savedChapters
        if savedDuration > 0 { duration = savedDuration }
        bufferedFraction = 0
        currentTime = position
        if position > 0 {
            pendingSeekTarget = position
            pendingSeekStartedAt = Date()
        }
    }

    /// 再生開始から2秒後に開始時画質制限を外し、
    /// 通常の画質選択（自動／デフォルト／手動）へ戻す
    private func scheduleStartupCapRelease() {
        guard startupCapActive else { return }
        startupCapTask?.cancel()
        let generation = loadGeneration
        let videoID = currentVideoID
        startupCapTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled,
                  generation == self.loadGeneration,
                  videoID == self.currentVideoID,
                  self.startupCapActive else { return }
            self.startupCapActive = false
            self.startupCapTask = nil
            if let item = self.player.currentItem {
                self.applyQuality(
                    to: item,
                    candidate: self.currentStreamCandidate)
            }
        }
    }

    private func applyQuality(
        to item: AVPlayerItem,
        candidate: InnerTube.StreamCandidate? = nil) {
        // 開始時画質制限中は480p30を上限にする。
        // 解像度上限に加え、480p60 variantを掴まないよう
        // ビットレート上限も付ける（fps自体を直接指定する
        // 手段が無いため近似。手動指定が480p以下ならそちら）
        if startupCapActive {
            let cap = min(selectedQualityHeight ?? 480, 480)
            item.preferredMaximumResolution = CGSize(
                width: CGFloat(cap) * 16.0 / 9.0,
                height: CGFloat(cap))
            let quality = qualities
                .filter { $0.height <= 480 }
                .max { $0.height < $1.height }
            if let quality, quality.bitrate > 0 {
                let factor = (quality.fps ?? 30) > 30
                    ? 0.75 : 1.3
                item.preferredPeakBitRate = min(
                    Double(quality.bitrate) * factor,
                    1_600_000)
            } else {
                item.preferredPeakBitRate = 1_600_000
            }
            return
        }
        // VP9絞り込みHLSは上限高さまでABRに任せ、
        // ビットレート上限は付けない（画質行のビットレートは
        // AV1形式の値で、variantのBANDWIDTHとずれて低い
        // variantに張り付くことがあるため）
        if let candidate, candidate.isFilteredHLS {
            let cap = candidate.vp9MaxHeight
                ?? selectedQualityHeight ?? 1080
            item.preferredMaximumResolution = CGSize(
                width: CGFloat(cap) * 16.0 / 9.0,
                height: CGFloat(cap))
            item.preferredPeakBitRate = 0
            return
        }
        if let height = selectedQualityHeight {
            item.preferredMaximumResolution = CGSize(
                width: CGFloat(height) * 16.0 / 9.0,
                height: CGFloat(height))
            if let quality = qualities.first(
                where: { $0.height == height }),
               quality.bitrate > 0 {
                item.preferredPeakBitRate =
                    Double(quality.bitrate) * 1.3
            } else {
                item.preferredPeakBitRate = 0
            }
        } else {
            item.preferredMaximumResolution = .zero
            item.preferredPeakBitRate = 0
        }
    }

    func selectCaption(_ track: InnerTube.CaptionTrackInfo?) {
        selectedCaptionID = track?.id
        captionCues = []
        currentCaption = nil
        captionTask?.cancel()
        captionTask = nil
        guard let track else { return }
        let videoID = currentVideoID
        captionTask = Task { [weak self] in
            let cues = await InnerTube.captionCues(track: track)
            // 字幕取得本体（timedtext取得・解析）は
            // InnerTube.captionCues側で、HTTP失敗・空応答・
            // 形状違いはここでは区別できない。結果件数と
            // トラック種別だけ記録する
            Diag.record(
                Diag.subtitle,
                cues.isEmpty
                    ? "字幕取得: 0件（HTTP失敗/空/形状違いの"
                        + "区別は取得側担当）"
                        + " lang=\(track.languageCode)"
                        + " auto=\(track.isAutoGenerated)"
                    : "字幕取得: \(cues.count)件"
                        + " lang=\(track.languageCode)"
                        + " auto=\(track.isAutoGenerated)")
            guard let self, !Task.isCancelled,
                  currentVideoID == videoID,
                  selectedCaptionID == track.id else { return }
            captionCues = cues
            updateCaption(at: currentTime)
        }
    }

    private func resetAudioTracks() {
        audioTrackOptions = []
        selectedAudioTrackID = nil
        audibleGroup = nil
        audibleMediaOptions = [:]
        preferredAudioTrackID = nil
        audioTrackInfoByLanguage = [:]
    }

    /// 現在アイテムの音声レンディション一覧を取り直す。
    /// HLSマスターに複数音声（吹き替え等）が含まれていれば
    /// audibleグループに言語ごとの選択肢が出る。含まれて
    /// いなければ0〜1件で、歯車メニューには行自体を出さない。
    /// アイテム作り直し（画質／HDR切替・候補落下・再読み込み）
    /// 後はユーザーの選択へ戻す
    func refreshAudioTracks() async {
        guard let item = player.currentItem else { return }
        let generation = loadGeneration
        // HLS内の字幕レンディションはシステムが自動選択して
        // アプリの字幕オフでも表示されることがある（自動翻訳
        // 字幕が映像枠からはみ出して出ていた）。字幕は自前
        // オーバーレイで出すため、legible選択は常に切る
        if let legible = (try? await item.asset
            .loadMediaSelectionGroup(for: .legible)) ?? nil,
           legible.allowsEmptySelection,
           item.currentMediaSelection
               .selectedMediaOption(in: legible) != nil {
            item.select(nil, in: legible)
        }
        guard generation == loadGeneration,
              item === player.currentItem else { return }
        let group: AVMediaSelectionGroup? =
            (try? await item.asset
                .loadMediaSelectionGroup(for: .audible)) ?? nil
        guard generation == loadGeneration,
              item === player.currentItem else { return }
        guard let group else {
            if !audioTrackOptions.isEmpty {
                audioTrackOptions = []
            }
            selectedAudioTrackID = nil
            audibleGroup = nil
            audibleMediaOptions = [:]
            return
        }
        var options: [AudioTrackOption] = []
        var mediaOptions: [String: AVMediaSelectionOption] = [:]
        for option in group.options where option.isPlayable {
            let language = option.extendedLanguageTag
            let id = (language ?? "") + "|" + option.displayName
            guard mediaOptions[id] == nil else { continue }
            mediaOptions[id] = option
            options.append(AudioTrackOption(
                id: id,
                label: audioTrackLabel(option: option,
                                       language: language),
                languageCode: language))
        }
        audibleGroup = group
        audibleMediaOptions = mediaOptions
        if options != audioTrackOptions {
            audioTrackOptions = options
        }
        if let preferred = preferredAudioTrackID {
            // マニフェストの表示名が変わっても言語が同じ
            // 選択肢へ戻せるよう、ID一致が無ければ言語で引く
            let preferredLanguage = preferred
                .split(separator: "|").first.map(String.init)
            let matched = options.first { $0.id == preferred }
                ?? options.first {
                    $0.languageCode == preferredLanguage
                        && !(preferredLanguage ?? "").isEmpty
                }
            if let matched, let option = mediaOptions[matched.id] {
                if item.currentMediaSelection
                    .selectedMediaOption(in: group) !== option {
                    item.select(option, in: group)
                }
                preferredAudioTrackID = matched.id
                selectedAudioTrackID = matched.id
                return
            }
        }
        let selected = item.currentMediaSelection
            .selectedMediaOption(in: group)
        selectedAudioTrackID = options.first {
            mediaOptions[$0.id] === selected
        }?.id ?? options.first {
            mediaOptions[$0.id] === group.defaultOption
        }?.id
    }

    private func audioTrackLabel(
        option: AVMediaSelectionOption,
        language: String?) -> String {
        let baseLanguage = language?
            .split(separator: "-").first.map(String.init)
        if let baseLanguage, !baseLanguage.isEmpty,
           let info = audioTrackInfoByLanguage[baseLanguage],
           !info.displayName.isEmpty {
            return info.displayName
        }
        let name = option.displayName
            .trimmingCharacters(in: .whitespaces)
        // マニフェストのNAMEがitag番号だけの場合は言語名へ寄せる
        if !name.isEmpty, !name.allSatisfy(\.isNumber) {
            return name
        }
        if let baseLanguage, !baseLanguage.isEmpty {
            let locale = Locale(
                identifier: Settings.isEnglish ? "en" : "ja")
            if let localized = locale.localizedString(
                forLanguageCode: baseLanguage) {
                return localized
            }
        }
        return name.isEmpty ? L("音声トラック") : name
    }

    func selectAudioTrack(_ option: AudioTrackOption) {
        guard let item = player.currentItem,
              let group = audibleGroup,
              let mediaOption = audibleMediaOptions[option.id]
        else { return }
        let wasPlaying = isPlaying
        preferredAudioTrackID = option.id
        selectedAudioTrackID = option.id
        item.select(mediaOption, in: group)
        if wasPlaying {
            // play()はrateを1.0へ戻すため、選択中の速度
            // （長押し2倍速中はその速度）で再開する
            player.playImmediately(atRate: effectiveRate)
        }
    }

    private func updateCaption(at time: Double) {
        guard selectedCaptionID != nil else {
            if currentCaption != nil { currentCaption = nil }
            return
        }
        // 開始時刻順なので二分探索（以前は0.25秒ごとに全件走査していた）
        var lo = 0
        var hi = captionCues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if captionCues[mid].start <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        // 重なりがある場合に備え、少しだけ遡って有効なものを探す
        var index = lo - 1
        var steps = 0
        while index > 0, time >= captionCues[index].end, steps < 8 {
            index -= 1
            steps += 1
        }
        let cue = index >= 0 ? captionCues[index] : nil
        let text = (cue != nil && cue!.start <= time && time < cue!.end)
            ? cue!.text : nil
        if text != currentCaption {
            currentCaption = text
        }
    }

    var currentChapter: Chapter? {
        chapter(at: currentTime)
    }

    func chapter(at time: Double) -> Chapter? {
        var lo = 0
        var hi = chapters.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if chapters[mid].start <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo > 0 ? chapters[lo - 1] : nil
    }

    /// ローカルファイルの再生（ダウンロード済み動画／
    /// Musicのプレイリスト曲キャッシュ）。
    /// audioOnly=true はMusicキャッシュ（音声のみ）で、
    /// 同じ曲の通常再生と区別する
    /// autoplay=falseは一時停止状態の保持（再読み込み等）。
    /// 再生開始前に意図を反映し、後からpause()で止める形に
    /// しない（一瞬鳴ってしまうため）
    func loadFile(url: URL, videoID: String,
                  audioOnly: Bool = false,
                  expectedDuration: Double = 0,
                  autoplay: Bool = true) {
        cancelMusicCrossfade(discardStandby: true)
        // 同じ曲のキャッシュファイル再生へ移る場合も
        // キャプチャを捨てる。ファイル再生では取得データが
        // もう流れてこないため、未確認・未完了のキャプチャは
        // 完了できず孤児化する（確認済みで完了済みの分は
        // cancelPlaybackCapture側が登録を続ける）
        if let previousID = currentVideoID {
            MusicCacheStore.shared
                .cancelPlaybackCapture(videoID: previousID)
        }
        releaseCaptureLoader()
        musicCacheContext = nil
        // ローカル再生はサーバー履歴に送らない
        // （trackingURLを取るための解決をしないため）
        flushWatchHistory()
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        sponsorBlockTask?.cancel()
        sponsorBlockTask = nil
        captionTask?.cancel()
        captionTask = nil
        delayedPlayTask?.cancel()
        delayedPlayTask = nil
        mediaResetTask?.cancel()
        mediaResetTask = nil
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        seekResumeTask?.cancel()
        seekResumeTask = nil
        seekGeneration += 1
        pendingSeekTarget = nil
        cancelCoalescedSeek()
        pendingResumeTime = 0
        boosting = false
        boostWasPlaying = false
        effectiveRate = rate
        // 前アイテムを止め、一時停止保持なら最初から
        // 再生意図なしで開く（ready時の自動再生も効かない）
        player.pause()
        wantsToPlay = autoplay
        isPlaying = false
        currentVideoID = videoID
        currentAudioOnly = audioOnly
        currentStreamCandidate = nil
        currentFileURL = url
        candidates = []
        attempts = []
        candidateIndex = 0
        statusObservation?.invalidate()
        statusObservation = nil
        streamLoader = nil
        currentAttemptProxied = false
        allAttemptsFailed = false
        candidatesResolvedAt = nil
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        // ローカルファイルに前動画の固定画質は
        // 掛けない（ファイル自体の画質で再生する）
        selectedQualityHeight = nil
        chapters = []
        sponsorSegments = []
        qualities = []
        // ローカルファイルにHDR候補は無い。前の動画のHDR状態が
        // 残るとトグルだけ出て切り替えても効かないため消す
        hdrAvailable = false
        hdrActiveHeight = nil
        vp9Failed = false
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
        resetAudioTracks()
        premiereDate = nil
        isUpcoming = false
        loadStartedAt = Date()
        resolveFinishedAt = nil
        readyAt = nil
        resolveTiming = audioOnly ? L("Musicキャッシュ") : L("ダウンロード済み")
        firstFrameRecorded = false
        playbackStarted = false
        stallCount = 0
        candidateFallCount = 0
        lastStallDiagAt = .distantPast
        uncapTask?.cancel()
        startupCapTask?.cancel()
        startupCapTask = nil
        startupCapActive = false
        isLoading = true
        isBuffering = false
        errorMessage = nil
        ended = false
        currentTime = 0
        bufferedFraction = 0
        clock.liveBehind = nil
        // キャッシュした音声のみ形式も長さ2倍誤認があり得る。
        // 曲情報の実長を渡し、表示・終端補正に使う
        // （終端を切るのは誤認を確認した時だけ。位置監視側）
        self.expectedDuration = audioOnly ? expectedDuration : 0
        pendingExpectedDuration = 0
        duration = self.expectedDuration
        let item = AVPlayerItem(url: url)
        item.preferredMaximumResolution = .zero
        item.preferredPeakBitRate = 0
        // ファイル欠損・破損・非対応形式を黒画面／無音のままに
        // せず、失敗をエラーとして出す
        statusObservation = item.observe(\.status, options: [.new]) {
            [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, generation == self.loadGeneration,
                      item === self.player.currentItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.isLoading = false
                    self.readyAt = Date()
                    // バックグラウンド音声継続中はreadyでも
                    // 映像無効化を適用する（attach側と同等）
                    self.applyVideoTrackState(to: item)
                    self.scheduleRefreshAudioTracks()
                    if self.wantsToPlay, self.player.rate == 0 {
                        self.play()
                    }
                case .failed:
                    self.isLoading = false
                    self.isBuffering = false
                    self.isPlaying = false
                    self.wantsToPlay = false
                    self.allAttemptsFailed = true
                    let nsError = item.error as NSError?
                    self.errorMessage = L("再生エラー: ")
                        + (item.error?.localizedDescription
                           ?? L("不明"))
                        + (nsError.map {
                            " (\($0.domain) \($0.code))"
                        } ?? "")
                default:
                    break
                }
            }
        }
        player.replaceCurrentItem(with: item)
        applyVideoTrackState(to: item)
        if audioOnly {
            WaveformAnalyzer.shared.itemChanged(item)
        }
        if item.status == .failed {
            isLoading = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            errorMessage = L("再生エラー: ")
                + (item.error?.localizedDescription ?? L("不明"))
            return
        }
        if item.status == .readyToPlay {
            isLoading = false
            readyAt = Date()
            scheduleRefreshAudioTracks()
        }
        if autoplay {
            play()
        } else {
            player.pause()
            isPlaying = false
            refreshBuffering()
        }
    }

    func play() {
        // エラーで止まっていたら再読み込みしてから再生。
        // load(videoID:)は同一動画・同一audioOnlyだと
        // 早期returnしてplay()を呼び直すため無限再帰になる。
        // reloadCurrentPlaybackは位置・audioOnlyを引き継ぐ
        if errorMessage != nil, currentVideoID != nil {
            wantsToPlay = true
            reloadCurrentPlayback()
            return
        }
        boosting = false
        boostWasPlaying = false
        wantsToPlay = true
        // 音声セッションは再生開始時に有効化する（起動時に有効化すると
        // 他アプリの音楽を止めてしまうため、App側ではカテゴリ設定のみ）。
        // loadを経ない初回再生でもメインスレッドで同期setActive
        // しない（数百ms引っかかることがある）。裏で有効化し、
        // 再生開始自体は待たせない（load開始時と同じ方式）
        activateAudioSessionEarly()
        if ended {
            ended = false
            player.seek(to: .zero)
        }
        player.playImmediately(atRate: rate)
        if musicCrossfadeActive {
            standbyPlayer?.playImmediately(atRate: rate)
        }
        effectiveRate = rate
        isPlaying = true
        refreshBuffering()
    }

    func pause() {
        boosting = false
        boostWasPlaying = false
        effectiveRate = rate
        wantsToPlay = false
        seekResumeTask?.cancel()
        seekResumeTask = nil
        player.pause()
        if musicCrossfadeActive {
            standbyPlayer?.pause()
        }
        isPlaying = false
        isBuffering = false
        // 一時停止時点で視聴位置を確定送信する（再開位置の記録用）
        reportWatchtime(isFinal: true)
    }

    /// 長押し2倍速の開始・終了。effectiveRateも合わせて更新し、
    /// 弾幕の補間が実速度に追従できるようにする
    func setBoosting(_ on: Bool) {
        if on {
            // 一時停止中は長押しで再生を始めない
            guard wantsToPlay, !ended,
                  player.currentItem != nil else { return }
            boosting = true
            boostWasPlaying = true
            player.rate = 2.0
            effectiveRate = 2.0
            isPlaying = true
        } else if boosting {
            let restorePlaying = boostWasPlaying && wantsToPlay
                && !ended
            boosting = false
            boostWasPlaying = false
            effectiveRate = rate
            if restorePlaying {
                player.rate = rate
                isPlaying = true
            } else {
                player.pause()
                isPlaying = false
            }
        }
    }

    func togglePlayPause() {
        // rateではなく意図で判定する（読み込み中・stall中はrate=0でも
        // 再生意図があるため、タップは一時停止として扱う）
        if ended { play() } else if wantsToPlay { pause() } else { play() }
    }

    func setRate(_ newRate: Float) {
        if musicCrossfadeActive, newRate != 1 {
            cancelMusicCrossfade(discardStandby: false)
        }
        rate = newRate
        // rateが0（読み込み・stall・シーク待ち）でも
        // effectiveRateを即更新する。古いままだとシーク
        // 完了・再開監視が旧速度で再生を再開し、弾幕の
        // 補間速度とも食い違う
        effectiveRate = newRate
        if player.rate > 0 { applyRate() }
    }

    private func applyRate() {
        // 1.0の時も必ず反映する。以前は1.0だと何もせず、
        // 2倍速から1倍速へ戻しても実速度が2倍のまま残り得た
        // （弾幕の補間速度と食い違ってガタつく要因にもなる）
        player.rate = rate
        effectiveRate = rate
    }

    /// SponsorBlock区間に入ったら末尾へ飛ばす
    private func skipSponsorIfNeeded(at time: Double) {
        guard sponsorBlockEnabled, !sponsorSegments.isEmpty else { return }
        for segment in sponsorSegments
        where time >= segment.start && time < segment.end - 0.3 {
            // 区間内へ戻って再判定しないよう正確に飛ばす
            seek(to: segment.end, exact: true)
            skipNotice = Lf("%@をスキップ", "\(segment.label)")
            skipNoticeTask?.cancel()
            skipNoticeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                self?.skipNotice = nil
            }
            return
        }
    }

    /// exact=true はフレーム正確に飛ばす（スポンサー区間の
    /// 末尾など、ずれると再判定になるもの）。通常のシークは
    /// バッファ済み範囲内なら正確に、未バッファの遠い位置へ
    /// 飛ぶ時だけ±1秒の許容を付ける：許容ゼロの正確シークは
    /// セグメント取得に加えて目標フレームまでのデコード待ちが
    /// 乗り、未バッファ先では体感の反応が大きく落ちる。
    /// ショート（短い）とMusic（音声のみ・歌詞位置）は
    /// ずれの影響が大きいため常に正確に飛ばす
    func seek(to seconds: Double, exact: Bool = false) {
        seekCounter += 1
        // シークしたらクロスフェードは中止し通常切替に戻す
        // （待機側は次曲のまま保持する）
        if musicCrossfadeActive {
            cancelMusicCrossfade(discardStandby: false)
        }
        // 通常シーク（シークバー・歌詞タップ等）が来たら
        // 保留中の連打目標は捨てる。連打の確定時は保留を
        // 先に消してからここへ来るので影響しない
        cancelCoalescedSeek()
        ended = false
        seekGeneration += 1
        let generation = seekGeneration
        // 完了通知はこのアイテムのものだけ受ける。
        // load/stopの世代更新に加え、候補切替・画質切替・
        // 再読み込みでアイテムが替わった場合も旧シークの
        // 完了が新アイテムを再生しないようにする
        let seekItem = player.currentItem
        pendingSeekTarget = seconds
        pendingSeekStartedAt = Date()
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        let buffered = player.currentItem?.loadedTimeRanges.contains {
            let range = $0.timeRangeValue
            return seconds >= range.start.seconds - 0.5
                && seconds <= range.start.seconds
                    + range.duration.seconds + 0.5
        } ?? false
        // 距離は表示時刻でなく実位置で見る。連打確定時は
        // 表示時刻が既に目標へ追従しているため、表示で見ると
        // 遠い位置でも常に正確シークになってしまう
        let actualTime = player.currentTime().seconds
        let tolerance: CMTime = exact || buffered || loopEnabled
            || currentAudioOnly
            || abs(seconds - (actualTime.isFinite
                              ? actualTime : currentTime)) <= 2
            ? .zero
            : CMTime(seconds: 1, preferredTimescale: 600)
        // automaticallyWaitsToMinimizeStalling=false のため、シーク先が
        // 未バッファだとrateが0に落ちたまま再開しないことがある。
        // 完了通知を待ってから再開すると、データ到着後も完了
        // 処理の分だけ表示が遅れるため、再生意図があれば
        // シーク開始時点でrateを立て、届いたらすぐ流れる形にする
        // （一時停止中のシークでは再開しない）。
        player.seek(to: time, toleranceBefore: tolerance,
                    toleranceAfter: tolerance) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      generation == self.seekGeneration,
                      let seekItem,
                      seekItem === self.player.currentItem
                else { return }
                self.pendingSeekTarget = nil
                // finished=falseでも再開を試みる。直後の
                // playImmediately等でシークが中断扱いになると
                // finished=falseで返り、ここで諦めるとrateが
                // 落ちたまま止まり続ける（世代一致＝新しい
                // シークに置き換わっていないことは確認済み）
                guard self.wantsToPlay,
                      !self.ended,
                      self.player.currentItem != nil else { return }
                self.player.playImmediately(atRate: self.effectiveRate)
                self.isPlaying = true
                self.refreshBuffering()
            }
        }
        if wantsToPlay {
            player.playImmediately(atRate: effectiveRate)
            refreshBuffering()
            startSeekResumeWatchdog(
                generation: generation, item: seekItem)
        } else {
            seekResumeTask?.cancel()
            seekResumeTask = nil
        }
        currentTime = seconds
    }

    /// シーク後に実際に再生が始まるまで見張り、rateが
    /// 落ちたままなら再開を掛け直す。位置監視の安全網は
    /// 位置が止まっている間呼ばれないことがあり、未
    /// バッファ位置へのシーク（10秒戻し等）で止まった
    /// ままになるため、シーク時だけ最大30秒・0.5秒間隔で
    /// 確認する（再生状態になれば即終了。一時停止・停止・
    /// 読み直し・次のシークで打ち切る）
    private func startSeekResumeWatchdog(
        generation: Int, item seekItem: AVPlayerItem?) {
        seekResumeTask?.cancel()
        seekResumeTask = Task { [weak self] in
            for tick in 0..<60 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      generation == self.seekGeneration,
                      let seekItem,
                      seekItem === self.player.currentItem
                else { return }
                if !self.wantsToPlay || self.ended
                    || self.errorMessage != nil {
                    return
                }
                guard let item = self.player.currentItem else {
                    continue
                }
                if item.status == .failed { return }
                guard item.status == .readyToPlay else { continue }
                if self.player.timeControlStatus == .playing {
                    return
                }
                guard self.player.rate == 0 else { continue }
                let hasData = item.isPlaybackLikelyToKeepUp
                    || !item.isPlaybackBufferEmpty
                // バッファ表示フラグが実データと食い違って
                // 立たない場合もあるため、シーク完了後2秒
                // 経っても止まっていたら2秒おきに無条件で
                // 再開を試みる
                if hasData
                    || (tick >= 4 && tick % 4 == 0
                        && self.pendingSeekTarget == nil) {
                    self.player.playImmediately(
                        atRate: self.effectiveRate)
                    self.isPlaying = true
                    self.refreshBuffering()
                }
            }
        }
    }

    /// ±10秒スキップ。連打中は目標時刻だけ加算して表示を
    /// 追従させ、0.3秒止まったら1回だけシークする。
    /// 単発でも0.3秒遅れるが、表示は即動くため体感の
    /// 反応は落ちない想定（実機確認待ち）
    func seekBy(_ delta: Double) {
        seekCounter += 1
        if musicCrossfadeActive {
            cancelMusicCrossfade(discardStandby: false)
        }
        let base = coalescedSeekTarget ?? currentTime
        let target = min(max(base + delta, 0),
                         duration > 0 ? duration
                             : max(base + delta, 0))
        coalescedSeekTarget = target
        coalescedSeekGeneration += 1
        let generation = coalescedSeekGeneration
        // 保留中も位置監視が旧位置を書き戻さないよう
        // 実行中シークと同じ保持を効かせる
        pendingSeekTarget = target
        pendingSeekStartedAt = Date()
        currentTime = target
        ended = false
        coalescedSeekTask?.cancel()
        coalescedSeekTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled,
                  generation == self.coalescedSeekGeneration,
                  let target = self.coalescedSeekTarget
            else { return }
            self.coalescedSeekTarget = nil
            self.coalescedSeekTask = nil
            self.seek(to: target)
        }
    }

    /// 現在の統計情報（歯車メニュー表示用、1行分）
    struct PlaybackStat: Identifiable {
        var label: String
        var value: String
        /// 同名ラベル（映像／音声トラックが複数ある場合等）でも
        /// 重複しないID。add側で連番を付ける
        var id: String
    }

    /// 映像の実アスペクト比（幅÷高さ）。未取得ならnil。
    /// サムネイル下敷きを映像の範囲だけに収めるために使う：
    /// 正方形アートワーク等の16:9でない動画で下敷きを枠全面に
    /// 敷くと、黒帯部分にサムネイルの補完色が見え、下敷きが
    /// 外れた瞬間に黒へ戻って一瞬色が見えていた
    var videoAspectRatio: CGFloat? {
        guard let size = player.currentItem?.presentationSize,
              size.width > 0, size.height > 0 else { return nil }
        return size.width / size.height
    }

    /// 現在アイテムの映像トラック実測（コーデック・HDR判定・
    /// 高さ）。トラック情報が取れなければnil。候補種別だけでは
    /// 実際の再生経路と食い違うことがある: 補助デコーダ登録後は
    /// 従来HLS（絞り込み無しマスター）でもAVPlayerがVP9.2 HDR
    /// variantを選び得るため、VP9 HLS候補が失敗して
    /// 従来HLSへ落ちても実際はVP9 PQ HDRで再生されている形が
    /// ある（統計で映像コーデックVP9・PQ HDRなのにHDR再生
    /// オフ（SDR経路）・VP9 HLS失敗と出た実機報告）
    private var actualVideoTrackInfo:
        (codec: String, isHDR: Bool, height: Int?)? {
        guard let item = player.currentItem else { return nil }
        for track in item.tracks {
            guard let assetTrack = track.assetTrack,
                  assetTrack.mediaType == .video,
                  let description = assetTrack.formatDescriptions.first
            else { continue }
            let formatDescription =
                description as! CMFormatDescription
            let transfer = CMFormatDescriptionGetExtension(
                formatDescription,
                extensionKey:
                    kCMFormatDescriptionExtension_TransferFunction)
                as? String
            let upper = (transfer ?? "").uppercased()
            let isHDR = upper.contains("2084") || upper.contains("PQ")
                || upper.contains("HLG") || upper.contains("B67")
                || assetTrack.hasMediaCharacteristic(.containsHDRVideo)
            let height = item.presentationSize.height > 0
                ? Int(item.presentationSize.height.rounded())
                : (assetTrack.naturalSize.height > 0
                   ? Int(abs(assetTrack.naturalSize.height).rounded())
                   : nil)
            return (Self.codecName(formatDescription), isHDR, height)
        }
        return nil
    }

    /// HDR再生状態を実際の映像トラックへ合わせる。
    /// 表示用だけなので、歯車メニュー／統計の表示中だけ
    /// 呼ぶ（再生中の定期確認はしない）。ABRでvariantが
    /// 切り替わっても、表示中は1秒ごとの呼び出しで追従する。
    /// トラック情報が取れない間は候補側の判定のままにする
    func refreshHDRActiveHeightWithActualTrack() {
        guard !currentAudioOnly,
              let info = actualVideoTrackInfo else { return }
        let height = info.isHDR
            ? (info.height
               ?? currentStreamCandidate?.vp9MaxHeight
               ?? hdrActiveHeight)
            : nil
        if height != hdrActiveHeight {
            hdrActiveHeight = height
        }
    }

    /// 実際の再生解像度ラベル（例: 720p60、HDR再生中は
    /// 720p60・HDR）。未取得なら空。
    /// fpsは実際の映像トラックから取り、取れなければ同じ高さの
    /// 画質一覧のfpsで補う（HLSではトラック情報が空のことがある）。
    /// 「・HDR」は動画のHDR対応やトグルのON/OFFではなく、
    /// 実際にHDR経路で再生中の時だけ付ける
    var currentResolutionLabel: String {
        guard let item = player.currentItem else { return "" }
        let size = item.presentationSize
        guard size.height > 0 else { return "" }
        let height = Int(size.height.rounded())
        var fps: Int?
        for track in item.tracks {
            guard let assetTrack = track.assetTrack,
                  assetTrack.mediaType == .video,
                  assetTrack.nominalFrameRate > 0 else { continue }
            fps = Int(assetTrack.nominalFrameRate.rounded())
            break
        }
        if fps == nil {
            fps = qualities.first { $0.height == height }?.fps
        }
        let base: String
        if let fps, fps > 0 {
            base = "\(height)p\(fps)"
        } else {
            base = "\(height)p"
        }
        return hdrActiveHeight != nil ? base + "・HDR" : base
    }

    /// アプリ全体のメモリ使用量（phys_footprint、Xcodeの
    /// メモリ表示に近い値）。取得できなければnil。
    /// 統計表示中の1秒ごとの取得だけで、負荷はごく小さい
    private static func memoryUsageLabel() -> String? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size
                / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(
                to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO),
                          rebound, &count)
            }
        }
        guard result == KERN_SUCCESS, info.phys_footprint > 0
        else { return nil }
        let bytes = Double(info.phys_footprint)
        if bytes >= 1_000_000_000 {
            return String(format: "%.2f GB", bytes / 1_000_000_000)
        }
        return String(format: "%.0f MB", bytes / 1_000_000)
    }

    /// 統計表示用の再生経路。解決元は候補生成時に保持した
    /// メタ情報を使い、直接／中継はattemptの指定だけでなく
    /// VP9 HLS・HDR variant除外で強制的に
    /// プロキシローダー経由になる場合も中継として出す。
    /// HLS中継でもセグメント自体はAVPlayerが直接取得する
    /// 現仕様のため、ここでの「中継」は既存の再生開始診断と
    /// 同じくマニフェスト等の取得経路を指す
    private var playbackRouteLabel: String? {
        guard currentVideoID != nil else { return nil }
        if currentFileURL != nil {
            return Lf("%@→ローカル",
                      currentAudioOnly
                        ? L("Musicキャッシュ")
                        : L("ダウンロード済み"))
        }
        guard let candidate = currentStreamCandidate else {
            return isLoading ? L("解決中") : nil
        }
        let source: String
        if let routeSource = candidate.routeSource {
            source = "\(routeSource.clientName)"
                + "（\(routeSource.auth.label)）"
        } else {
            source = L("解決元不明")
        }
        let format: String
        if candidate.isVP9HLS {
            format = Lf("VP9 HLS（%@）",
                        candidate.vp9HLSHDR == true
                            ? "HDR" : "SDR")
        } else {
            switch candidate.streamKind {
            case .some(.hls):
                format = L("通常HLS")
            case .some(.progressive):
                format = L("プログレッシブ")
            case .some(.audioOnly):
                format = L("音声のみ")
            case nil:
                format = candidate.audioOnlyFormat
                    ? L("音声のみ") : L("形式不明")
            }
        }
        let proxied = currentAttemptProxied
            || candidate.isFilteredHLS
            || excludesHDRVariants(candidate)
        return "\(source) → \(format)・"
            + (proxied ? L("中継") : L("直接"))
    }

    /// 取得できる範囲の再生統計。表示中だけ1秒ごとに呼ばれる想定で、
    /// 常時監視はしない（負荷を増やさない）
    func playbackStats() -> [PlaybackStat] {
        refreshHDRActiveHeightWithActualTrack()
        var rows: [PlaybackStat] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty {
                let duplicateCount = rows.filter {
                    $0.label == label
                }.count
                rows.append(PlaybackStat(
                    label: label, value: value,
                    id: duplicateCount == 0
                        ? label : "\(label)#\(duplicateCount)"))
            }
        }
        func bitrate(_ bps: Double) -> String? {
            guard bps > 0, bps.isFinite else { return nil }
            if bps >= 1_000_000 {
                return String(format: "%.2f Mbps", bps / 1_000_000)
            }
            return String(format: "%.0f kbps", bps / 1_000)
        }
        add(L("メモリ使用量"), Self.memoryUsageLabel())
        add(L("動画ID"), currentVideoID)
        let state: String
        if isLoading {
            state = L("読み込み中")
        } else if player.rate > 0 {
            state = L("再生中")
        } else if let reason = player.reasonForWaitingToPlay {
            state = Lf("待機中（%@）", "\(reason.rawValue)")
        } else {
            state = L("一時停止")
        }
        add(L("状態"), state)
        add(L("再生経路"), playbackRouteLabel)
        add(L("再生位置"), Format.timeLabel(currentTime)
            + (duration > 0 ? " / " + Format.timeLabel(duration) : ""))
        add(L("再生速度"), String(format: L("%g倍"), rate))
        add(L("選択画質"), selectedQualityHeight.map { height in
            qualities.first { $0.height == height }?.label ?? "\(height)p"
        } ?? L("自動"))
        if audioTrackOptions.count > 1 {
            add(L("音声トラック"),
                audioTrackOptions.first {
                    $0.id == selectedAudioTrackID
                }?.label ?? "\(audioTrackOptions.count)")
        } else if audioTrackInfoByLanguage.count > 1 {
            // adaptiveFormatsには複数音声があるのにHLS側で
            // 選択肢が出ていない場合の切り分け用
            add(L("音声トラック"),
                Lf("応答%@件／HLS選択肢%@件",
                   "\(audioTrackInfoByLanguage.count)",
                   "\(audioTrackOptions.count)"))
        }
        add(L("HDR表示対応"),
            AVPlayer.eligibleForHDRPlayback ? L("対応") : L("非対応"))
        // 起動時に登録した補助デコーダ込みのHWデコード対応。
        // VP9 HDR候補が使えるかの切り分け用。対応と出ても
        // 解像度・プロファイル次第で実際にHWで再生される
        // とは限らない
        add(L("VP9 HWデコード"),
            VideoDecoderSupport.vp9HardwareSupported
                ? L("対応") : L("非対応"))
        // 候補種別ではなく実際の映像トラックでも判定する
        // （従来HLSがVP9 HDR variantを掴んでいる場合に
        // 「オフ（SDR経路）」と食い違わないように）
        let actualTrack = actualVideoTrackInfo
        let actualHDRHeight = actualTrack?.isHDR == true
            ? (actualTrack?.height ?? hdrActiveHeight) : nil
        add(L("HDR再生"),
            (actualHDRHeight ?? hdrActiveHeight).map {
                Lf("オン（%@p）", "\($0)")
            } ?? (hdrAvailable
                ? (hdrEnabled ? L("オフ（SDR経路）") : L("オフ"))
                : L("非対応動画")))
        // VP9 HLS経路が実際に使われているか、失敗して
        // 従来HLSへ落ちたかを見分けるため
        add("VP9 HLS",
            currentStreamCandidate?.isVP9HLS == true
                ? (currentStreamCandidate?.vp9HLSHDR == true
                    ? L("再生中（HDR）") : L("再生中（SDR）"))
                : (actualTrack?.codec.contains("vp09") == true
                    ? (actualTrack?.isHDR == true
                        ? L("再生中（従来経路・HDR）")
                        : L("再生中（従来経路・SDR）"))
                    : (vp9Failed ? L("失敗")
                        : (vp9Candidate() != nil
                            ? L("候補あり") : nil))))
        // VP9 HLSが失敗して通常HLSへ落ちた時、取得側で
        // 何が起きたか（HTTP 403等）を統計で見分けられる
        // ように、失敗理由・取得状態を優先して出す
        let failureStatuses = [
            vp9FailureStatus.isEmpty
                ? nil : "VP9 HLS: " + vp9FailureStatus,
        ].compactMap { $0 }
        let fetchStatus = !failureStatuses.isEmpty
            ? failureStatuses.joined(separator: " / ")
            : currentLoaderStatus
        add(L("取得状態"),
            lastFailureDiagnostic.isEmpty
                || fetchStatus.contains(lastFailureDiagnostic)
                ? fetchStatus
                : [fetchStatus, lastFailureDiagnostic]
                    .filter { !$0.isEmpty }
                    .joined(separator: " / "))
        guard let item = player.currentItem else { return rows }
        let size = item.presentationSize
        if size.width > 0, size.height > 0 {
            add(L("解像度"), "\(Int(size.width.rounded()))×"
                + "\(Int(size.height.rounded()))")
        }
        // トラック情報（取れる場合のみ。HLSでは空のこともある）
        var shownVideoColor = false
        for track in item.tracks {
            guard let assetTrack = track.assetTrack else { continue }
            let codec = assetTrack.formatDescriptions.first
                .map { Self.codecName($0 as! CMFormatDescription) }
            switch assetTrack.mediaType {
            case .video:
                let natural = assetTrack.naturalSize
                if natural.width > 0 {
                    add(L("映像トラック"), "\(Int(abs(natural.width).rounded()))×"
                        + "\(Int(abs(natural.height).rounded()))")
                }
                add(L("映像コーデック"), codec)
                if !shownVideoColor,
                   let description = assetTrack.formatDescriptions.first {
                    shownVideoColor = true
                    let formatDescription =
                        description as! CMFormatDescription
                    func colorValue(_ key: CFString) -> String? {
                        CMFormatDescriptionGetExtension(
                            formatDescription, extensionKey: key)
                            as? String
                    }
                    let primaries = colorValue(
                        kCMFormatDescriptionExtension_ColorPrimaries)
                    let transfer = colorValue(
                        kCMFormatDescriptionExtension_TransferFunction)
                    let matrix = colorValue(
                        kCMFormatDescriptionExtension_YCbCrMatrix)
                    add(L("色域（primaries）"), primaries ?? L("不明"))
                    add(L("伝達関数"), transfer ?? L("不明"))
                    add(L("色変換行列"), matrix ?? L("不明"))
                    let upperTransfer = (transfer ?? "").uppercased()
                    let judgement: String
                    if upperTransfer.contains("2084")
                        || upperTransfer.contains("PQ") {
                        judgement = "PQ HDR"
                    } else if upperTransfer.contains("HLG")
                        || upperTransfer.contains("B67") {
                        judgement = "HLG HDR"
                    } else if primaries?.contains("2020") == true {
                        judgement = "SDR（BT.2020）"
                    } else if primaries == nil, transfer == nil {
                        judgement = L("不明（色情報なし）")
                    } else {
                        judgement = "SDR"
                    }
                    add(L("映像HDR判定"), judgement)
                    add(L("HDRトラック特性"),
                        assetTrack.hasMediaCharacteristic(
                            .containsHDRVideo) ? L("あり") : L("なし"))
                }
                if assetTrack.nominalFrameRate > 0 {
                    add(L("フレームレート"),
                        String(format: "%.0f fps",
                               assetTrack.nominalFrameRate))
                }
                add(L("映像推定ビットレート"),
                    bitrate(Double(assetTrack.estimatedDataRate)))
            case .audio:
                add(L("音声コーデック"), codec)
                if let desc = assetTrack.formatDescriptions.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(
                       desc as! CMAudioFormatDescription)?.pointee {
                    if asbd.mChannelsPerFrame > 0 {
                        add(L("音声チャンネル"), "\(asbd.mChannelsPerFrame)ch")
                    }
                    if asbd.mSampleRate > 0 {
                        add(L("サンプルレート"),
                            String(format: "%.1f kHz",
                                   asbd.mSampleRate / 1_000))
                    }
                }
                add(L("音声推定ビットレート"),
                    bitrate(Double(assetTrack.estimatedDataRate)))
            default:
                break
            }
        }
        if !shownVideoColor, !currentAudioOnly {
            add(L("映像HDR判定"), L("不明（映像トラック情報なし）"))
        }
        // バッファ先読み量（再生位置を含む範囲の末尾まで）
        if let bufferedEnd = bufferedEnd(of: item, at: currentTime) {
            let ahead = bufferedEnd - currentTime
            if ahead.isFinite, ahead > 0 {
                add(L("バッファ先読み"), String(format: L("%.1f秒"), ahead))
            }
        }
        add(L("バッファ割合"),
            String(format: "%.0f%%", bufferedFraction * 100))
        // アクセスログ（実測ビットレート・転送量など）
        if let event = item.accessLog()?.events.last {
            add(L("ビットレート（指示）"), bitrate(event.indicatedBitrate))
            add(L("ビットレート（実測）"), bitrate(event.observedBitrate))
            add(L("ビットレート（平均）"),
                bitrate(event.indicatedAverageBitrate))
            add(L("映像ビットレート（平均）"),
                bitrate(event.averageVideoBitrate))
            add(L("音声ビットレート（平均）"),
                bitrate(event.averageAudioBitrate))
            add(L("実測ビットレート範囲"),
                [bitrate(event.observedMinBitrate),
                 bitrate(event.observedMaxBitrate)]
                    .compactMap { $0 }.joined(separator: " 〜 "))
            if event.numberOfBytesTransferred > 0 {
                add(L("転送量"), String(
                    format: "%.1f MB",
                    Double(event.numberOfBytesTransferred) / 1_000_000))
            }
            if event.numberOfMediaRequests > 0 {
                add(L("メディアリクエスト"), "\(event.numberOfMediaRequests)")
            }
            if event.startupTime > 0 {
                add(L("開始までの時間"),
                    String(format: L("%.2f秒"), event.startupTime))
            }
            if event.numberOfDroppedVideoFrames > 0 {
                add(L("ドロップフレーム"),
                    "\(event.numberOfDroppedVideoFrames)")
            }
            if event.numberOfStalls > 0 {
                add(L("ストール回数"), Lf("%@回", "\(event.numberOfStalls)"))
            }
            if event.downloadOverdue > 0 {
                add(L("ダウンロード遅延"), Lf("%@回", "\(event.downloadOverdue)"))
            }
            add(L("再生方式"), event.playbackType)
            add(L("サーバー"), event.serverAddress)
        }
        if let error = item.errorLog()?.events.last {
            // errorCommentは生URL（クエリにトークン・署名を
            // 含み得る）を含むため、統計コピーに混ざらない
            // よう短縮を通す
            add(L("直近のエラー"),
                Self.sanitizedErrorComment(error.errorComment)
                    ?? "\(error.errorDomain) \(error.errorStatusCode)")
        }
        return rows
    }

    private static func codecName(_ desc: CMFormatDescription) -> String {
        let code = CMFormatDescriptionGetMediaSubType(desc)
        let chars = [24, 16, 8, 0].map {
            Character(UnicodeScalar(UInt8((code >> $0) & 0xff)))
        }
        let raw = String(chars).trimmingCharacters(in: .whitespaces)
        switch raw {
        case "avc1": return "H.264 (avc1)"
        case "hvc1", "hev1": return "H.265 (\(raw))"
        case "vp09": return "VP9 (vp09)"
        case "av01": return "AV1 (av01)"
        case "mp4a": return "AAC (mp4a)"
        default: return raw
        }
    }


    // MARK: - Musicクロスフェード＋次曲プリロード

    /// 次曲を待機側プレーヤーへ事前に読み込む（再生はしない）。
    /// キャッシュ済み曲はファイル、未キャッシュ曲は解決して
    /// 音声のみ候補のアイテムを載せてバッファさせる。
    /// 失敗・botクールダウン中・オフラインモードでは何もせず、
    /// 従来の曲終了→次曲読み込みに落ちる
    func preloadNextMusicTrack(video: VideoItem,
                               queueIndex: Int,
                               sourceBrowseID: String?,
                               fileURL: URL?,
                               expectedDuration: Double) {
        // 次曲が現在曲と同じ曲（重複・1曲リピート全体）
        // でもプリロードする。待機側は別アイテムなので
        // 頭から重ねて再生できる
        guard currentAudioOnly,
              !musicCrossfadeActive else { return }
        if let standby, standby.video.id == video.id,
           standby.queueIndex == queueIndex,
           !standby.isStale { return }
        if standbyTaskVideoID == video.id,
           standbyTaskQueueIndex == queueIndex { return }
        if let failedAt = standbyFailureAt[video.id],
           Date().timeIntervalSince(failedAt) < 60 { return }
        discardStandby()
        standbyGeneration += 1
        let generation = standbyGeneration
        if let fileURL {
            let item = AVPlayerItem(url: fileURL)
            item.preferredForwardBufferDuration = 10
            if expectedDuration > 0 {
                item.forwardPlaybackEndTime = CMTime(
                    seconds: expectedDuration + 0.5,
                    preferredTimescale: 600)
            }
            installStandby(StandbyTrack(
                video: video, queueIndex: queueIndex,
                sourceBrowseID: sourceBrowseID,
                fileURL: fileURL,
                expectedDuration: expectedDuration,
                candidate: nil, resolution: nil,
                resolvedAt: nil,
                item: item, loader: nil),
                generation: generation)
            return
        }
        guard !Settings.offlineModeEnabled,
              InnerTube.cooldownRemainingMinutes == 0
        else { return }
        standbyTaskVideoID = video.id
        standbyTaskQueueIndex = queueIndex
        standbyTask = Task { [weak self] in
            guard let self else { return }
            let cacheKey = Self.prefetchKey(
                videoID: video.id, audioOnly: true)
            var resolution: InnerTube.PlaybackResolution
            // 解決時刻は鮮度判定の起点。キャッシュ再利用時は
            // 元の解決時刻を引き継ぎ、期限を延ばさない
            var resolvedAt: Date
            if let cached = prefetched[cacheKey],
               let at = prefetchedAt[cacheKey],
               Date().timeIntervalSince(at) < 600 {
                resolution = cached
                resolvedAt = at
            } else {
                resolution = await InnerTube.resolvePlayback(
                    videoID: video.id, isPrefetch: true,
                    audioOnly: true)
                resolvedAt = Date()
            }
            guard !Task.isCancelled,
                  generation == standbyGeneration else { return }
            standbyTask = nil
            standbyTaskVideoID = nil
            standbyTaskQueueIndex = nil
            // 解決結果は通常経路でも再利用できるよう残す
            // （クロスフェードに失敗しても次曲開始が速くなる）。
            // 時刻は実際の解決時刻のまま残し、再利用のたびに
            // 600秒期限が延びないようにする
            if !resolution.candidates.isEmpty {
                prefetched[cacheKey] = resolution
                prefetchedAt[cacheKey] = resolvedAt
                trimPrefetched()
            }
            guard let candidate = resolution.candidates.first(
                where: { $0.audioOnlyFormat })
                ?? resolution.candidates.first else {
                standbyFailureAt[video.id] = Date()
                return
            }
            // キャッシュ保存用キャプチャは本線再生中と競合する
            // ため待機側では付けない（保存予約は昇格後に
            // 候補URLから別途行われる）
            let (item, loader) = makeItem(
                attempt: (candidate: candidate, proxied: false))
            item.preferredForwardBufferDuration = 10
            installStandby(StandbyTrack(
                video: video, queueIndex: queueIndex,
                sourceBrowseID: sourceBrowseID,
                fileURL: nil,
                expectedDuration: expectedDuration,
                candidate: candidate, resolution: resolution,
                resolvedAt: resolvedAt,
                item: item, loader: loader),
                generation: generation)
        }
    }

    /// 待機側アイテムを載せてバッファさせる（音量0・一時停止）。
    /// アイテム失敗時は待機を捨てて通常切替に落とす
    private func installStandby(_ track: StandbyTrack,
                                generation: Int) {
        guard generation == standbyGeneration,
              !musicCrossfadeActive else { return }
        let standbyPlayer = standbyPlayer ?? AVPlayer()
        standbyPlayer.automaticallyWaitsToMinimizeStalling = false
        standbyPlayer.volume = 0
        self.standbyPlayer = standbyPlayer
        standby = track
        standbyStatusObservation?.invalidate()
        standbyStatusObservation = track.item.observe(
            \.status, options: [.new]
        ) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, item.status == .failed,
                      self.standby?.item === item,
                      !self.musicCrossfadeActive else { return }
                self.standbyFailureAt[track.video.id] = Date()
                self.discardStandby()
            }
        }
        // 波形タップは待機中（一時停止・音量0）のうちに
        // 先付けする。昇格後に付けると再生中アイテムへの
        // audioMix再設定で音声経路が再構成され、一瞬無音に
        // なる（アートワーク切替のタイミングで止まって
        // 聞こえる実機報告）。解析対象は本線のままなので
        // フェード中に波形へ次曲が混ざることはない
        WaveformAnalyzer.shared.prepareStandbyItem(track.item)
        standbyPlayer.replaceCurrentItem(with: track.item)
        standbyPlayer.pause()
    }

    /// 待機側を捨てる（読み込み中タスクも止める）
    private func discardStandby() {
        standbyGeneration += 1
        standbyTask?.cancel()
        standbyTask = nil
        standbyTaskVideoID = nil
        standbyTaskQueueIndex = nil
        standbyStatusObservation?.invalidate()
        standbyStatusObservation = nil
        standbyPlayer?.pause()
        standbyPlayer?.replaceCurrentItem(with: nil)
        standby = nil
    }

    /// クロスフェード開始。待機側が準備できていない・
    /// 再生意図がない・速度が等倍でない場合はfalseを返し、
    /// 呼び出し側は従来の曲終了→次曲切替に任せる
    func beginMusicCrossfade(videoID: String,
                             queueIndex: Int,
                             fadeSeconds: Double) -> Bool {
        guard !musicCrossfadeActive,
              currentAudioOnly, wantsToPlay, !ended,
              errorMessage == nil, rate == 1,
              effectiveRate == rate,
              let standby, standby.video.id == videoID,
              standby.queueIndex == queueIndex,
              !standby.isStale,
              let standbyPlayer,
              standby.item.status == .readyToPlay,
              standby.item.isPlaybackLikelyToKeepUp
                || !standby.item.isPlaybackBufferEmpty
                || standby.fileURL != nil
        else { return false }
        musicCrossfadeActive = true
        fadingOutItem = player.currentItem
        // 先付けが間に合っていなければ再生開始前に付ける
        // （付け済みなら何もしない）。解析対象は昇格まで
        // 本線のまま
        WaveformAnalyzer.shared.prepareStandbyItem(standby.item)
        standbyPlayer.volume = 0
        standbyPlayer.playImmediately(atRate: rate)
        let fade = max(fadeSeconds, 0.5)
        crossfadeTask = Task { [weak self] in
            var elapsed = 0.0
            while elapsed < fade {
                try? await Task.sleep(
                    nanoseconds: 50_000_000)
                guard let self, !Task.isCancelled,
                      self.musicCrossfadeActive else { return }
                // 一時停止中はランプを止める（再開で続きから）
                guard self.wantsToPlay else { continue }
                elapsed += 0.05
                let progress = min(elapsed / fade, 1)
                // 等パワーカーブ（重なりで音量が落ち込まない）
                let angle = progress * Double.pi / 2
                self.player.volume = Float(cos(angle))
                    * self.effectiveVolumeGain
                self.standbyPlayer?.volume = Float(sin(angle))
                    * self.standbyVolumeGain
            }
            guard let self, !Task.isCancelled,
                  self.musicCrossfadeActive else { return }
            self.promoteStandby()
        }
        return true
    }

    /// フェードできなかった場合の終端フォールバック。
    /// プリロード済み次曲が準備できていれば即昇格して
    /// 曲間の無音をほぼ無くす。できなければfalseで、
    /// 従来の次曲読み込みに落ちる
    func promotePreloadedNext(videoID: String,
                              queueIndex: Int) -> Bool {
        guard !musicCrossfadeActive, currentAudioOnly,
              let standby, standby.video.id == videoID,
              standby.queueIndex == queueIndex,
              !standby.isStale,
              standby.item.status == .readyToPlay
        else { return false }
        wantsToPlay = true
        ended = false
        // 解析対象を次曲へ切り替えてから鳴らす。タップは
        // 待機中に先付け済みなのでaudioMixには触らない
        WaveformAnalyzer.shared.itemChanged(standby.item)
        standbyPlayer?.volume = standbyVolumeGain
        standbyPlayer?.playImmediately(atRate: rate)
        promoteStandby()
        return true
    }

    /// クロスフェード中止。本線の音量を戻し、待機側は
    /// 頭へ戻して保持する（discardStandby=trueなら捨てる）。
    /// シーク・手動スキップ・設定オフ等から使う
    func cancelMusicCrossfade(discardStandby: Bool) {
        crossfadeTask?.cancel()
        crossfadeTask = nil
        if musicCrossfadeActive {
            musicCrossfadeActive = false
            fadingOutItem = nil
            player.volume = effectiveVolumeGain
            standbyPlayer?.pause()
            standbyPlayer?.volume = 0
            standbyPlayer?.seek(to: .zero)
        }
        if discardStandby {
            self.discardStandby()
        }
    }

    /// フェード完了で待機側プレーヤーを本線へ昇格させる。
    /// 旧本線は止めて待機側として再利用する。曲情報・候補・
    /// 監視類を新しい曲のものへ差し替える
    private func promoteStandby() {
        guard let standby, let standbyPlayer else {
            musicCrossfadeActive = false
            player.volume = effectiveVolumeGain
            return
        }
        crossfadeTask = nil
        musicCrossfadeActive = false
        fadingOutItem = nil
        standbyStatusObservation?.invalidate()
        standbyStatusObservation = nil
        // 旧曲の視聴記録・キャプチャを確定して捨てる
        if let previousID = currentVideoID {
            MusicCacheStore.shared
                .cancelPlaybackCapture(videoID: previousID)
        }
        releaseCaptureLoader()
        flushWatchHistory()
        loadTask?.cancel()
        loadTask = nil
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        sponsorBlockTask?.cancel()
        sponsorBlockTask = nil
        captionTask?.cancel()
        captionTask = nil
        delayedPlayTask?.cancel()
        delayedPlayTask = nil
        mediaResetTask?.cancel()
        mediaResetTask = nil
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        seekResumeTask?.cancel()
        seekResumeTask = nil
        loadGeneration += 1
        let generation = loadGeneration
        seekGeneration += 1
        pendingSeekTarget = nil
        cancelCoalescedSeek()
        pendingResumeTime = 0
        // プレーヤー入替。監視は旧から外して新へ付け直す
        let oldPlayer = player
        if let timeObserver {
            oldPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        statusObservation?.invalidate()
        statusObservation = nil
        oldPlayer.pause()
        oldPlayer.replaceCurrentItem(with: nil)
        oldPlayer.volume = 0
        player = standbyPlayer
        player.volume = effectiveVolumeGain
        self.standbyPlayer = oldPlayer
        self.standby = nil
        attachTimeObserver()
        attachTimeControlObservation()
        // 新しい曲の状態へ差し替える
        currentVideoID = standby.video.id
        currentAudioOnly = true
        currentFileURL = standby.fileURL
        currentStreamCandidate = standby.candidate
        refreshVolumeGain()
        streamLoader = standby.loader
        musicCacheContext = standby.fileURL == nil
            ? (video: standby.video,
               sourceBrowseID: standby.sourceBrowseID) : nil
        if let resolution = standby.resolution {
            candidates = resolution.candidates
            // 再生中の候補を先頭にし、残りを候補
            // フォールバック先として後ろに並べる
            // （通常経路のattachと同じ監視・落下を付けるため）
            let allAttempts = resolution.candidates.map {
                (candidate: $0, proxied: false)
            }
            if let chosen = standby.candidate,
               let chosenIndex = allAttempts.firstIndex(
                   where: { $0.candidate.url == chosen.url }) {
                attempts = [allAttempts[chosenIndex]]
                    + allAttempts.enumerated()
                        .filter { $0.offset != chosenIndex }
                        .map { $0.element }
            } else {
                attempts = allAttempts
            }
            candidateIndex = 0
            // 解決時刻はプリロード時点のものを引き継ぐ
            // （昇格時点で600秒期限を延ばさない）
            candidatesResolvedAt = standby.resolvedAt
            tracking = resolution.tracking
            trackingCPN = InnerTube.makeCPN()
            if let info = resolution.info {
                qualities = info.qualities
                captionTracks = info.captionTracks
            }
        } else {
            candidates = []
            attempts = []
            candidateIndex = 0
            candidatesResolvedAt = nil
            tracking = nil
            trackingCPN = ""
            qualities = []
            captionTracks = []
        }
        currentAttemptProxied = false
        allAttemptsFailed = false
        lastFailureDiagnostic = ""
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        selectedQualityHeight = nil
        hdrAvailable = false
        hdrActiveHeight = nil
        vp9Failed = false
        chapters = []
        sponsorSegments = []
        skipNotice = nil
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
        resetAudioTracks()
        premiereDate = nil
        isUpcoming = false
        expectedDuration = standby.candidate?.audioOnlyFormat
            == true
            ? (standby.candidate?.expectedDuration
               ?? standby.expectedDuration)
            : standby.expectedDuration
        pendingExpectedDuration = 0
        duration = expectedDuration > 0
            ? expectedDuration
            : correctedDuration(
                standby.item.duration.seconds)
        currentTime = max(
            standbyPlayer.currentTime().seconds, 0)
        bufferedFraction = 0
        clock.liveBehind = nil
        loadStartedAt = Date()
        resolveFinishedAt = Date()
        readyAt = Date()
        resolveTiming = standby.fileURL != nil
            ? L("Musicキャッシュ") : L("クロスフェード")
        firstFrameRecorded = true
        playbackStarted = true
        stallCount = 0
        candidateFallCount = 0
        isLoading = false
        isBuffering = false
        errorMessage = nil
        ended = false
        boosting = false
        boostWasPlaying = false
        effectiveRate = rate
        // 昇格後の監視は通常経路（attach）と同等にする。
        // ストリーム曲はアイテム失敗・無進捗で次の候補へ
        // 落とし、候補が尽きた時だけエラーとして
        // MusicView側の自動次曲へ繋げる。キャッシュ
        // ファイル曲は候補が無いため、loadFileと同じく
        // 失敗をエラーとして出すだけにする
        let item = standby.item
        attemptGeneration += 1
        if attempts.indices.contains(candidateIndex) {
            let attempt = attempts[candidateIndex]
            let attemptIndex = candidateIndex
            let currentAttemptGeneration = attemptGeneration
            statusObservation = item.observe(
                \.status, options: [.new]
            ) { [weak self] item, _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          generation == self.loadGeneration,
                          currentAttemptGeneration
                            == self.attemptGeneration,
                          attemptIndex == self.candidateIndex,
                          item === self.player.currentItem
                    else { return }
                    switch item.status {
                    case .readyToPlay:
                        self.handleItemReady(
                            item: item, attempt: attempt,
                            generation: generation)
                    case .failed:
                        self.handleItemFailed(
                            item: item, attempt: attempt,
                            autoplay: true,
                            generation: generation)
                    default:
                        break
                    }
                }
            }
            startStallWatchdog(
                item: item, attempt: attempt,
                autoplay: true, generation: generation)
        } else {
            statusObservation = item.observe(
                \.status, options: [.new]
            ) { [weak self] item, _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          generation == self.loadGeneration,
                          item === self.player.currentItem,
                          item.status == .failed else { return }
                    self.isLoading = false
                    self.isBuffering = false
                    self.isPlaying = false
                    self.wantsToPlay = false
                    self.allAttemptsFailed = true
                    if self.errorMessage == nil {
                        self.errorMessage = L("再生できませんでした")
                    }
                }
            }
        }
        WaveformAnalyzer.shared.itemChanged(item)
        if wantsToPlay {
            player.playImmediately(atRate: rate)
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        refreshBuffering()
        // フェード中に既に失敗・準備完了していた分は
        // KVOの変化通知が来ないため、現在状態で拾う
        if attempts.indices.contains(candidateIndex) {
            let attempt = attempts[candidateIndex]
            if item.status == .failed {
                handleItemFailed(
                    item: item, attempt: attempt,
                    autoplay: true, generation: generation)
            } else if item.status == .readyToPlay {
                handleItemReady(
                    item: item, attempt: attempt,
                    generation: generation)
            }
        } else if item.status == .failed {
            isLoading = false
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            if errorMessage == nil {
                errorMessage = L("再生できませんでした")
            }
        }
        crossfadePromotionHandler?(
            standby.video.id, standby.queueIndex)
    }

    func stop() {
        cancelMusicCrossfade(discardStandby: true)
        if let previousID = currentVideoID {
            MusicCacheStore.shared
                .cancelPlaybackCapture(videoID: previousID)
        }
        releaseCaptureLoader()
        musicCacheContext = nil
        flushWatchHistory()
        wantsToPlay = false
        seekResumeTask?.cancel()
        seekResumeTask = nil
        // 停止前のシーク完了が次の再生を始めないよう
        // 世代を進める（完了側のitem照合と二重に守る）
        seekGeneration += 1
        pendingSeekTarget = nil
        cancelCoalescedSeek()
        pendingResumeTime = 0
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        uncapTask?.cancel()
        uncapTask = nil
        startupCapTask?.cancel()
        startupCapTask = nil
        startupCapActive = false
        skipNoticeTask?.cancel()
        skipNoticeTask = nil
        skipNotice = nil
        candidateTimeoutTask?.cancel()
        candidateTimeoutTask = nil
        sponsorBlockTask?.cancel()
        sponsorBlockTask = nil
        captionTask?.cancel()
        captionTask = nil
        delayedPlayTask?.cancel()
        delayedPlayTask = nil
        mediaResetTask?.cancel()
        mediaResetTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        // プロキシ側のvariant先読み・応答キャッシュ（最大4MB）
        // も止めて捨てる（閉じた後も取得が続いて帯域と
        // メモリを使い続けていた）
        StreamProxyLoader.cancelPrefetches()
        streamLoader = nil
        candidates = []
        attempts = []
        candidateIndex = 0
        currentStreamCandidate = nil
        qualities = []
        chapters = []
        sponsorSegments = []
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
        premiereDate = nil
        isUpcoming = false
        hdrAvailable = false
        hdrActiveHeight = nil
        vp9Failed = false
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        allAttemptsFailed = false
        candidatesResolvedAt = nil
        resetAudioTracks()
        boosting = false
        boostWasPlaying = false
        effectiveRate = rate
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoID = nil
        currentAudioOnly = false
        // 再生終了後は次の前面再生に映像無効化を残さない
        videoTracksDisabledForBackground = false
        currentFileURL = nil
        expectedDuration = 0
        pendingExpectedDuration = 0
        duration = 0
        currentTime = 0
        bufferedFraction = 0
        clock.liveBehind = nil
        isPlaying = false
        isLoading = false
        isBuffering = false
        playbackStarted = false
        ended = false
        errorMessage = nil
    }
}

/// インターフェースの向き制御（横全画面でアプリ本体も回転させる）。
/// 対応向きマスクを切り替えた上で回転を要求する。マスクが横のみ／
/// 縦のみの間は回転ロック中でもその向きになる（公式の全画面方式）。
/// iPadは従来通り全向き許可のままにする。
@MainActor
enum OrientationController {
    static var mask: UIInterfaceOrientationMask =
        [.portrait, .landscape]

    /// 対応向きマスクだけ切り替える（回転要求はしない）。
    /// 動画ページ表示中は縦・横両方を許可しておき、端末を横にしたら
    /// システムがインターフェースを回転させる（回転ロック中は回らない、
    /// 公式方式）。その回転を検知して自動で横全画面に入る。
    static func setMask(_ newMask: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        mask = newMask
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            windowScene.keyWindow?.rootViewController?
                .setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    static func apply(mask newMask: UIInterfaceOrientationMask,
                      request: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        setMask(newMask)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            windowScene.requestGeometryUpdate(
                .iOS(interfaceOrientations: request)) { _ in }
        }
    }
}

/// 最小化ドラッグの進行度だけを持つ状態。指追従中は毎フレーム
/// 変わるため、これを購読するのは外枠の変換（拡大率・位置・角丸）と
/// ページのフェードだけに限る。プレーヤー本体やミニプレーヤーが
/// 購読すると、ドラッグのたびにコントロールやボタンまで再評価される
@MainActor
final class PageDragProgressState: ObservableObject {
    /// 0=動画ページ 1=ミニプレーヤー。最小化・拡大遷移も
    /// この値の補間だけで駆動し、枠と映像を一体で運ぶ
    @Published var value: CGFloat = 0
}

/// ミニプレーヤーのスナップ位置だけを持つ状態。ミニプレーヤーと
/// 遷移の外枠だけが購読する（進行度の変化では再評価されない）
@MainActor
final class MiniOffsetState: ObservableObject {
    /// 右下基準オフセット。遷移の着地／起点を実位置に合わせる
    @Published var value: CGSize = .zero
}

/// 遷移まわりで変化がまれな状態。プレーヤー本体はこちらだけを
/// 購読し、進行度の毎フレーム変化では再評価されない
@MainActor
final class PageTransitionFlagsState: ObservableObject {
    /// サムネイル起点の拡大遷移の進行度 0=サムネ位置 1=動画ページ
    @Published var openProgress: CGFloat = 1
    /// ミニプレーヤーから拡大中か。進行度は開始時点で0（最終値）に
    /// なるため、進行度だけでは遷移中かどうか分からない。拡大中は
    /// 映像の描画倍率を1倍に保ち、弾幕も出さない（開始時点で
    /// 3倍へ戻ると遷移の間ずっと高解像度で描くことになる）
    @Published var isExpandingFromMini = false
    /// 拡大中、下部コンテンツの復帰を後半まで遅らせるか。
    /// 開始時点で関連動画一覧まで戻すと、拡大アニメーションと
    /// 一覧の生成・描画が重なる
    @Published var lowerContentDeferred = false
    /// 指で下へ引っ張っている最中か。進行度の代わりにこちらで
    /// 弾幕・描画倍率・タップ可否を切り替える（切り替わりは
    /// ドラッグ開始／終了の2回だけなので再評価もその分だけ）
    @Published var dragActive = false
    /// ミニプレーヤー遷移アニメーションOFF時のフェード遷移中か。
    /// 進行度（pageDragProgress）は位置・大きさの補間には使わず、
    /// Musicプレーヤーの進捗と同じく不透明度だけを駆動する
    @Published var isFadeTransition = false
}

/// ミニプレーヤー遷移の状態の束。購読範囲を絞るため、進行度・
/// ミニ位置・フラグを別オブジェクトに分け、読み書きは従来通り
/// ここのプロパティ経由でできるようにする
@MainActor
final class PageTransitionState {
    let drag = PageDragProgressState()
    let miniOffset = MiniOffsetState()
    let flags = PageTransitionFlagsState()
    /// ミニプレーヤー定位置の実測フレーム。通知不要のため
    /// @Publishedにせず素の値で持つ（PlaybackSession経由で
    /// 読み書きする）
    var miniRestingFrame: CGRect = .zero

    var pageDragProgress: CGFloat {
        get { drag.value }
        set { drag.value = newValue }
    }
    var openProgress: CGFloat {
        get { flags.openProgress }
        set { flags.openProgress = newValue }
    }
    var miniBaseOffset: CGSize {
        get { miniOffset.value }
        set { miniOffset.value = newValue }
    }
    var isExpandingFromMini: Bool {
        get { flags.isExpandingFromMini }
        set { flags.isExpandingFromMini = newValue }
    }
    var lowerContentDeferred: Bool {
        get { flags.lowerContentDeferred }
        set { flags.lowerContentDeferred = newValue }
    }
    var dragActive: Bool {
        get { flags.dragActive }
        set { flags.dragActive = newValue }
    }
    var isFadeTransition: Bool {
        get { flags.isFadeTransition }
        set { flags.isFadeTransition = newValue }
    }
}

/// 全画面回転・上下プル・その他の動画欄の指追従量。
/// PlaybackSession本体に置くと、ドラッグのたびにセッションを
/// 購読する全画面（ホーム・Music・動画ページ下部まで）が
/// 再評価される。実際に枠・不透明度を動かすプレーヤー側だけが
/// 購読し、補間と移動はSwiftUI/Core Animationの変換に任せる
@MainActor
final class FullscreenTransitionState: ObservableObject {
    @Published var progress: CGFloat = 0
    @Published var entering = false
    @Published var startPull: CGFloat = 0
    @Published var dragOffset: CGFloat = 0
    @Published var upNextReveal: CGFloat = 0
}

/// アプリ全体で共有する再生セッション（ミニプレーヤーの要）。
final class StreamProxyLoader: NSObject, AVAssetResourceLoaderDelegate,
                               URLSessionDataDelegate {
    static let queue = DispatchQueue(label: "ytlite.stream-proxy")
    static let scheme = "ytproxy"
    var onStatus: ((String) -> Void)?
    var userAgent = "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"
    /// 絞り込みHLS候補のvariant選択条件。nilなら通常取得。
    /// 設定時はHLSマスターから条件に合うvariantだけを
    /// 残してAVPlayerへ渡す（合うvariantが無ければ
    /// 取得失敗にして、呼び出し側が従来候補へ落とす）
    enum HLSVariantSelection {
        case vp9(hdr: Bool, maxHeight: Int?)

        var maxHeight: Int? {
            switch self {
            case .vp9(_, let maxHeight):
                return maxHeight
            }
        }
    }
    var hlsSelection: HLSVariantSelection? = nil
    /// HDRオフ時、従来HLSマスターからHDR variant
    /// （VIDEO-RANGE PQ/HLG、VP9プロファイル2/3）を
    /// 外してSDR variantだけを残す。hlsSelection指定時は
    /// そちらの絞り込み（コーデック・HDR/SDR指定済み）が
    /// 優先される
    var excludeHDRVariants = false
    /// プレイリスト蓄積の上限（バイト）。先読みの1件上限
    /// （2MB）より大きく取り、先読みを諦めた通常取得の
    /// フォールバックを狭めない。超えたら取得失敗にする
    private static let maxPlaylistBytes = 8_000_000

    /// 進行中リクエスト。プレイリストは書き換えのため
    /// 全体を溜めてから渡す
    private struct Pending {
        let loadingRequest: AVAssetResourceLoadingRequest
        /// キャンセル時に即止めるためのタスク参照。getAllTasks
        /// 経由だと非同期で、その間も旧位置の取得が接続と
        /// 帯域を取り合い、シーク先の取得が遅れる
        var task: URLSessionDataTask
        /// 取得URL
        var url: URL
        /// 先読みキャッシュのキー
        let cacheKey: String
        let userAgent: String
        weak var loader: StreamProxyLoader?
        /// 開始時点の先読み世代。stop()で世代が進んだ後の
        /// 完了では、閉じた動画のvariant先読みを再開しない
        let generation: Int
        var playlistData = Data()
        var mimeType: String?
    }
    /// 進行中リクエストはタスクIDで引く。アクセスは全てSelf.queue上
    /// （resourceLoaderデリゲートもURLSessionデリゲートも同じキュー）
    private static var pending: [Int: Pending] = [:]
    // MARK: 再生開始の先読みキャッシュ
    //
    // HLS開始は「マスター→variantプレイリスト→初回セグメント」と
    // 往復が直列に3回並ぶ。マスター取得完了の時点でvariant
    // プレイリストを並行先読みしておくと、AVPlayerの要求が
    // キャッシュ命中／進行中取得への相乗りになり、往復1回分
    // （推定50〜300ms）開始が早くなる。セグメントは
    // リダイレクト取得のため先読みしない。
    // キャッシュは1回使ったら捨てる（ライブの古いプレイリストを
    // 繰り返し渡さないため）。命中しなければ通常取得そのまま。
    private struct CachedResponse {
        var data: Data
        var mimeType: String?
        var storedAt: Date
        var ttl: TimeInterval
    }
    private struct Waiter {
        let loadingRequest: AVAssetResourceLoadingRequest
        var url: URL
        let cacheKey: String
        let userAgent: String
        weak var loader: StreamProxyLoader?
    }
    private struct Prefetch {
        let cacheKey: String
        let url: URL
        let userAgent: String
        let task: URLSessionDataTask
        var generation: Int
        var data = Data()
        var mimeType: String?
        var failed = false
        var waiters: [Waiter] = []
    }
    private static var responseCache: [String: CachedResponse] = [:]
    /// serve時の書き換え済みプレイリスト。同じ内容への
    /// 再要求（範囲違い・再取得）で全文の絞り込み＋
    /// URL書き換えを繰り返さない。キーは元データそのもの
    /// （等値判定付き）＋絞り込み条件で、内容が変われば
    /// 当たらない。Self.queue上でのみ触る
    private struct ServeCacheKey: Hashable {
        var data: Data
        var selection: String
        var excludeHDR: Bool
    }
    private static var servePayloadCache:
        [ServeCacheKey: Data] = [:]
    private static var prefetches: [Int: Prefetch] = [:]
    private static var prefetchByKey: [String: Int] = [:]
    /// 先読み世代。stop()で進め、旧世代の完了処理が
    /// キャッシュ格納・variant先読み連鎖をしないようにする
    /// （Self.queue上でのみ読み書きする）
    private static var prefetchGeneration = 0

    /// 再生停止時の後始末。相乗り要求の無い先読みは止め、
    /// 応答キャッシュは捨てる。相乗り中の取得は要求側の
    /// 完了処理を壊さないよう止めないが、世代を進めるため
    /// 完了してもキャッシュ格納・次段先読みはしない
    static func cancelPrefetches() {
        queue.async {
            Self.prefetchGeneration += 1
            Self.responseCache = [:]
            Self.servePayloadCache = [:]
            for (id, prefetch) in Self.prefetches
            where prefetch.waiters.isEmpty {
                prefetch.task.cancel()
                Self.prefetches[id] = nil
                Self.prefetchByKey[prefetch.cacheKey] = nil
            }
        }
    }
    /// 先読みの上限。variant最大8＋音声最大2を想定し、進行中は
    /// 10本まで。完了分も件数・合計サイズで頭打ちにし、期限切れは
    /// 次の先読み開始・格納時に掃除する（未使用分を無制限に
    /// 抱えないため）
    private static let maxPrefetchTasks = 10
    private static let maxCachedPrefetches = 16
    private static let maxCachedPrefetchBytes = 4_000_000
    private static let maxInFlightPrefetchBytes = 8_000_000

    /// 期限切れを捨て、件数・合計サイズの上限を超えた分は
    /// 古い順に捨てる（Self.queue上でのみ呼ぶ）
    private static func pruneResponseCache() {
        let now = Date()
        responseCache = responseCache.filter {
            now.timeIntervalSince($0.value.storedAt) < $0.value.ttl
        }
        var totalBytes = responseCache.values.reduce(0) {
            $0 + $1.data.count
        }
        guard responseCache.count > maxCachedPrefetches
                || totalBytes > maxCachedPrefetchBytes else { return }
        for (key, cached) in responseCache.sorted(
            by: { $0.value.storedAt < $1.value.storedAt }) {
            guard responseCache.count > maxCachedPrefetches
                    || totalBytes > maxCachedPrefetchBytes
            else { break }
            responseCache[key] = nil
            totalBytes -= cached.data.count
        }
    }
    /// プロキシ取得用セッションは全候補・全動画で1つを共有する。
    /// 以前は候補ごとに新規セッションを作っており、接続プールが
    /// 毎回空でmanifest/googlevideoへのDNS+TLSからやり直しに
    /// なっていた（初回再生が特に引っかかる要因と推定）。
    /// デリゲートが要るため通常取得用（AppNetwork.session）と
    /// セッション自体は分けるが、設定は同じCookie自動処理
    /// なし（AppNetwork.configuration）で、事前接続も
    /// それぞれのプールへ効かせる
    private static let sessionDelegate = StreamProxyLoader()
    private static let session: URLSession = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        queue.underlyingQueue = StreamProxyLoader.queue
        // マニフェスト→variant→セグメントを並行に取れるよう接続数を確保
        return AppNetwork.makeSession(
            delegate: StreamProxyLoader.sessionDelegate,
            delegateQueue: queue,
            timeoutIntervalForRequest: 20,
            httpMaximumConnectionsPerHost: 6)
    }()

    /// 起動時にmanifestホストへ事前接続しておく（DNS+TLSを先に済ませ、
    /// 初回タップ時のマニフェスト取得を往復1回分だけにする）。
    /// 応答自体は使わない。
    private static var lastPreconnectAt = Date.distantPast
    static func preconnect(manifestOnly: Bool = false) {
        // オフラインモード中は事前接続もしない
        guard !Settings.offlineModeEnabled else { return }
        // タップのたびにHEADを飛ばすと解決・初回セグメントと
        // 接続を取り合う。接続が温かい間（60秒）は見送る
        guard Date().timeIntervalSince(lastPreconnectAt) > 60 else { return }
        lastPreconnectAt = Date()
        if let url = URL(string: "https://manifest.googlevideo.com/") {
            var request = AppNetwork.request(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            session.dataTask(with: request).resume()
        }
        if manifestOnly { return }
        // playerリクエスト先（www.youtube.com）も事前接続する。
        // AppNetwork.sessionの接続プールにDNS+TLS済み接続を残し、
        // 初回タップ時の解決を往復1回分だけにする
        if let url = URL(string: "https://www.youtube.com/") {
            var request = AppNetwork.request(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            AppNetwork.session.dataTask(with: request).resume()
        }
    }

    static func proxied(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = scheme
        return components?.url ?? url
    }

    private static func original(_ url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "https"
        return components?.url
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let originalURL = Self.original(requestURL) else { return false }
        let url = originalURL
        let cacheKey = originalURL.absoluteString
        // このローダーはHLSプレイリスト専用（VP9絞り込み・
        // HDR variant除外のマスター書き換えが要る候補だけが
        // 経由する）。プレイリスト以外（セグメント等）は
        // カスタムスキームのままデータを渡さず、httpsへ
        // リダイレクトして答える。セグメントはリダイレクトで
        // ないとAVPlayerが-12881「custom url not redirect」で
        // 失敗する（#229〜#230で実機発生）。UAはリダイレクト
        // 要求に載せる。
        // プレイリスト判定は拡張子だけ。セグメントURLにも
        // /api/manifest/.../sq/... や
        // .../playlist/index.m3u8/sq/.../file/seg.ts の形で
        // "manifest" が含まれるため、path.contains("manifest")
        // で判定するとセグメントまでプレイリスト扱いになり
        // リダイレクトされず-12881になる（HDRオフ実機報告）
        if originalURL.pathExtension != "m3u8" {
            var redirect = AppNetwork.request(url: url)
            redirect.setValue(userAgent,
                              forHTTPHeaderField: AppNetwork.userAgentHeader)
            loadingRequest.redirect = redirect
            loadingRequest.finishLoading()
            return true
        }
        // 先読みキャッシュ命中（1回だけ使う）
        if let cached = Self.responseCache.removeValue(forKey: cacheKey),
           Date().timeIntervalSince(cached.storedAt) < cached.ttl,
           Self.canServe(cached.data, for: loadingRequest) {
            Self.serve(loadingRequest, data: cached.data,
                       mimeType: cached.mimeType,
                       hlsSelection: hlsSelection,
                       excludeHDRVariants: excludeHDRVariants)
            return true
        }
        // 先読みが進行中なら相乗る（重複取得しない）。
        // 先読みが失敗したら通常取得へ落とす
        if let taskID = Self.prefetchByKey[cacheKey],
           var prefetch = Self.prefetches[taskID] {
            // 停止前に始まった先読みへ新しい要求が相乗る
            // 場合（同じ動画の開き直し）は現世代として扱い、
            // 完了後の次段先読みも通常通り行う
            prefetch.generation = Self.prefetchGeneration
            prefetch.waiters.append(Waiter(
                loadingRequest: loadingRequest, url: url,
                cacheKey: cacheKey, userAgent: userAgent,
                loader: self))
            Self.prefetches[taskID] = prefetch
            return true
        }
        Self.startFetch(loadingRequest: loadingRequest, url: url,
                        cacheKey: cacheKey, userAgent: userAgent,
                        loader: self)
        return true
    }

    /// プレイリスト取得の開始。範囲指定せず全体を取る
    /// （Range付きで206の部分プレイリストが返ると、
    /// serve側が全体として扱って切り取り位置がずれ、
    /// 壊れたマスターを渡して-12881で失敗し得る。
    /// HTTP 206 manifestで-12881の実機報告）。
    /// 要求範囲への切り取りはserve側で行う
    private static func startFetch(
        loadingRequest: AVAssetResourceLoadingRequest, url: URL,
        cacheKey: String, userAgent: String,
        loader: StreamProxyLoader?) {
        var request = AppNetwork.request(url: url)
        // サムネイル等の通常取得より優先させる
        request.networkServiceType = .responsiveAV
        request.setValue(userAgent, forHTTPHeaderField: AppNetwork.userAgentHeader)
        let task = session.dataTask(with: request)
        pending[task.taskIdentifier] = Pending(
            loadingRequest: loadingRequest, task: task,
            url: url, cacheKey: cacheKey,
            userAgent: userAgent, loader: loader,
            generation: prefetchGeneration)
        task.resume()
    }

    /// キャッシュ済み全体データで要求範囲を満たせるか
    private static func canServe(
        _ data: Data,
        for loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let dataRequest = loadingRequest.dataRequest else { return true }
        return dataRequest.requestedOffset < Int64(data.count)
    }

    /// キャッシュ／先読み結果をAVPlayerへ渡す。
    /// hlsSelection指定時はHLSマスターを条件に合う
    /// variantだけに絞り込み、合うvariantが無ければ
    /// 取得失敗にする（通常マスターをそのまま渡すと
    /// 従来経路と同じになり、絞り込みを試したことに
    /// ならないため）。
    /// excludeHDRVariants時はHDR variantだけを外す。
    /// SDR variantが無いマスターでは再生自体を止めないよう
    /// 元のマスターをそのまま渡す（その場合だけHDR再生に
    /// なり得る）
    private static func serve(
        _ loadingRequest: AVAssetResourceLoadingRequest, data: Data,
        mimeType: String?,
        hlsSelection: HLSVariantSelection? = nil,
        excludeHDRVariants: Bool = false) {
        let selectionKey: String
        switch hlsSelection {
        case .vp9(let hdr, let maxHeight):
            selectionKey = "vp9:\(hdr):\(maxHeight ?? -1)"
        case nil:
            selectionKey = "none"
        }
        let cacheKey = ServeCacheKey(
            data: data, selection: selectionKey,
            excludeHDR: excludeHDRVariants)
        var payload: Data
        if let cached = servePayloadCache[cacheKey] {
            payload = cached
        } else {
            guard let computed = rewrittenPayload(
                data, hlsSelection: hlsSelection,
                excludeHDRVariants: excludeHDRVariants)
            else {
                loadingRequest.finishLoading(
                    with: NSError(
                        domain: "YTLiteStream", code: -2,
                        userInfo: [NSLocalizedDescriptionKey:
                                    "No matching variant"]))
                return
            }
            payload = computed
            // 上限を超えたら古い分ごと捨てる（単純化。
            // マスター＋variant数件分あれば十分）
            if servePayloadCache.count >= 8 {
                servePayloadCache = [:]
            }
            servePayloadCache[cacheKey] = payload
        }
        if let info = loadingRequest.contentInformationRequest {
            if let mimeType,
               let uti = UTType(mimeType: mimeType)?.identifier {
                info.contentType = uti
            } else {
                // MIMEが取れない／変換できないプレイリストでも
                // HLSとして認識させる（種別不明のまま渡すと
                // -12881で失敗し得る）
                info.contentType = "public.m3u-playlist"
            }
            info.isByteRangeAccessSupported = true
            info.contentLength = Int64(payload.count)
        }
        if let dataRequest = loadingRequest.dataRequest {
            let offset = Int(dataRequest.requestedOffset)
            if offset < payload.count {
                // 要求長を尊重する。全文を渡すとAVPlayer側の
                // 範囲管理と食い違い、余分な保持・再要求の
                // 元になる（終端まで要求の時だけ全文）
                let end = dataRequest
                    .requestsAllDataToEndOfResource
                    ? payload.count
                    : min(payload.count,
                          offset + dataRequest.requestedLength)
                if end > offset {
                    dataRequest.respond(
                        with: payload.subdata(in: offset..<end))
                }
            }
        }
        loadingRequest.finishLoading()
    }

    /// プレイリスト本文の絞り込み＋URL書き換え。
    /// 合うvariantが無い場合はnil（serve側で失敗にする）
    private static func rewrittenPayload(
        _ data: Data,
        hlsSelection: HLSVariantSelection?,
        excludeHDRVariants: Bool) -> Data? {
        var payload = data
        if let text = String(data: data, encoding: .utf8) {
            var playlistText = text
            if text.contains("#EXT-X-STREAM-INF") {
                if let hlsSelection {
                    guard let filtered = filteredSelectionMaster(
                        text, selection: hlsSelection),
                          !filtered.isEmpty
                    else { return nil }
                    playlistText = filtered
                } else if excludeHDRVariants,
                          let filtered = filteredSDRMaster(text),
                          !filtered.isEmpty {
                    playlistText = filtered
                }
            }
            // HLS プレイリスト内の URL もプロキシ経由に書き換える。
            // manifest／rr* 以外のgooglevideoホスト
            // （redirector等）が残ると、UA無しの直接取得に
            // なって403等で落ち得るため、googlevideo配下は
            // 全て書き換える
            // 書き換えるのはプレイリストURLだけ。セグメント
            // URL（.../index.m3u8/sq/.../file/seg.ts等）まで
            // カスタムスキームにすると、AVPlayerが
            // 「custom url not redirect」-12881で失敗する。
            // セグメントはhttpsのまま直接取らせる
            let rewritten = playlistText
                .components(separatedBy: "\n")
                .map { line -> String in
                    guard line.contains(".m3u8"),
                          !line.contains("/sq/"),
                          !line.contains("seg.")
                    else { return line }
                    return line.replacingOccurrences(
                        of: "https://([A-Za-z0-9.-]+\\.googlevideo\\.com)",
                        with: "\(scheme)://$1",
                        options: .regularExpression)
                }
                .joined(separator: "\n")
            if let rewrittenData = rewritten.data(using: .utf8) {
                payload = rewrittenData
            }
        }
        return payload
    }

    /// HLSマスターの属性列を解析する。CODECS="vp09...,mp4a..."
    /// のように引用符内にカンマを含むため、引用符の外の
    /// カンマだけで区切る
    private static func playlistAttributes(
        _ text: Substring) -> [String: String] {
        var attributes: [String: String] = [:]
        var current = ""
        var inQuotes = false
        var parts: [String] = []
        for character in text {
            if character == "\"" {
                inQuotes.toggle()
                current.append(character)
            } else if character == ",", !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { parts.append(current) }
        for part in parts {
            guard let equal = part.firstIndex(of: "=") else { continue }
            let key = part[..<equal]
                .trimmingCharacters(in: .whitespaces)
            var value = part[part.index(after: equal)...]
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""),
               value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            attributes[key] = value
        }
        return attributes
    }

    /// HLSマスターから条件に合うvariantだけを残す。
    /// VP9はHDR/SDR指定も合わせて残す
    /// （HDRオフ時のHDR variant除外とも競合しない）。
    /// 上限高さ以下のvariantがあれば上限超は外す
    /// （自動HDRで4320pを掴まないため）。上限以下が
    /// 1つも無ければ、最も低いvariantでも再生できるよう
    /// 全て残す。合うvariantが無ければnil
    private static func filteredSelectionMaster(
        _ text: String, selection: HLSVariantSelection) -> String? {
        filteredMaster(text, maxHeight: selection.maxHeight) {
            codecs, isHDR in
            switch selection {
            case .vp9(let hdr, _):
                return codecs.contains("vp09") && isHDR == hdr
            }
        }
    }

    /// HDRオフ用。コーデックを問わずHDR variantだけを
    /// 外し、SDR variant（H.264・VP9 SDR等）を全て残す。
    /// SDR variantが1つも無ければnil
    private static func filteredSDRMaster(
        _ text: String) -> String? {
        filteredMaster(text, maxHeight: nil) { _, isHDR in
            !isHDR
        }
    }

    /// HLSマスターからkeepに合うvariantだけを残す。
    /// 音声等のレンディション（EXT-X-MEDIA）は、残した
    /// variantが参照するグループだけ残す。
    /// 合うvariantが無ければnil
    private static func filteredMaster(
        _ text: String, maxHeight: Int?,
        keep: (String, Bool) -> Bool) -> String? {
        var otherLines: [String] = []
        var mediaLines: [(line: String, groupID: String?)] = []
        var variants: [(tag: String, uri: String,
                        height: Int?, groups: Set<String>)] = []
        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            index += 1
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                // URIは次の非空行
                var uri: String? = nil
                while index < lines.count {
                    let next = lines[index]
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    index += 1
                    if !next.isEmpty {
                        uri = next
                        break
                    }
                }
                guard let uri, !uri.hasPrefix("#") else { continue }
                let attributes = playlistAttributes(
                    line.dropFirst("#EXT-X-STREAM-INF:".count))
                let codecs = (attributes["CODECS"] ?? "")
                    .lowercased()
                // HDR判定はVIDEO-RANGEを優先し、無い場合は
                // VP9プロファイル2/3（10/12bit）をHDRとみなす
                let range = (attributes["VIDEO-RANGE"] ?? "")
                    .uppercased()
                let isHDR: Bool
                if range == "PQ" || range == "HLG" {
                    isHDR = true
                } else if !range.isEmpty {
                    isHDR = false
                } else {
                    isHDR = codecs.contains("vp09.02")
                        || codecs.contains("vp09.03")
                }
                guard keep(codecs, isHDR) else { continue }
                var height: Int? = nil
                if let resolution = attributes["RESOLUTION"],
                   let last = resolution.split(separator: "x").last {
                    height = Int(last)
                }
                var groups = Set<String>()
                for key in ["AUDIO", "SUBTITLES",
                            "CLOSED-CAPTIONS"] {
                    if let group = attributes[key],
                       group != "NONE" {
                        groups.insert(group)
                    }
                }
                variants.append((line, uri, height, groups))
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let attributes = playlistAttributes(
                    line.dropFirst("#EXT-X-MEDIA:".count))
                mediaLines.append((line, attributes["GROUP-ID"]))
            } else if line.hasPrefix("#") {
                // マスターにENDLISTは無い想定だが、残すと
                // ライブ再取得が止まり得るため外す
                if !line.hasPrefix("#EXT-X-ENDLIST") {
                    otherLines.append(line)
                }
            }
            // タグ無しのURI行は、落としたvariantのものとして捨てる
        }
        guard !variants.isEmpty else { return nil }
        if let maxHeight,
           variants.contains(where: {
               ($0.height ?? Int.max) <= maxHeight
           }) {
            variants = variants.filter {
                ($0.height ?? Int.max) <= maxHeight
            }
        }
        let referencedGroups = variants.reduce(
            into: Set<String>()) { $0.formUnion($1.groups) }
        var output = otherLines
        for media in mediaLines
        where media.groupID.map(referencedGroups.contains)
            ?? false {
            output.append(media.line)
        }
        for variant in variants {
            output.append(variant.tag)
            output.append(variant.uri)
        }
        return output.joined(separator: "\n") + "\n"
    }

    // MARK: 先読みの開始とプレイリスト解析（Self.queue上でのみ呼ぶ）

    private static func startPrefetch(url: URL, userAgent: String,
                                      generation: Int) {
        let cacheKey = url.absoluteString
        pruneResponseCache()
        guard responseCache[cacheKey] == nil,
              prefetchByKey[cacheKey] == nil,
              prefetches.count < maxPrefetchTasks else { return }
        var request = AppNetwork.request(url: url)
        request.networkServiceType = .responsiveAV
        request.setValue(userAgent, forHTTPHeaderField: AppNetwork.userAgentHeader)
        let task = session.dataTask(with: request)
        prefetches[task.taskIdentifier] = Prefetch(
            cacheKey: cacheKey, url: url,
            userAgent: userAgent, task: task,
            generation: generation)
        prefetchByKey[cacheKey] = task.taskIdentifier
        task.resume()
    }

    /// マスター取得完了時: variantプレイリストを並行先読みする。
    /// 初期ビットレート上限（1.5Mbps）内で最も高いvariantと
    /// 音声レンディションを先に開始する
    private static func prefetchVariants(
        masterText: String, baseURL: URL,
        userAgent: String,
        hlsSelection: HLSVariantSelection? = nil,
        generation: Int) {
        var variants: [(url: URL, bandwidth: Int, height: Int?)] = []
        var audioURLs: [URL] = []
        var pendingBandwidth: Int? = nil
        var pendingHeight: Int? = nil
        for rawLine in masterText.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attributes = playlistAttributes(
                    line.dropFirst("#EXT-X-STREAM-INF:".count))
                pendingBandwidth = attributes["BANDWIDTH"]
                    .flatMap { Int($0) }
                pendingHeight = attributes["RESOLUTION"]?
                    .split(separator: "x").last
                    .flatMap { Int($0) }
            } else if line.hasPrefix("#EXT-X-MEDIA:"),
                      line.contains("TYPE=AUDIO"),
                      let uri = attributeURI(line),
                      let url = URL(string: uri, relativeTo: baseURL) {
                audioURLs.append(url.absoluteURL)
            } else if !line.isEmpty, !line.hasPrefix("#"),
                      let bandwidth = pendingBandwidth,
                      let url = URL(string: line, relativeTo: baseURL) {
                variants.append((url.absoluteURL, bandwidth,
                                 pendingHeight))
                pendingBandwidth = nil
                pendingHeight = nil
            }
        }
        guard !variants.isEmpty || !audioURLs.isEmpty else { return }
        let chosen: (url: URL, bandwidth: Int, height: Int?)?
        if let maxHeight = hlsSelection?.maxHeight {
            // 絞り込み経路は上限高さのvariantが選ばれる想定で、
            // そのプレイリストを先に先読みする
            let within = variants.filter {
                ($0.height ?? Int.max) <= maxHeight
            }
            chosen = within.max { $0.bandwidth < $1.bandwidth }
                ?? variants.min { $0.bandwidth < $1.bandwidth }
        } else {
            let underCap = variants.filter {
                $0.bandwidth <= 1_600_000
            }
            chosen = underCap.max { $0.bandwidth < $1.bandwidth }
                ?? variants.min { $0.bandwidth < $1.bandwidth }
        }
        // 接続枠（6本）を奪い合わないよう、選ばれそうなvariantと
        // 先頭の音声を先に開始する。本数もvariant最大8・音声最大2
        // に絞る（全variant分を取っても大半は未使用で終わるため）
        let ordered = variants.sorted {
            ($0.url == chosen?.url ? 0 : 1) < ($1.url == chosen?.url ? 0 : 1)
        }
        if let first = ordered.first {
            startPrefetch(url: first.url, userAgent: userAgent,
                          generation: generation)
        }
        if let firstAudio = audioURLs.first {
            startPrefetch(url: firstAudio, userAgent: userAgent,
                          generation: generation)
        }
        for variant in ordered.dropFirst().prefix(2) {
            startPrefetch(url: variant.url, userAgent: userAgent,
                          generation: generation)
        }
    }

    private static func attributeURI(_ line: String) -> String? {
        guard let start = line.range(of: "URI=\""),
              let end = line.range(of: "\"",
                                   range: start.upperBound..<line.endIndex)
        else { return nil }
        return String(line[start.upperBound..<end.lowerBound])
    }

    /// マスター取得完了後のvariant先読み（通常取得・先読み共通）。
    /// variantプレイリストでは次段は無い（セグメントは
    /// リダイレクト取得のため先読みしない）
    private static func chainPrefetch(
        playlistText: String, baseURL: URL,
        userAgent: String, keepingKey: String?,
        hlsSelection: HLSVariantSelection? = nil,
        excludeHDRVariants: Bool = false,
        generation: Int) {
        // stop()前の取得が遅れて完了した場合、閉じた動画の
        // 先読みを再開したり、新しい再生の先読みを
        // 掃除したりしない
        guard generation == prefetchGeneration,
              playlistText.contains("#EXT-X-STREAM-INF") else { return }
        // 別動画のマスターが来たら古い先読みは捨てる。
        // 進行中も、実際の要求が相乗りしていない分は止める
        // （相乗り中は再生に必要な取得なので止めない）
        responseCache = responseCache.filter { $0.key == keepingKey }
        for (id, prefetch) in prefetches
        where prefetch.cacheKey != keepingKey
                && prefetch.waiters.isEmpty {
            prefetch.task.cancel()
            // 完了通知を待つと上限枠を塞いで新しい先読みが
            // 始められないため、登録もここで外す（完了通知は
            // 登録なしで素通りする）
            prefetches[id] = nil
            prefetchByKey[prefetch.cacheKey] = nil
        }
        pruneResponseCache()
        // 絞り込み経路・HDRオフでは残したvariantだけ先読みする
        // （落としたvariantの取得で帯域を使わない。
        // 合うvariantが無ければ先読み自体しない）
        let masterText: String
        if let hlsSelection {
            guard let filtered = filteredSelectionMaster(
                playlistText, selection: hlsSelection)
            else { return }
            masterText = filtered
        } else if excludeHDRVariants,
                  let filtered = filteredSDRMaster(playlistText) {
            masterText = filtered
        } else {
            masterText = playlistText
        }
        prefetchVariants(masterText: masterText, baseURL: baseURL,
                         userAgent: userAgent,
                         hlsSelection: hlsSelection,
                         generation: generation)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        for (id, entry) in Self.pending
        where entry.loadingRequest === loadingRequest {
            Self.pending[id] = nil
            // 即座に止める（シークで旧位置の取得が残ると
            // シーク先セグメントと帯域を取り合う）
            entry.task.cancel()
        }
        for (id, var prefetch) in Self.prefetches
        where prefetch.waiters.contains(
            where: { $0.loadingRequest === loadingRequest }) {
            prefetch.waiters.removeAll {
                $0.loadingRequest === loadingRequest
            }
            Self.prefetches[id] = prefetch
        }
    }

    // MARK: URLSessionDataDelegate（プレイリスト蓄積方式）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if var prefetch = Self.prefetches[dataTask.taskIdentifier] {
            guard let http = response as? HTTPURLResponse,
                  http.statusCode < 400 else {
                // 失敗として完了処理で待機者を通常取得へ落とす
                prefetch.failed = true
                Self.prefetches[dataTask.taskIdentifier] = prefetch
                completionHandler(.cancel)
                return
            }
            prefetch.mimeType = http.mimeType
            Self.prefetches[dataTask.taskIdentifier] = prefetch
            completionHandler(.allow)
            return
        }
        guard var entry = Self.pending[dataTask.taskIdentifier],
              let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        entry.loader?.onStatus?("HTTP \(http.statusCode) \(entry.url.host ?? "")")
        if http.statusCode >= 400 {
            Self.pending[dataTask.taskIdentifier] = nil
            entry.loadingRequest.finishLoading(
                with: NSError(domain: "YTLiteStream", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
            completionHandler(.cancel)
            return
        }
        entry.playlistData = Data()
        entry.mimeType = http.mimeType
        if let info = entry.loadingRequest.contentInformationRequest {
            if let mime = http.mimeType,
               let uti = UTType(mimeType: mime)?.identifier {
                info.contentType = uti
            }
            info.isByteRangeAccessSupported = true
        }
        Self.pending[dataTask.taskIdentifier] = entry
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        if var prefetch = Self.prefetches[dataTask.taskIdentifier] {
            prefetch.data.append(data)
            // 想定より大きいものは先読みを諦める（メモリ保護）。
            // 待機者は完了処理で通常取得へ落ちる
            // 1件ずつは上限内でも、並行分を合わせると膨らむため
            // 合計でも頭打ちにする（超えた分はこの先読みを諦める）
            let inFlightBytes = Self.prefetches.values.reduce(0) {
                $0 + $1.data.count
            } + data.count
            if prefetch.data.count > 2_000_000
                || inFlightBytes > Self.maxInFlightPrefetchBytes {
                prefetch.failed = true
                prefetch.data = Data()
                Self.prefetches[dataTask.taskIdentifier] = prefetch
                dataTask.cancel()
                return
            }
            Self.prefetches[dataTask.taskIdentifier] = prefetch
            return
        }
        guard var entry = Self.pending[dataTask.taskIdentifier] else { return }
        entry.playlistData.append(data)
        if entry.playlistData.count > Self.maxPlaylistBytes {
            // 上限超えは蓄積を止めて取得失敗にする（完了通知は
            // 登録を外してあるため素通りする）
            Self.pending[dataTask.taskIdentifier] = nil
            dataTask.cancel()
            entry.loadingRequest.finishLoading(
                with: NSError(domain: "YTLiteStream", code: -3,
                              userInfo: [NSLocalizedDescriptionKey:
                                            "Playlist too large"]))
            return
        }
        Self.pending[dataTask.taskIdentifier] = entry
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let prefetch = Self.prefetches.removeValue(
            forKey: task.taskIdentifier) {
            Self.prefetchByKey[prefetch.cacheKey] = nil
            let isCurrentGeneration =
                prefetch.generation == Self.prefetchGeneration
            guard error == nil, !prefetch.failed,
                  !prefetch.data.isEmpty else {
                // 先読み失敗: 相乗りしていた要求は通常取得へ。
                // stop()前の要求は閉じた再生のものなので
                // 取り直さず、失敗として閉じる
                for waiter in prefetch.waiters {
                    if isCurrentGeneration {
                        Self.startFetch(
                            loadingRequest: waiter.loadingRequest,
                            url: waiter.url,
                            cacheKey: waiter.cacheKey,
                            userAgent: waiter.userAgent,
                            loader: waiter.loader)
                    } else {
                        waiter.loadingRequest.finishLoading(
                            with: error ?? NSError(
                                domain: "YTLiteStream", code: -4,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "Playback stopped"]))
                    }
                }
                return
            }
            let text = String(data: prefetch.data, encoding: .utf8)
            let isMaster = text?.contains("#EXT-X-STREAM-INF") ?? false
            let isVOD = text?.contains("#EXT-X-ENDLIST") ?? false
            // ライブのvariantはすぐ古くなるので短命、VODは
            // 先読み解決の再利用期限（10分）に合わせる
            let ttl: TimeInterval = isMaster ? 120
                : (!isVOD ? 15 : 600)
            if prefetch.waiters.isEmpty {
                // 合計上限より大きい1件は抱えない。格納後に
                // 期限切れ・古い分から掃除して上限内に収める。
                // stop()前の先読みは格納しない
                if isCurrentGeneration,
                   prefetch.data.count
                    <= Self.maxCachedPrefetchBytes {
                    Self.responseCache[prefetch.cacheKey] =
                        CachedResponse(
                            data: prefetch.data,
                            mimeType: prefetch.mimeType,
                            storedAt: Date(), ttl: ttl)
                    Self.pruneResponseCache()
                }
            } else {
                for waiter in prefetch.waiters {
                    if Self.canServe(prefetch.data,
                                     for: waiter.loadingRequest) {
                        Self.serve(waiter.loadingRequest,
                                   data: prefetch.data,
                                   mimeType: prefetch.mimeType,
                                   hlsSelection:
                                       waiter.loader?.hlsSelection,
                                   excludeHDRVariants:
                                       waiter.loader?
                                           .excludeHDRVariants
                                           ?? false)
                    } else if isCurrentGeneration {
                        Self.startFetch(
                            loadingRequest: waiter.loadingRequest,
                            url: waiter.url, cacheKey: waiter.cacheKey,
                            userAgent: waiter.userAgent,
                            loader: waiter.loader)
                    } else {
                        waiter.loadingRequest.finishLoading(
                            with: NSError(
                                domain: "YTLiteStream", code: -4,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "Playback stopped"]))
                    }
                }
            }
            if let text {
                Self.chainPrefetch(
                    playlistText: text, baseURL: prefetch.url,
                    userAgent: prefetch.userAgent,
                    keepingKey: prefetch.cacheKey,
                    hlsSelection: prefetch.waiters
                        .compactMap { $0.loader?.hlsSelection }.first,
                    excludeHDRVariants: prefetch.waiters
                        .contains {
                            $0.loader?.excludeHDRVariants == true
                        },
                    generation: prefetch.generation)
            }
            return
        }
        guard let entry = Self.pending.removeValue(forKey: task.taskIdentifier) else { return }
        if let error {
            entry.loader?.onStatus?(Lf("通信エラー %@", "\(error.localizedDescription)"))
            entry.loadingRequest.finishLoading(with: error)
            return
        }
        let playlist = entry.playlistData
        Self.serve(entry.loadingRequest, data: playlist,
                   mimeType: entry.mimeType,
                   hlsSelection: entry.loader?.hlsSelection,
                   excludeHDRVariants:
                       entry.loader?.excludeHDRVariants
                       ?? false)
        // マスターなら次段（variantプレイリスト）の先読みを始める
        if let text = String(data: playlist, encoding: .utf8) {
            Self.chainPrefetch(
                playlistText: text,
                baseURL: URL(string: entry.cacheKey) ?? entry.url,
                userAgent: entry.userAgent,
                keepingKey: nil,
                hlsSelection: entry.loader?.hlsSelection,
                excludeHDRVariants:
                    entry.loader?.excludeHDRVariants ?? false,
                generation: entry.generation)
        }
    }
}
