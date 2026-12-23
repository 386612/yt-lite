import SwiftUI
import Darwin
import Combine
import AVFoundation
import AVKit
import UIKit
import UniformTypeIdentifiers
import WebKit

/// 再生位置だけを持つ小さな購読単位。0.25秒ごとの位置更新で
/// プレーヤー全体（PlayerView/MiniPlayerView）が
/// 再描画されないよう、シークバー・時間表示・プログレスだけが
/// これを購読する
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    /// バッファ済み割合 0〜1（公式のグレーのバッファバー用）
    @Published var bufferedFraction: Double = 0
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

/// bot判定（LOGIN_REQUIRED）後に他の候補を試してよいかの確認。
/// 解決側（InnerTube）はここで待ち、RootViewのアラートで
/// 「試す／試さない」を選んでもらう。bot判定後は他候補も
/// ほぼ失敗し、試すほど判定が悪化し得るため、自動では進まない。
/// 複数の解決が重なったら1件ずつ順に出す。バックグラウンド
/// （PiP・バックグラウンド再生・ショートカット）では確認できない
/// ため試さない側に倒す。動画切替等で解決がキャンセルされたら
/// 待ちも解いて試さない
@MainActor
final class BotFallbackConfirmationCenter: ObservableObject {
    static let shared = BotFallbackConfirmationCenter()

    @Published private(set) var isPresented = false
    private struct Pending {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var current: Pending?
    private var queue: [Pending] = []

    private init() {}

    func request() async -> Bool {
        guard UIApplication.shared.applicationState != .background
        else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                queue.append(Pending(id: id,
                                     continuation: continuation))
                presentNextIfNeeded()
            }
        } onCancel: {
            Task { @MainActor in
                BotFallbackConfirmationCenter.shared.cancel(id: id)
            }
        }
    }

    /// アラートのボタンから呼ぶ。表示中でなければ何もしない
    /// （ボタン操作後の自動dismissで二重に呼ばれても安全）
    func resolve(approved: Bool) {
        guard let pending = current else { return }
        current = nil
        isPresented = false
        pending.continuation.resume(returning: approved)
        scheduleNext()
    }

    private func cancel(id: UUID) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index).continuation
                .resume(returning: false)
            return
        }
        guard current?.id == id, let pending = current else { return }
        current = nil
        isPresented = false
        pending.continuation.resume(returning: false)
        scheduleNext()
    }

    private func presentNextIfNeeded() {
        guard current == nil, !queue.isEmpty else { return }
        current = queue.removeFirst()
        isPresented = true
    }

    /// 次の確認はアラートのdismissが終わってから出す
    /// （同時に出し替えると表示されないことがあるため）
    private func scheduleNext() {
        guard !queue.isEmpty else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            self?.presentNextIfNeeded()
        }
    }
}

/// Diagnostics.liveSnapshot が Player.directBlockedRemainingSeconds
/// として参照するための別名
typealias Player = PlayerController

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
    private var hdrCandidates: [InnerTube.StreamCandidate] = []
    /// 1080p超のSDR候補（AV1+AAC合成）。従来HLSはH.264が
    /// 1080pまでしか無いため、2160p等を選んだ時はこの経路を
    /// 先に試し、失敗したらVP9 HLS、従来HLSの順に落とす
    private var sdrHighCandidates: [InnerTube.StreamCandidate] = []
    /// SDR高画質合成が失敗してHLSへ落ちた動画では、画質変更の
    /// たびに再試行しない（画質・HDRトグル操作で解除）
    private var sdrHighFailed = false
    /// 現在映像+音声合成（HDR/SDR高画質）で再生中ならその高さ
    private var compositionActiveHeight: Int? = nil
    /// HDR経路が失敗してSDRへ落ちた動画では、画質変更の
    /// たびにHDRを再試行しない（トグル操作で解除）
    private var hdrFailed = false
    /// VP9 HLS経路が失敗して従来HLSへ落ちた動画では、
    /// 同じ再生で再試行しない（画質・HDRトグル・
    /// 再読み込みで解除）
    private var vp9Failed = false
    /// avc1絞り込みHLS経路（コーデック優先=avc1優先）が
    /// 失敗して従来HLSへ落ちた動画では、同じ再生で
    /// 再試行しない（画質・HDRトグル・再読み込みで解除）
    private var avc1Failed = false
    /// HDR合成アイテム構築の世代（古い構築結果を捨てるため）
    private var hdrBuildGeneration = 0
    private var hdrBuildTask: Task<Void, Never>? = nil
    private var hdrBuildTimeoutTask: Task<Void, Never>? = nil
    /// 合成アイテム構築中か（統計で旧アイテムの実トラックと
    /// 新候補の経路を混ぜないため）
    private var isBuildingComposition = false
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
    /// HDR先読み制限用に再生位置をローダー側へ渡す箱。
    /// HDR経路は映像+音声のプログレッシブ取得で、
    /// preferredForwardBufferDurationを指定しても
    /// 140秒先まで一気に読む実機報告があったため、
    /// 取得側（StreamProxyLoader）で再生位置+30秒を
    /// 超えたらダウンロードを一時停止して制限する
    private var hdrPlayheadBox: StreamPlayheadBox? = nil
    static let hdrForwardBufferLimitSeconds: Double = 30
    @Published var selectedQualityHeight: Int? =
        Settings.defaultQualityHeight > 0 ? Settings.defaultQualityHeight : nil
    /// SponsorBlockのスキップ通知（表示用、数秒で消える）
    @Published var skipNotice: String? = nil
    /// SponsorBlock対象か（ショート側はOFFにする）
    var sponsorBlockEnabled = true
    private var sponsorSegments: [SponsorBlock.Segment] = []
    private var skipNoticeTask: Task<Void, Never>? = nil
    @Published var captionTracks: [InnerTube.CaptionTrackInfo] = []
    @Published var selectedCaptionID: String? = nil // nil=字幕OFF
    @Published var currentCaption: String? = nil
    @Published var chapters: [Chapter] = []
    @Published var ended = false
    @Published var premiereDate: Date? = nil
    @Published var isUpcoming = false
    private var captionCues: [InnerTube.CaptionCue] = []

    let player = AVPlayer()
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
    /// 合成経路（HDR／SDR高画質）の無進捗監視。アイテムが
    /// readyToPlayになっても再生位置が進まない形で止まる
    /// ことがあり（AV1 PQ HDRで統計にはトラックが出るのに
    /// 何も再生されない実機報告）、準備タイムアウトは
    /// ready前しか見ていないため、そのままだと次の候補へ
    /// 落ちずに止まり続ける。位置が進まない状態が続いたら
    /// 失敗として次の候補（もう一方の合成／HLS）へ落とす
    private var compositionStallTask: Task<Void, Never>? = nil
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var candidates: [InnerTube.StreamCandidate] = []
    private var attempts: [(candidate: InnerTube.StreamCandidate, proxied: Bool)] = []
    /// 直接取得が403等で弾かれたら、しばらく中継優先に戻す。
    /// 毎動画で直接取得の失敗待ちを繰り返さないため。
    /// メイン／ショートで共有するのでstatic（全てMainActor上）
    /// Diagnostics.liveSnapshot（nonisolated）から読むため
    /// nonisolated(unsafe)。書き込みは従来通りMainActor上
    /// だけ（候補失敗時・直接成功時）で行う
    nonisolated(unsafe) private static var directBlockedUntil =
        Date.distantPast
    private static var directBlocked: Bool {
        Date() < directBlockedUntil
    }
    /// 直接取得ブロックの残り秒（無ければ0）。診断表示用
    nonisolated static var directBlockedRemainingSeconds: Int {
        max(0, Int(directBlockedUntil.timeIntervalSinceNow
            .rounded(.up)))
    }
    /// 現在試している取得経路（再生開始診断の表示用）
    private var currentAttemptProxied = true
    /// 取得経路の切替で再生位置を失わないための復帰位置
    private var pendingResumeTime: Double = 0
    private var streamLoader: StreamProxyLoader?
    /// HDR合成時の音声側プロキシローダー保持用
    private var extraStreamLoaders: [StreamProxyLoader] = []
    /// 合成元（映像・音声）のAVURLAsset保持用。合成トラックは
    /// 元トラックへの参照しか持たず、元アセット側の参照が
    /// 切れるとカスタムスキームの取得（resourceLoader）が
    /// 再生時に呼ばれなくなり、統計上はAV1 PQ 2160p・
    /// バッファ100%なのに画面真っ暗・無音で時間だけ進む
    /// 形になる（実機報告）。アイテム生存中は保持する
    private var compositionSourceAssets: [AVURLAsset] = []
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
    /// 合成候補（HDR／SDR高画質）が失敗した時の理由と
    /// 取得状態。HLSへ落ちた後はlastLoaderStatusが
    /// HLS側のHTTP 200等で上書きされ、統計を見ても
    /// なぜ落ちたか分からなくなるため別に保持する
    private var compositionFailureStatus: String = ""
    /// VP9 HLS候補が失敗した時の理由と取得状態。
    /// 合成候補の失敗理由と分けて保持する（同じ変数に
    /// 入れると、AV1合成→VP9 HLSの順に落ちた時に
    /// AV1側の失敗理由がVP9側で上書きされ、統計を
    /// 見ても合成がなぜ落ちたか分からなくなるため）
    private var vp9FailureStatus: String = ""
    /// 次候補へ落ちた時の再生エラー診断（errorCommentを
    /// 短縮したもの。sanitizedErrorComment参照）。
    /// 合成・VP9以外の候補（通常HLS等）が失敗して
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
        } else if let height = candidate.hdrHeight {
            kind = "composition\(height)p"
        } else if candidate.isVP9HLS {
            kind = "vp9HLS"
        } else if candidate.isAVC1HLS {
            kind = "avc1HLS"
        } else if candidate.isFilteredHLS {
            kind = "filteredHLS"
        } else {
            kind = "hls/progressive"
        }
        var text = kind
            + "/" + (effectiveProxied(attempt) ? "中継" : "直接")
            + "/pot=" + (candidate.gvsPoToken != nil
                         ? "有" : "無")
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

    /// 試した候補列の要約（Music直接→中継でも止まった
    /// 最終状態の切り分け用）
    private func attemptsDiagText() -> String {
        attempts.map { attemptDiagText($0) }
            .joined(separator: " → ")
    }
    /// Music音声の候補失敗時にGVS発行し直しを試した
    /// loadGeneration（同じ再生で繰り返さない）
    private var gvsFreshRetriedGeneration = -1
    /// 再生開始の段階別計測（設定の再生開始診断用）
    private var loadStartedAt = Date()
    private var resolveFinishedAt: Date?
    private var readyAt: Date?
    private var resolveTiming = ""
    private var firstFrameRecorded = false
    /// 開始直後のビットレート上限を外すタスク（準備完了直後に
    /// 外すとvariant切替で初回セグメントを取り直し得るため遅らせる）
    private var uncapTask: Task<Void, Never>?
    @Published private(set) var currentVideoID: String?
    /// 現在の再生が音声のみか（Music再生）。同じ動画でも
    /// 通常再生と音声のみでは候補が違うため、切替時は
    /// 同じIDでも読み直す。先読みキャッシュも分ける
    @Published private(set) var currentAudioOnly = false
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
    /// 再読み込みで解決からやり直す時に引き継ぐ字幕選択。
    /// pending=trueの間だけ有効で、id=nilは字幕OFFの保持
    private var captionRestorePending = false
    private var captionRestoreID: String?
    /// 終端で頭に戻して再生し直す（ショート用）
    var loopEnabled = false
    /// 次の動画を読み込んで0秒で停止しておく待機用プレーヤー
    /// （ショート用）。スクロールでその動画になったら、
    /// 読み込み済みアセットから作り直してすぐ再生する。
    /// 待機中は再生しないので音は出ないが、念のためミュートする
    let standbyPlayer = AVPlayer()
    @Published private(set) var standbyVideoID: String?
    /// 待機アイテムがreadyToPlayで0秒目のフレームを表示できるか
    @Published private(set) var standbyReady = false
    private var standbyItem: AVPlayerItem?
    private var standbyLoader: StreamProxyLoader?
    private var standbyResolution: InnerTube.PlaybackResolution?
    private var standbyAttempts:
        [(candidate: InnerTube.StreamCandidate, proxied: Bool)] = []
    private var standbyStatusObservation: NSKeyValueObservation?
    private var standbyCreatedAt: Date? = nil
    private var standbyLoginScope: String? = nil
    /// 待機アイテム作成時のコーデック優先。設定を変えたら
    /// 古い絞り込みの待機アイテムを引き継がない
    private var standbyCodecPreference:
        Settings.CodecPreference? = nil
    private var standbyIsFresh: Bool {
        guard let standbyCreatedAt else { return false }
        return Date().timeIntervalSince(standbyCreatedAt) < 600
            && standbyLoginScope == Auth.loginScope
            && standbyCodecPreference == Settings.codecPreference
    }
    /// 準備完了／失敗の処理を済ませたアイテム（待機から引き継いだ
    /// アイテムは既にreadyで、KVOと手動処理が二重に走り得るため）
    private weak var readyHandledItem: AVPlayerItem?
    private weak var failedHandledItem: AVPlayerItem?
    /// 先読み済み再生解決結果（候補＋画質・字幕等のメタ情報）
    private var prefetched: [String: InnerTube.PlaybackResolution] = [:]
    /// 先読み・解決済み候補の取得時刻（再オープンの再利用期限判定）
    private var prefetchedAt: [String: Date] = [:]
    private var prefetching = Set<String>()
    private var prefetchTask: Task<Void, Never>? = nil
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
    /// ログイン状態も含め、Cookie候補で解決した結果を
    /// ログアウト後・アカウント切替後に再利用しない
    private static func prefetchKey(videoID: String,
                                    audioOnly: Bool) -> String {
        let base = audioOnly
            ? videoID + "#audio#\(Settings.musicAudioQualityKbps)"
            : videoID
        return base + "#" + Auth.loginScope
    }

    /// 次に再生する動画のストリーム候補を事前解決しておく。
    /// botフラグ対策で控えめに: 3秒待ってから（高速スワイプ時は
    /// 次の先読み/再生でキャンセル）、先読み同士は10秒以上空け、
    /// 直近にplayerリクエストを送っていたら見送る。
    /// standby=true（ショートの次の動画）なら、解決後に
    /// アイテムまで読み込んで0秒で停止しておく
    func prefetch(videoID: String, audioOnly: Bool = false,
                  standby: Bool = false) {
        let key = Self.prefetchKey(videoID: videoID,
                                   audioOnly: audioOnly)
        if standby, !audioOnly {
            if standbyVideoID == videoID, standbyIsFresh { return }
            // 前の待機はもう次ではないので捨てる
            clearStandby()
            // 解決済みならplayerリクエスト無しで待機アイテムを作れる
            if let cached = prefetched[key],
               let at = prefetchedAt[key],
               Date().timeIntervalSince(at) < 600 {
                createStandby(videoID: videoID, resolution: cached)
                return
            }
            // 期限切れの解決結果は捨てて取り直す
            prefetched[key] = nil
            prefetchedAt[key] = nil
        }
        // 先読み抑制OFF時は遅延・間隔ガードを外して即時先読みする
        let suppress = Settings.prefetchSuppressionEnabled
        guard prefetched[key] == nil,
              prefetching.isEmpty,
              InnerTube.cooldownRemainingMinutes == 0,
              currentVideoID != videoID,
              !suppress
                || Date().timeIntervalSince(lastPrefetchAt) > 10 else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            if suppress {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            guard let self, !Task.isCancelled,
                  self.currentVideoID != videoID,
                  InnerTube.cooldownRemainingMinutes == 0,
                  !suppress
                    || InnerTube.secondsSinceLastPlayerRequest > 5 else { return }
            self.lastPrefetchAt = Date()
            self.prefetching.insert(key)
            let resolution = await InnerTube.resolvePlayback(
                videoID: videoID, isPrefetch: true,
                audioOnly: audioOnly)
            self.prefetching.remove(key)
            guard !Task.isCancelled else { return }
            if !resolution.candidates.isEmpty {
                if self.prefetched.count > 4 {
                    self.prefetched.removeAll()
                    self.prefetchedAt.removeAll()
                }
                self.prefetched[key] = resolution
                self.prefetchedAt[key] = Date()
                // 先読み候補にpotが付いていない場合は裏で
                // 発行完了を待ち、先読み保持と待機側へ
                // 付け直す（再生開始時に付け直す待ちを
                // 減らす。待機アイテムのURL自体は固定）
                if Settings.poTokenEnabled,
                   let candidate = resolution.candidates.first,
                   candidate.gvsPoToken == nil {
                    let context = candidate.gvsPoTokenContext
                    Task { [weak self] in
                        guard let token = await InnerTube
                            .gvsPoToken(
                                context: context,
                                timeoutSeconds: 15),
                              let self,
                              var stored = self.prefetched[key],
                              stored.candidates.first?.url
                                == candidate.url
                        else { return }
                        for index in stored.candidates.indices
                        where stored.candidates[index]
                            .gvsPoToken == nil {
                            stored.candidates[index]
                                .gvsPoToken = token
                        }
                        for index in stored.hdrCandidates.indices
                        where stored.hdrCandidates[index]
                            .gvsPoToken == nil {
                            stored.hdrCandidates[index]
                                .gvsPoToken = token
                        }
                        for index in stored
                            .sdrHighCandidates.indices
                        where stored.sdrHighCandidates[index]
                            .gvsPoToken == nil {
                            stored.sdrHighCandidates[index]
                                .gvsPoToken = token
                        }
                        self.prefetched[key] = stored
                        if self.standbyVideoID == videoID {
                            self.standbyResolution = stored
                            for index in self.standbyAttempts
                                .indices
                            where self.standbyAttempts[index]
                                .candidate.gvsPoToken == nil {
                                self.standbyAttempts[index]
                                    .candidate.gvsPoToken = token
                            }
                            if self.standbyLoader?.gvsPoToken
                                == nil {
                                self.standbyLoader?.gvsPoToken =
                                    token
                            }
                        }
                    }
                }
                if standby, !audioOnly, !Task.isCancelled,
                   self.currentVideoID != videoID,
                   self.standbyVideoID == nil {
                    // ショートの次の動画はアイテムまで読み込んで
                    // 0秒で停止しておく（スクロール時にすぐ再生）
                    self.createStandby(videoID: videoID,
                                       resolution: resolution)
                } else if Self.directBlocked,
                   let candidate = resolution.candidates.first {
                    // 解決だけでなくマニフェスト→variant→初回セグメント
                    // まで温めておく（タップ時の往復を減らす）。
                    // ただし直接取得が使える間は中継キャッシュを使わない
                    // ので、温める通信が無駄になる。直接取得が弾かれて
                    // 中継優先の時だけ温める
                    StreamProxyLoader.warmUp(
                        url: candidate.url,
                        userAgent: candidate.userAgent,
                        gvsPoToken: candidate.gvsPoToken)
                }
            }
        }
    }
    /// 候補にGVS PO Tokenが付いていない場合、再生開始を
    /// 止めずに裏で発行完了を待ち、取れたら候補・試行列・
    /// ローダー・先読み保持へ付け直す。直接取得中の
    /// アイテムURL自体は固定のため付け替えられないが、
    /// 中継ローダーの続き取得と、失敗時の次試行・画質
    /// 切替・再読み込みでは新しいトークンが使われる。
    /// 従来は並行発行の結果を受け取らず、発行が終わっても
    /// 候補へ付かないままだった
    private func scheduleGvsTokenBackfill(
        videoID: String, generation: Int) {
        guard Settings.poTokenEnabled,
              let candidate = candidates.first
                ?? currentStreamCandidate,
              candidate.gvsPoToken == nil else { return }
        let context = candidate.gvsPoTokenContext
        let candidateURL = candidate.url
        Task { [weak self] in
            guard let token = await InnerTube.gvsPoToken(
                context: context, timeoutSeconds: 15)
            else { return }
            guard let self,
                  self.currentVideoID == videoID,
                  generation == self.loadGeneration else { return }
            for index in self.candidates.indices
            where self.candidates[index].gvsPoToken == nil {
                self.candidates[index].gvsPoToken = token
            }
            for index in self.hdrCandidates.indices
            where self.hdrCandidates[index].gvsPoToken == nil {
                self.hdrCandidates[index].gvsPoToken = token
            }
            for index in self.sdrHighCandidates.indices
            where self.sdrHighCandidates[index].gvsPoToken == nil {
                self.sdrHighCandidates[index].gvsPoToken = token
            }
            for index in self.attempts.indices
            where self.attempts[index].candidate.gvsPoToken == nil {
                self.attempts[index].candidate.gvsPoToken = token
            }
            if self.currentStreamCandidate?.gvsPoToken == nil {
                self.currentStreamCandidate?.gvsPoToken = token
            }
            if self.streamLoader?.gvsPoToken == nil {
                self.streamLoader?.gvsPoToken = token
            }
            for loader in self.extraStreamLoaders
            where loader.gvsPoToken == nil {
                loader.gvsPoToken = token
            }
            // 先読み保持側も揃え、再オープンで古い候補を
            // 使わないようにする
            for key in Array(self.prefetched.keys) {
                guard var resolution = self.prefetched[key],
                      resolution.candidates.contains(where: {
                          $0.url == candidateURL
                      }) else { continue }
                for index in resolution.candidates.indices
                where resolution.candidates[index]
                    .gvsPoToken == nil {
                    resolution.candidates[index].gvsPoToken = token
                }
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
                self.prefetched[key] = resolution
            }
        }
    }

    /// 解決済み候補から待機アイテムを作り、0秒で停止したまま
    /// 読み込ませる。失敗したら待機を捨てるだけで、スクロール時に
    /// 通常のloadが次の取得経路（中継等）で再生し直す
    private func createStandby(
        videoID: String,
        resolution: InnerTube.PlaybackResolution) {
        guard !resolution.candidates.isEmpty,
              currentVideoID != videoID else { return }
        clearStandby()
        // 試行順はloadと同じ（コーデック優先の絞り込みHLS・
        // 合成候補・直接／中継の受け皿まで含む）。画質は
        // 次動画のloadでデフォルトへ戻るため、待機も
        // デフォルト画質で組む。待機では先頭だけ試し、
        // 失敗時の切替は引き継ぎ後に行う
        let attempts = buildAttempts(context: AttemptContext(
            candidates: resolution.candidates,
            qualities: resolution.info?.qualities ?? [],
            hdrCandidates: resolution.hdrCandidates,
            sdrCandidates: resolution.sdrHighCandidates,
            selectedQualityHeight:
                Settings.defaultQualityHeight > 0
                ? Settings.defaultQualityHeight : nil,
            hdrEnabled: Settings.hdrPlayback,
            hdrAvailable: false,
            isNormalVideo: false, audioOnly: false,
            hdrFailed: false, vp9Failed: false,
            sdrFailed: false, avc1Failed: false))
        // 先頭がAV1合成（VP9 HW非対応端末でVP9／AV1優先等）
        // の場合は待機アイテムを作らない。合成は非同期構築が
        // 要り、映像のみURLをそのまま待機再生すると音声が
        // 無いため。スクロール時の通常loadで構築から始める
        guard let attempt = attempts.first,
              attempt.candidate.hdrHeight == nil else { return }
        let (item, loader) = makeItem(attempt: attempt, initial: true)
        standbyVideoID = videoID
        standbyReady = false
        standbyItem = item
        standbyLoader = loader
        standbyResolution = resolution
        standbyAttempts = attempts
        standbyCreatedAt = Date()
        standbyLoginScope = Auth.loginScope
        standbyCodecPreference = Settings.codecPreference
        standbyStatusObservation = item.observe(
            \.status, options: [.new]
        ) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, item === self.standbyItem else { return }
                switch item.status {
                case .readyToPlay:
                    // 停止したまま初回セグメントまで読み込ませる。
                    // prerollはHLSで例外になり得るため使わない
                    self.standbyReady = true
                case .failed:
                    if !attempt.proxied {
                        // 直接取得が弾かれた。次からは中継優先にする
                        Self.directBlockedUntil =
                            Date().addingTimeInterval(30 * 60)
                    }
                    self.clearStandby()
                default:
                    break
                }
            }
        }
        standbyPlayer.replaceCurrentItem(with: item)
        standbyPlayer.pause()
        // 既にreadyならKVOが来ない場合があるため手動でも拾う
        if item.status == .readyToPlay {
            standbyReady = true
        }
    }

    private func clearStandby() {
        standbyStatusObservation?.invalidate()
        standbyStatusObservation = nil
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil)
        standbyItem = nil
        standbyLoader = nil
        standbyResolution = nil
        standbyAttempts = []
        standbyVideoID = nil
        standbyReady = false
        standbyCreatedAt = nil
        standbyLoginScope = nil
        standbyCodecPreference = nil
    }

    /// 合成構築とそのタイムアウトを止める。構築側の取得が
    /// フォールバック再生と帯域を取り合わないようにする
    private func cancelCompositionBuild() {
        hdrBuildTask?.cancel()
        hdrBuildTask = nil
        hdrBuildTimeoutTask?.cancel()
        hdrBuildTimeoutTask = nil
        isBuildingComposition = false
        hdrBuildGeneration += 1
    }

    /// attempt指定だけでなく、VP9絞り込み・合成・HDR variant
    /// 除外で強制的にプロキシ経由になる場合も中継として扱う
    private func effectiveProxied(
        _ attempt: (candidate: InnerTube.StreamCandidate,
                    proxied: Bool)) -> Bool {
        attempt.proxied || attempt.candidate.isFilteredHLS
            || attempt.candidate.hdrHeight != nil
            || excludesHDRVariants(attempt.candidate)
    }

    /// HDRオフ時に従来HLSマスターからHDR variantを外す
    /// 必要があるか。補助デコーダ登録後は、AV1合成・
    /// VP9 HLS候補が失敗して従来HLSへ落ちてもAVPlayerが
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
            && candidate.hdrHeight == nil
            && !candidate.isFilteredHLS
            && (candidate.url.path.contains("manifest")
                || candidate.url.pathExtension == "m3u8")
            && (!hdrCandidates.isEmpty
                || qualities.contains { $0.isHDRSupported })
    }

    /// 候補URLから再生アイテムを作る（直接取得／中継の切替込み）。
    /// initial=true は開始直後の画質上限を掛ける（待機アイテム用。
    /// 本プレーヤーのplaybackStartedに引きずられないため）
    private func makeAsset(
        url: URL,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        forceProxy: Bool = false
    ) -> (AVURLAsset, StreamProxyLoader?) {
        let asset: AVURLAsset
        var loader: StreamProxyLoader?
        if attempt.proxied || forceProxy {
            // 直接取得が403等で弾かれた場合の受け皿。
            // URLSession 経由のプロキシローダーで取得する（APIと同じ経路・UA）。
            let proxyLoader = StreamProxyLoader()
            proxyLoader.userAgent = attempt.candidate.userAgent
            proxyLoader.gvsPoToken = attempt.candidate.gvsPoToken
            // VP9／avc1候補はマスターの絞り込みが要るため、
            // 選択条件をローダーへ渡す（通常候補ではnil）
            if let vp9HDR = attempt.candidate.vp9HLSHDR {
                proxyLoader.hlsSelection = .vp9(
                    hdr: vp9HDR,
                    maxHeight: attempt.candidate.vp9MaxHeight)
            } else if let avc1MaxHeight =
                        attempt.candidate.avc1HLSMaxHeight {
                proxyLoader.hlsSelection = .avc1(
                    maxHeight: avc1MaxHeight)
            }
            // HDRオフの従来HLSは、マスターからHDR variantを
            // 外してSDRだけをAVPlayerへ渡す
            proxyLoader.excludeHDRVariants =
                excludesHDRVariants(attempt.candidate)
            proxyLoader.isHLSProxy =
                attempt.candidate.hdrHeight == nil
                && (attempt.candidate.url.path.contains("manifest")
                    || attempt.candidate.url.pathExtension == "m3u8")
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
                        "User-Agent": attempt.candidate.userAgent,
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
                url: StreamProxyLoader.appendingPoToken(
                    url,
                    token: attempt.candidate.gvsPoToken),
                options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        "User-Agent": attempt.candidate.userAgent,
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
        initial: Bool = false
    ) -> (AVPlayerItem, StreamProxyLoader?) {
        // VP9／avc1候補は直接取得だとマスターを絞り込めず
        // AVPlayerが希望コーデックのvariantを選ばないため、
        // 必ずプロキシローダー経由にする。HDRオフで
        // HDR variantを外す場合も同じ理由でプロキシ経由に
        // する（直接取得だとマスターを書き換えられない）
        let (asset, loader) = makeAsset(
            url: attempt.candidate.url, attempt: attempt,
            forceProxy: attempt.candidate.isFilteredHLS
                || excludesHDRVariants(attempt.candidate))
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
        applyQuality(to: item, initial: initial,
                     candidate: attempt.candidate)
        return (item, loader)
    }

    /// HDR再生アイテム。AV1 HDR映像のみ形式とAAC音声のみ形式を
    /// AVMutableCompositionで合成する（再エンコード無し）。
    /// 固定画質でABRは無い。失敗したらnilを返し、呼び出し側が
    /// 次の候補（中継→SDRのHLS）へ落とす
    private func makeHDRItem(
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool)
    ) async -> (AVPlayerItem, [StreamProxyLoader],
                StreamPlayheadBox, [AVURLAsset])? {
        guard let audioURL = attempt.candidate.hdrAudioURL
        else { return nil }
        // 先読み制限は取得側で掛けるため、直接取得の試行でも
        // 映像・音声ともプロキシローダー経由にする
        // （取得先は同じgooglevideoで、URLSessionで取る形）
        let playheadBox = StreamPlayheadBox(
            initial: pendingResumeTime > 1 ? pendingResumeTime : 0,
            wantsToPlay: wantsToPlay)
        let (videoAsset, videoLoader) = makeAsset(
            url: attempt.candidate.url, attempt: attempt,
            forceProxy: true)
        let (audioAsset, audioLoader) = makeAsset(
            url: audioURL, attempt: attempt, forceProxy: true)
        // 全体長を最初の要求の前から渡す。取得の区切りを
        // 時間換算（約25秒分）で決めるためで、応答で
        // 覚えるのを待つと初回の音声取得が8MB区切り
        // （約490秒分）になって403で失敗する
        videoLoader?.knownTotalLength =
            attempt.candidate.hdrVideoContentLength
        audioLoader?.knownTotalLength =
            attempt.candidate.hdrAudioContentLength
        let loaders = [videoLoader, audioLoader].compactMap { $0 }
        for loader in loaders {
            loader.forwardBufferLimitSeconds =
                Self.hdrForwardBufferLimitSeconds
            loader.playheadBox = playheadBox
            if let expected = attempt.candidate.expectedDuration,
               expected > 0 {
                loader.mediaDurationSeconds = expected
            }
        }
        // 合成経路のgooglevideo取得はGVS PO Tokenが無いと
        // 先頭約60秒分しか取れず403になる（VM実測）。
        // 解決時点で付いていない場合はここで発行を待ち、
        // 間に合わなければ裏で発行を続けて、取得の続き
        // （restartFetch）から付けられるようにする。
        // 途中位置からの再生や索引取得は60秒より先を
        // 最初から読むため、待たずに始めると構築自体が
        // 403で失敗して1080pへ落ちる
        // GVSトークンは通常再生・Musicキャッシュと同じ
        // 共通経路で取る（識別子・文脈の揃え方は
        // InnerTube.gvsPoTokenに一本化）
        if attempt.candidate.gvsPoToken == nil,
           Settings.poTokenEnabled {
            if let token = await InnerTube.gvsPoToken(
                context: attempt.candidate.gvsPoTokenContext,
                timeoutSeconds: 6) {
                for loader in loaders {
                    loader.gvsPoToken = token
                }
                if currentStreamCandidate?.url
                    == attempt.candidate.url {
                    currentStreamCandidate?.gvsPoToken = token
                }
            } else {
                Task { [weak self] in
                    guard let token = await InnerTube.gvsPoToken(
                        context: attempt.candidate
                            .gvsPoTokenContext,
                        timeoutSeconds: 15)
                    else { return }
                    for loader in loaders {
                        loader.gvsPoToken = token
                    }
                    if self?.currentStreamCandidate?.url
                        == attempt.candidate.url {
                        self?.currentStreamCandidate?.gvsPoToken =
                            token
                    }
                }
            }
        }
        // 映像・音声のトラック取得は並行に走らせる。
        // 直列だと2160p等の合成構築だけで数秒かかり、
        // 準備タイムアウトでHLS（1080p止まり）へ落ち得る
        guard !Task.isCancelled else { return nil }
        async let videoTracks: [AVAssetTrack] = videoAsset
            .loadTracks(withMediaType: .video)
        async let audioTracks: [AVAssetTrack] = audioAsset
            .loadTracks(withMediaType: .audio)
        guard let videoTrack = (try? await videoTracks)?.first,
              let audioTrack = (try? await audioTracks)?.first,
              !Task.isCancelled
        else { return nil }
        // 断片化MP4は長さを約2倍に誤認することがあるため、
        // 形式側の実長（approxDurationMs）があればそれを優先する
        let expected = attempt.candidate.expectedDuration ?? 0
        async let videoDurationValue: CMTime = videoAsset
            .load(.duration)
        async let audioDurationValue: CMTime = audioAsset
            .load(.duration)
        let videoDuration = (try? await videoDurationValue) ?? .zero
        let audioDuration = (try? await audioDurationValue) ?? .zero
        guard !Task.isCancelled else { return nil }
        var seconds = expected
        if seconds > 0 {
            // 実長表記がトラック長を僅かに超えると合成が
            // 失敗するため、近い値のトラック長で頭打ちにする
            // （2倍誤認の値は対象外）
            for value in [videoDuration.seconds,
                          audioDuration.seconds]
            where value.isFinite && value > seconds * 0.9
                && value < seconds * 1.5 {
                seconds = min(seconds, value)
            }
        }
        if seconds <= 0 {
            let candidates = [videoDuration.seconds,
                              audioDuration.seconds]
                .filter { $0.isFinite && $0 > 0 }
            seconds = candidates.min() ?? 0
        }
        guard seconds > 0 else { return nil }
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        compVideo.preferredTransform =
            (try? await videoTrack.load(.preferredTransform)) ?? .identity
        let range = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: seconds,
                             preferredTimescale: 600))
        do {
            try compVideo.insertTimeRange(range, of: videoTrack,
                                          at: .zero)
            try compAudio.insertTimeRange(range, of: audioTrack,
                                          at: .zero)
        } catch {
            return nil
        }
        // 実長が候補側で取れなかった場合も、合成に使った
        // 長さで先読み制限のバイト→秒換算ができるようにする
        for loader in loaders where loader.mediaDurationSeconds == nil {
            loader.mediaDurationSeconds = seconds
        }
        let item = AVPlayerItem(asset: composition)
        if expected > 0 {
            item.forwardPlaybackEndTime = CMTime(
                seconds: expected + 0.5, preferredTimescale: 600)
        }
        // 固定ビットレートのためABR用の上限は付けない。
        // 先読みは公式並みの30秒までに制限する。この指定だけでは
        // プログレッシブ取得が止まらなかった（140秒先まで読んだ
        // 実機報告）ため、実制限はローダー側で取得を止めて掛け、
        // ここは同じ値に揃える。一時停止中も読み進めない
        item.preferredForwardBufferDuration =
            Self.hdrForwardBufferLimitSeconds
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        return (item, loaders, playheadBox, [videoAsset, audioAsset])
    }

    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?

    init() {
        // バッファが十分になるまで待たず、最初のフレームで再生開始する
        // （trueだと開始が数秒遅れる。止まったらstall通知で再開する）
        player.automaticallyWaitsToMinimizeStalling = false
        standbyPlayer.automaticallyWaitsToMinimizeStalling = false
        standbyPlayer.isMuted = true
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
                // HDR先読み制限へ現在位置を渡す（シーク中は
                // 目標位置。旧位置で判定するとシーク先の取得が
                // 制限に掛かって止まるため。切替直後の復帰待ち
                // 中も、新アイテムの0秒位置で上書きしない）
                self.hdrPlayheadBox?.value =
                    self.pendingSeekTarget
                    ?? (self.pendingResumeTime > 0
                        ? self.pendingResumeTime : now)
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
                self.refreshBuffering()
                // 安全網: 再生意図があるのにrateが落ちたまま
                // （開始直後のstallやシーク後のバッファ待ちで
                // 開始要求が失われた場合）、データが届いていれば再開する。
                // isPlaybackLikelyToKeepUp だけを条件にすると、シーク先が
                // 未バッファの時にfalseのまま止まり続けることがある
                // （10秒スキップでいちいち止まる不具合）。
                if self.wantsToPlay, !playing, !self.ended,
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
                if self.loopEnabled {
                    // ループ後は視聴位置記録の区間も頭へ戻す
                    self.lastWatchtimePosition = 0
                    self.player.seek(to: .zero)
                    self.play()
                } else {
                    self.reportWatchtime(isFinal: true)
                    self.ended = true
                    self.wantsToPlay = false
                    self.hdrPlayheadBox?.wantsToPlay = false
                    self.isPlaying = false
                    self.isBuffering = false
                }
            }
        }
        // バッファ待ち表示は再生状態の変化でも更新する。
        // 位置監視（0.25秒ごと）は再生位置が止まっている間
        // 呼ばれないことがあり、くるくるが残る／出ないままに
        // なるため、状態変化を直接拾う
        timeControlObservation = player.observe(
            \.timeControlStatus, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshBuffering()
            }
        }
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
    /// 差し替える（取れなければゲスト分で従来通り送る）。
    /// 取り直しは裏で行い、再生開始は止めない
    /// サーバー履歴の送信結果をDiag.historyへ記録する。
    /// tracking取得段階の記録（InnerTube側担当）を消さない
    /// よう、既存値へ「送信:」行を足す形で残す（古い送信行
    /// だけ差し替える）。HTTP状態はreportWatchHistory内で
    /// 完結しPlayer側では取得できないため、ここでは
    /// 認証付き／ゲストの別と送信条件を記録する
    private func recordHistorySendDiag(_ line: String) {
        let existing = Diag.value(Diag.history)
        guard existing != "未取得" else {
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
            + " paused=\(Settings.historyPaused)"
            + " login=\(Settings.isLoggedIn)"
            + " pos=" + String(format: "%.1f", position) + "s"
    }

    private func scheduleWatchHistoryReport(videoID: String) {
        // ローカルファイル再生は従来通りサーバー履歴に送らない
        guard !trackingReported, currentFileURL == nil else { return }
        trackingTask?.cancel()
        trackingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled,
                  self.currentVideoID == videoID,
                  !self.trackingReported,
                  self.currentTime >= 1 || self.isPlaying else { return }
            var effective = self.tracking
            if effective?.isAuthenticated != true,
               let fetched = await InnerTube.authenticatedTracking(
                   videoID: videoID) {
                effective = fetched
            }
            guard !Task.isCancelled,
                  self.currentVideoID == videoID,
                  !self.trackingReported else { return }
            guard let tracking = effective else {
                self.recordHistorySendDiag(
                    self.historySendLine(
                        kind: "開始記録・tracking無しで中止",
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
                || Settings.historyPaused
                || !Settings.isLoggedIn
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
        guard trackingReported, let tracking else { return }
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
        // 先読み制限の詰まり回避用に再生意図も渡す
        // （一時停止中は制限を緩めないため）
        hdrPlayheadBox?.wantsToPlay = wantsToPlay && !ended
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
              force: Bool = false) {
        if autoplay { activateAudioSessionEarly() }
        // 再読み込みの引き継ぎ値はこのloadで消費する。
        // 途中で別の動画へ切り替わっても次のloadへ残さない
        let resumeOverride = reloadResumeTime
        reloadResumeTime = nil
        let captionRestore: (pending: Bool, id: String?) =
            (captionRestorePending, captionRestoreID)
        captionRestorePending = false
        captionRestoreID = nil
        guard force || currentVideoID != videoID
                || currentAudioOnly != audioOnly else {
            if autoplay && player.rate == 0 { play() }
            return
        }
        loadTask?.cancel()
        loadTask = nil
        flushWatchHistory()
        // 画面が先に次の動画／曲へ変わるため、解決が終わるまで
        // 前のアイテムを残すと新画面で旧動画が流れ、位置監視が
        // 新動画の視聴として履歴まで送り得る。通常・Shorts・
        // Musicとも読み込み開始時点で止めて外す。待機アイテムは
        // 別プレーヤー側にあるため引継ぎ経路は壊れない
        cancelCompositionBuild()
        compositionStallTask?.cancel()
        compositionStallTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        statusObservation?.invalidate()
        statusObservation = nil
        isPlaying = false
        boosting = false
        boostWasPlaying = false
        currentVideoID = videoID
        currentAudioOnly = audioOnly
        currentStreamCandidate = nil
        currentFileURL = nil
        wantsToPlay = autoplay
        prefetchTask?.cancel()
        seekResumeTask?.cancel()
        seekResumeTask = nil
        pendingSeekTarget = nil
        isLoading = true
        isBuffering = false
        errorMessage = nil
        currentTime = 0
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
        qualities = []
        hdrCandidates = []
        sdrHighCandidates = []
        sdrHighFailed = false
        compositionActiveHeight = nil
        hdrAvailable = false
        hdrEnabled = Settings.hdrPlayback
        hdrActiveHeight = nil
        hdrFailed = false
        vp9Failed = false
        avc1Failed = false
        compositionFailureStatus = ""
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        allAttemptsFailed = false
        candidatesResolvedAt = nil
        extraStreamLoaders = []
        compositionSourceAssets = []
        hdrPlayheadBox = nil
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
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
        // 次の動画として読み込み済みなら、解決も読み込みも
        // やり直さず待機アイテムを引き継いでそのまま再生する
        if !audioOnly, standbyVideoID == videoID, standbyIsFresh,
           let item = standbyItem, let resolution = standbyResolution,
           let attempt = standbyAttempts.first {
            candidates = resolution.candidates
            hdrCandidates = resolution.hdrCandidates
            sdrHighCandidates = resolution.sdrHighCandidates
            attempts = standbyAttempts
            candidateIndex = 0
            pendingResumeTime = resumeOverride ?? 0
            resolveTiming = resolution.timing
            resolveFinishedAt = Date()
            if let info = resolution.info {
                qualities = info.qualities
                captionTracks = info.captionTracks
                premiereDate = info.premiereDate
                isUpcoming = info.isUpcoming
            }
            // VP9 HDR可否はqualitiesのHDR対応で判定するため、
            // qualitiesを入れた後に判定する
            hdrAvailable = hdrIsAvailable(audioOnly: audioOnly)
            tracking = resolution.tracking
            trackingCPN = InnerTube.makeCPN()
            candidatesResolvedAt = standbyCreatedAt
            currentAttemptProxied = effectiveProxied(attempt)
            currentStreamCandidate = attempt.candidate
            self.expectedDuration = attempt.candidate.audioOnlyFormat
                ? (attempt.candidate.expectedDuration
                   ?? pendingExpectedDuration) : 0
            streamLoader = standbyLoader
            // アイテムは1つのプレーヤーにしか付けられず、待機側
            // から外して本プレーヤーへ移すと例外で落ちる実機報告が
            // あったため、アイテム自体は移さない。読み込み済みの
            // アセットから新しいアイテムを作り直す（アセット側の
            // 取得済みデータは引き継がれる）
            let freshItem = AVPlayerItem(asset: item.asset)
            freshItem.preferredForwardBufferDuration = 3
            // 候補も渡す（VP9自動HDRの1080p上限を、開始画質
            // 制限OFFでも外さないため）
            applyQuality(to: freshItem, initial: true,
                         candidate: currentStreamCandidate)
            standbyStatusObservation?.invalidate()
            standbyStatusObservation = nil
            standbyPlayer.pause()
            standbyPlayer.replaceCurrentItem(with: nil)
            standbyItem = nil
            standbyLoader = nil
            standbyResolution = nil
            standbyAttempts = []
            standbyVideoID = nil
            standbyReady = false
            standbyCreatedAt = nil
            standbyLoginScope = nil
            standbyCodecPreference = nil
            duration = correctedDuration(item.duration.seconds)
            isLoading = freshItem.status != .readyToPlay
            attemptGeneration += 1
            attach(item: freshItem, attempt: attempt,
                   autoplay: autoplay, generation: generation)
            startSideTasks(resolution: resolution, videoID: videoID,
                           audioOnly: audioOnly,
                           captionRestore: captionRestore)
            scheduleGvsTokenBackfill(videoID: videoID,
                                     generation: generation)
            return
        }
        // 別の動画を開いたら待機はもう次ではないので捨てる
        if standbyVideoID != nil { clearStandby() }
        loadTask = Task { [weak self] in
            guard let self else { return }
            // 候補とメタ情報は同じ player 応答から取る（以前は2回取得していた）
            var resolution: InnerTube.PlaybackResolution
            var usedCachedResolution = false
            // 解決済み候補は10分間再利用する（同じ動画の再オープンで
            // playerリクエストからやり直さない。URL期限切れ回避のため
            // 長くは保持しない）
            let cacheKey = Self.prefetchKey(videoID: videoID,
                                            audioOnly: audioOnly)
            if let cached = prefetched[cacheKey],
               let at = prefetchedAt[cacheKey],
               Date().timeIntervalSince(at) < 600 {
                resolution = cached
                usedCachedResolution = true
            } else {
                // detachedにすると動画切替時のキャンセルが
                // 解決へ伝わらないため、loadTaskの子として
                // そのまま待つ（resolvePlaybackはnonisolatedで
                // 通信・解析はメインスレッドを塞がない）
                // ユーザーが再生を始めた解決。bot判定後に
                // 他候補へ進む前は確認を出す（先読みは出さず止める）
                resolution = await InnerTube.resolvePlayback(
                    videoID: videoID, audioOnly: audioOnly,
                    interactive: true)
            }
            guard !Task.isCancelled else { return }
            resolveTiming = resolution.timing
            resolveFinishedAt = Date()
            guard generation == loadGeneration, currentVideoID == videoID else { return }
            // Music音声の先読み済み候補にGVSトークンが付いて
            // いない場合は、アイテム作成前に発行完了を最大6秒
            // 待って付け直す。直接取得のURLは作成時に固定され、
            // トークン無しだと先頭約60秒分で無音になるため。
            // 新規解決分はresolvePlayback側で待ち済みなので、
            // ここでは再利用分だけ待つ（二重に待たない）
            if audioOnly, usedCachedResolution,
               Settings.poTokenEnabled,
               let candidate = resolution.candidates.first,
               candidate.gvsPoToken == nil,
               candidate.streamKind != .hls {
                if let token = await InnerTube.gvsPoToken(
                    context: candidate.gvsPoTokenContext,
                    timeoutSeconds: 15, waiting: true) {
                    guard !Task.isCancelled,
                          generation == loadGeneration,
                          currentVideoID == videoID else { return }
                    resolution.candidates[0].gvsPoToken = token
                }
                guard !Task.isCancelled,
                      generation == loadGeneration,
                      currentVideoID == videoID else { return }
            }
            // 次回の再オープン用に解決結果を保持する
            if !resolution.candidates.isEmpty {
                if prefetched.count > 4 {
                    prefetched.removeAll()
                    prefetchedAt.removeAll()
                }
                prefetched[cacheKey] = resolution
                prefetchedAt[cacheKey] = Date()
            }
            if let info = resolution.info {
                qualities = info.qualities
                captionTracks = info.captionTracks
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
                allAttemptsFailed = true
                compositionStallTask?.cancel()
                compositionStallTask = nil
                let error = resolution.error ?? InnerTube.ResolveError.noStream
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                return
            }
            candidates = urls
            candidatesResolvedAt = Date()
            hdrCandidates = resolution.hdrCandidates
            sdrHighCandidates = resolution.sdrHighCandidates
            hdrAvailable = hdrIsAvailable(audioOnly: audioOnly)
            pendingResumeTime = resumeOverride ?? 0
            // 候補ごとに直接取得を先に試し、403等で失敗したら
            // 同じ候補をプロキシ中継で取り直す。直接取得は
            // 中継の往復・書き換えが無い分だけ開始が早い想定で、
            // 弾かれる環境では失敗を覚えて30分中継優先に戻す
            // （下のstartCandidate参照）
            attempts = buildAttempts()
            // まず再生開始を走らせる。字幕取得・SponsorBlockの
            // タスク生成を先にやると、その分だけマニフェスト取得の
            // 開始が遅れる（字幕は通信も始まる）
            startCandidate(autoplay: autoplay, generation: generation)
            scheduleGvsTokenBackfill(videoID: videoID,
                                     generation: generation)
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
            Task { [weak self] in
                // 初回セグメント取得と帯域・接続を取り合わないよう
                // 再生が実際に始まってから取る（最大2秒待ち）。
                // 準備完了（isLoading解除）時点では初回セグメント
                // 取得の最中なので、そこで始めると競合する
                for _ in 0..<20 {
                    guard let self, self.currentVideoID == videoID else { return }
                    if self.playbackStarted
                        || self.errorMessage != nil { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                let segments = await SponsorBlock.segments(videoID: videoID)
                guard let self, self.currentVideoID == videoID else { return }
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
            compositionStallTask?.cancel()
            compositionStallTask = nil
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
        // 音声のみ形式だけ実長で補正する（HLS等は誤認しない）。
        // 候補側で実長が取れなければ曲情報側の値を使う
        // 合成候補のうちHDR（hdrLabelあり）だけHDR再生として
        // 表示する。SDR高画質合成はHDR表示にしない。
        // VP9 HLSのHDR variant経路もHDR再生として表示する
        // （高さは上限値で、実際のvariant高さは統計の
        // 解像度側に出る）
        hdrActiveHeight = attempt.candidate.hdrLabel != nil
            ? attempt.candidate.hdrHeight
            : (attempt.candidate.vp9HLSHDR == true
                ? attempt.candidate.vp9MaxHeight : nil)
        compositionActiveHeight = attempt.candidate.hdrHeight
        expectedDuration = attempt.candidate.audioOnlyFormat
            ? (attempt.candidate.expectedDuration
               ?? pendingExpectedDuration)
            : (attempt.candidate.hdrHeight != nil
               ? (attempt.candidate.expectedDuration ?? 0) : 0)
        if expectedDuration > 0 {
            // アイテム準備前から実長を表示する
            // （2倍の長さが一瞬でも出ないように）
            duration = expectedDuration
        }
        if attempt.candidate.hdrHeight != nil {
            compositionFailureStatus = ""
            // HDRは映像+音声の合成が非同期。構築中は前の
            // アイテムを止めておく（切替前の画が流れ続けない）
            player.pause()
            isLoading = true
            isBuildingComposition = true
            hdrBuildGeneration += 1
            let buildGeneration = hdrBuildGeneration
            let attemptIndex = candidateIndex
            let currentAttemptGeneration = attemptGeneration
            hdrBuildTask?.cancel()
            hdrBuildTask = Task { [weak self] in
                let built = await self?.makeHDRItem(attempt: attempt)
                guard let self, !Task.isCancelled,
                      buildGeneration == self.hdrBuildGeneration,
                      generation == self.loadGeneration,
                      currentAttemptGeneration == self.attemptGeneration,
                      attemptIndex == self.candidateIndex else { return }
                // 構築が終わったら下の構築タイムアウトを無効化する。
                // 以前はcurrentItemのstatusで判定していたが、
                // 切替中は旧アイテム（readyToPlay）が残っているため
                // タイムアウトが永遠に発火しなかった
                self.hdrBuildTimeoutTask?.cancel()
                self.hdrBuildTimeoutTask = nil
                self.hdrBuildTask = nil
                self.isBuildingComposition = false
                self.hdrBuildGeneration += 1
                if let (item, loaders, playheadBox, sourceAssets) = built {
                    self.streamLoader = loaders.first
                    self.extraStreamLoaders = Array(loaders.dropFirst())
                    self.compositionSourceAssets = sourceAssets
                    self.hdrPlayheadBox = playheadBox
                    self.attach(item: item, attempt: attempt,
                                autoplay: autoplay,
                                generation: generation)
                } else {
                    self.advanceAfterFailure(
                        attempt: attempt, autoplay: autoplay,
                        generation: generation, reason: "構築失敗")
                }
            }
            // 構築が詰まったら次の候補へ（中継→SDR）。
            // 2160p合成はトラック取得だけでも時間がかかるため
            // 12秒まで待つ（短いとHLSの1080pへ落ちてしまう）
            hdrBuildTimeoutTask?.cancel()
            hdrBuildTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard let self, !Task.isCancelled,
                      buildGeneration == self.hdrBuildGeneration,
                      generation == self.loadGeneration,
                      currentAttemptGeneration == self.attemptGeneration,
                      attemptIndex == self.candidateIndex
                else { return }
                // 構築取得自体も止めてからフォールバックする
                self.hdrBuildTask?.cancel()
                self.hdrBuildTask = nil
                self.hdrBuildTimeoutTask = nil
                self.isBuildingComposition = false
                self.hdrBuildGeneration += 1
                self.advanceAfterFailure(
                    attempt: attempt, autoplay: autoplay,
                    generation: generation,
                    reason: "構築タイムアウト")
            }
            return
        }
        if attempt.candidate.isVP9HLS {
            vp9FailureStatus = ""
        }
        extraStreamLoaders = []
        compositionSourceAssets = []
        hdrPlayheadBox = nil
        let (item, loader) = makeItem(attempt: attempt)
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
        cancelCompositionBuild()
        compositionStallTask?.cancel()
        compositionStallTask = nil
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
        if attempt.candidate.hdrHeight != nil {
            compositionFailureStatus =
                [failureReason, loaderStatus(for: attempt)]
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
        } else if attempt.candidate.isVP9HLS {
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
        // avc1絞り込みが失敗したら覚えて、従来HLSへ落とす
        // （avc1 variantが無い動画で同じ再生中に繰り返さない）
        if attempt.candidate.isAVC1HLS,
           !attempts.dropFirst(candidateIndex + 1).contains(
               where: { $0.candidate.isAVC1HLS }) {
            avc1Failed = true
        }
        // 合成候補は直接／中継とも常にプロキシローダー経由
        // （先読み制限のため）なので、その失敗を「直接取得が
        // 弾かれた」と覚えてHLSまで中継優先にしない。
        // VP9 HLSとHDRオフの従来HLSも、attempt上は直接でも
        // マスター絞り込みのため実際はプロキシ経由で再生する。
        // その失敗まで直接取得不可として覚えると、以後の全動画が
        // プロキシ経由だけになり、プロキシ側の失敗
        // （-12881 custom url not redirect等）が全動画に
        // 広がってしまう（#230実機報告）
        if !attempt.proxied, attempt.candidate.hdrHeight == nil,
           !attempt.candidate.isFilteredHLS,
           !excludesHDRVariants(attempt.candidate) {
            Self.directBlockedUntil =
                Date().addingTimeInterval(30 * 60)
        }
        // 合成候補が全滅したら落ちたものとして覚える
        // （HDRとSDR高画質で別々に覚える。もう一方の合成候補が
        // 残っていても、失敗した側は失敗として記録する。
        // 統計の「（失敗）」と画質行のビットレート表示が
        // 実際に再生中の経路と食い違わないようにするため）
        if attempt.candidate.hdrHeight != nil,
           !attempts.dropFirst(candidateIndex + 1).contains(
               where: {
                   $0.candidate.hdrHeight != nil
                       && ($0.candidate.hdrLabel != nil)
                           == (attempt.candidate.hdrLabel != nil)
               }) {
            if attempt.candidate.hdrLabel != nil {
                hdrFailed = true
            } else {
                sdrHighFailed = true
            }
        }
        if currentTime > 1 {
            pendingResumeTime = currentTime
        }
        candidateIndex += 1
        if candidateIndex < attempts.count {
            // Music音声が同じ候補の直接→中継へ落ちる場合、
            // 同じpotのままでは約50秒で止まる失敗を繰り返す
            // 可能性がある。1回だけ発行し直して（pot無しなら
            // 発行完了を待って）から次試行へ進む
            let next = attempts[candidateIndex]
            if currentAudioOnly,
               next.candidate.audioOnlyFormat,
               next.candidate.url == attempt.candidate.url,
               Settings.poTokenEnabled,
               gvsFreshRetriedGeneration != generation {
                gvsFreshRetriedGeneration = generation
                let nextIndex = candidateIndex
                let context = next.candidate.gvsPoTokenContext
                let hadToken = next.candidate.gvsPoToken != nil
                Task { [weak self] in
                    let token = await InnerTube.gvsPoToken(
                        context: context, timeoutSeconds: 15,
                        waiting: !hadToken, fresh: hadToken)
                    guard let self,
                          generation == self.loadGeneration,
                          nextIndex == self.candidateIndex
                    else { return }
                    if let token {
                        for index in self.attempts.indices
                        where self.attempts[index].candidate.url
                            == next.candidate.url {
                            self.attempts[index].candidate
                                .gvsPoToken = token
                        }
                        for index in self.candidates.indices
                        where self.candidates[index].url
                            == next.candidate.url {
                            self.candidates[index]
                                .gvsPoToken = token
                        }
                    }
                    self.startCandidate(autoplay: autoplay,
                                        generation: generation)
                }
                return
            }
            startCandidate(autoplay: autoplay, generation: generation)
        } else {
            isLoading = false
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            if errorMessage == nil {
                errorMessage = L("再生できませんでした")
                    + L("（ストリーム取得は成功、再生開始に失敗）")
            }
        }
    }

    /// アイテムを本プレーヤーに付けて再生開始する。
    /// 待機アイテムの引き継ぎでも同じ経路を通す（既にreadyなら
    /// KVOが来ないため、その場で準備完了として扱う）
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
        } else if autoplay, wantsToPlay {
            play()
        }
        // 途中での候補切替（再生開始後）ならバッファ待ちを表示し、
        // 最初の読み込みなら表示しない（refreshBuffering側で判定）
        refreshBuffering()
        // 通常HLS・プログレッシブ・Music音声も、ready後に
        // 位置が進まないまま止まる形があるため全候補に
        // 無進捗監視を付ける（取得量での真っ暗判定は合成だけ。
        // 一時停止・シーク中は監視側で数えない。最後の候補は
        // 落とさず再開試行だけ続ける）
        startCompositionStallWatchdog(
            item: item, attempt: attempt,
            autoplay: autoplay, generation: generation)
        // 一定時間 readyToPlay にならなければ次の候補を試す。
        // 直接取得は失敗（403等）なら即failedになる想定だが、
        // 応答が返らない形で詰まると切替が遅れるため、
        // 中継より短めに切って中継へ回す。
        // ただし合成候補（HDR／2160p等のSDR高画質）は映像・
        // 音声両トラックの初回取得が揃うまでreadyにならず、
        // 先読み制限の詰まり回避（3秒）も挟むため、2.5〜4秒で
        // 切ると準備が間に合わずHLS（1080p止まり）へ落ちる
        // （2160pを選んでも1080pになる実機報告）。合成と
        // VP9 HLS（高variantの初回セグメントが大きい）は
        // 12秒まで待つ
        Task {
            try? await Task.sleep(
                nanoseconds: attempt.candidate.hdrHeight != nil
                    ? 12_000_000_000
                    : (attempt.candidate.isFilteredHLS
                        ? 6_000_000_000
                        : (attempt.proxied
                            ? 4_000_000_000 : 2_500_000_000)))
            guard generation == loadGeneration,
                  currentAttemptGeneration == attemptGeneration,
                  attemptIndex == candidateIndex,
                  item === player.currentItem,
                  item.status != .readyToPlay,
                  candidateIndex + 1 < attempts.count else { return }
            advanceAfterFailure(attempt: attempt, autoplay: autoplay,
                                generation: generation,
                                reason: "準備タイムアウト")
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
        isLoading = false
        readyAt = Date()
        if !effectiveProxied(attempt) {
            // 直接取得が通ったので中継優先の記憶を消す。
            // VP9絞り込み・合成・HDR variant除外の強制プロキシ
            // 成功は直接取得成功として覚えない
            Self.directBlockedUntil = .distantPast
        }
        Settings.playbackDebug = String(
            format: L("タップ→準備完了 %.2f秒（%@）/ 解決: %@"),
            Date().timeIntervalSince(loadStartedAt),
            effectiveProxied(attempt) ? L("中継") : L("直接"),
            resolveTiming)
        errorMessage = nil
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
            play()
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
            if self.selectedQualityHeight == nil {
                item.preferredPeakBitRate = 0
                // 絞り込みHLSの自動画質上限は外さない
                // （VP9自動HDRは上限無しだと4320pを掴み得る。
                // avc1／VP9 SDRも1080p以下に絞った意味が
                // 無くなる）
                if let cap = attempt.candidate.vp9MaxHeight
                    ?? attempt.candidate.avc1HLSMaxHeight,
                   attempt.candidate.isFilteredHLS {
                    item.preferredMaximumResolution = CGSize(
                        width: CGFloat(cap) * 16.0 / 9.0,
                        height: CGFloat(cap))
                } else {
                    item.preferredMaximumResolution = .zero
                }
            }
            // 合成経路（HDR/SDR高画質）は先読み制限（30秒）と
            // 揃え、ここで戻さない
            item.preferredForwardBufferDuration =
                self.compositionActiveHeight != nil
                ? Self.hdrForwardBufferLimitSeconds : 10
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
            if attempt.candidate.hdrHeight != nil {
                if attempt.candidate.hdrLabel != nil {
                    hdrFailed = true
                } else {
                    sdrHighFailed = true
                }
            }
            if attempt.candidate.isVP9HLS {
                vp9Failed = true
            }
            if attempt.candidate.isAVC1HLS {
                avc1Failed = true
            }
            isLoading = false
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            allAttemptsFailed = true
            compositionStallTask?.cancel()
            compositionStallTask = nil
            let nsError = item.error as NSError?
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
            let status = loaderStatus(for: attempt)
            errorMessage = L("再生エラー: ")
                + (item.error?.localizedDescription ?? L("不明"))
                + (nsError.map { " (\($0.domain) \($0.code))" } ?? "")
                + (status.isEmpty
                   ? "" : Lf(" / 取得: %@", "\(status)"))
                + (diagnostic.map {
                    Lf(" / 詳細: %@", "\($0)")
                } ?? "")
        }
    }

    /// 合成アイテムの無進捗監視。readyToPlay後も再生位置が
    /// 進まないまま10秒経ったら、この候補は再生できない
    /// ものとして次の候補へ落とす（先読み制限の詰まり・
    /// AV1デコード側の詰まり等、原因によらず止まり続けない
    /// ための受け皿）。一時停止中・シーク中・終端付近では
    /// 数えず、途中で再開を数回試みる。次の候補が無い
    /// 場合は落とさず、再開試行だけ続ける
    private func startCompositionStallWatchdog(
        item: AVPlayerItem,
        attempt: (candidate: InnerTube.StreamCandidate, proxied: Bool),
        autoplay: Bool, generation: Int) {
        compositionStallTask?.cancel()
        let attemptIndex = candidateIndex
        let currentAttemptGeneration = attemptGeneration
        // 真っ暗・無音検知の起点はアイテムを付けた時点。
        // 位置が進み始めてから起点を取ると、その時点で
        // 先読み分（30秒）を取り終えており、その後の
        // 10秒では先読み制限で取得がほぼ増えない正常な
        // 再生まで落としてしまう
        let loaderBytesBaseline =
            ([streamLoader].compactMap { $0 }
             + extraStreamLoaders)
            .reduce(Int64(0)) { $0 + $1.deliveredBytes }
        compositionStallTask = Task { [weak self] in
            var lastPosition: Double? = nil
            var lastAdvanceAt = Date()
            var lastRetryAt = Date.distantPast
            // 真っ暗・無音で時間だけ進む形の検知。位置が
            // 進み始めてから10秒経っても映像+音声の取得
            // 合計がほぼ増えていなければ、合成元データが
            // 流れていないものとして次の候補へ落とす。
            // 音声は約25秒分をまとめて取るため、映像・音声
            // どちらか一方で判定すると、音声取得が止まって
            // いるだけの正常な再生を落としてしまう
            // （HDRが数秒でavc1へ落ちる形）。判定は
            // 開始直後の1回だけ
            var advancingSince: Date? = nil
            var advancingStartPosition = 0.0
            var loaderBytesChecked = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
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
                    continue
                }
                // Shortsのループ等で位置が頭へ戻ったら数え直す
                // （戻った後の再生を無進捗と誤判定しない）
                if let last = lastPosition, position < last - 1 {
                    lastPosition = position
                    lastAdvanceAt = now
                    advancingSince = nil
                    continue
                }
                if let last = lastPosition,
                   position > last + 0.25 {
                    lastPosition = position
                    lastAdvanceAt = now
                    if !loaderBytesChecked {
                        if let since = advancingSince {
                            if now.timeIntervalSince(since) >= 10,
                               position - advancingStartPosition >= 5 {
                                loaderBytesChecked = true
                                let loaderBytes =
                                    ([self.streamLoader]
                                        .compactMap { $0 }
                                     + self.extraStreamLoaders)
                                    .reduce(Int64(0)) {
                                        $0 + $1.deliveredBytes
                                    }
                                // 取得量判定は合成経路だけ
                                // （VP9 HLSはキャッシュ渡し分が
                                // 数えられず誤判定し得る）
                                let starved =
                                    attempt.candidate.hdrHeight != nil
                                    && loaderBytes
                                        - loaderBytesBaseline < 131_072
                                if starved,
                                   attemptIndex + 1
                                       < self.attempts.count {
                                    self.advanceAfterFailure(
                                        attempt: attempt,
                                        autoplay: autoplay,
                                        generation: generation,
                                        reason: "取得停止")
                                    return
                                }
                            }
                        } else {
                            advancingSince = now
                            advancingStartPosition = position
                        }
                    }
                    continue
                }
                if lastPosition == nil {
                    lastPosition = position
                    lastAdvanceAt = now
                    continue
                }
                let frozen = now.timeIntervalSince(lastAdvanceAt)
                if frozen >= 10 {
                    if attemptIndex + 1 < self.attempts.count {
                        self.advanceAfterFailure(
                            attempt: attempt, autoplay: autoplay,
                            generation: generation, reason: "無進捗")
                        return
                    }
                    // 落ち先が無い場合は数え直して再開を試み続ける。
                    // Music直接→中継でも止まった最終状態は
                    // ここで記録する（10秒ごとの再記録になるが
                    // 止まっている間だけ）
                    self.recordStallDiag(
                        event: "無進捗（落下先なし・停止継続）",
                        attempt: attempt, item: item,
                        extra: "audioOnly="
                            + "\(self.currentAudioOnly)"
                            + " 試行列="
                            + "[\(self.attemptsDiagText())]")
                    lastAdvanceAt = now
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
    /// AV1合成経路はAV1のHWデコードが使える端末だけ
    /// （非対応端末では合成候補自体を外すため、
    /// pickedCompositionCandidates参照）。AV1 HDR候補が
    /// 無くても、動画がHDR対応でVP9のHWデコードが
    /// 使える端末では、HLSのVP9.2 HDR variant経路が
    /// あるため押せるようにする
    private func hdrIsAvailable(audioOnly: Bool) -> Bool {
        !audioOnly && sponsorBlockEnabled
            && AVPlayer.eligibleForHDRPlayback
            && ((VideoDecoderSupport.av1HardwareSupported
                    && !hdrCandidates.isEmpty)
                || (VideoDecoderSupport.vp9HardwareSupported
                    && qualities.contains { $0.isHDRSupported }))
    }

    /// 画質選択のビットレート／通信量をHDR形式の値で
    /// 出してよいか（HDR失敗でSDRへ落ちた動画ではSDR値）。
    /// 行の「・HDR」自体は動画のHDR対応有無で決まるため、
    /// トグルOFFでも消えない
    var hdrQualityLabelEnabled: Bool {
        hdrAvailable && hdrEnabled && !hdrFailed
    }

    /// 再生候補の試行順を決める材料。待機アイテム
    /// （ショートの次の動画）は現在の再生状態を
    /// 書き換えずに候補列だけ作るため、材料を束ねて渡す
    private struct AttemptContext {
        var candidates: [InnerTube.StreamCandidate]
        var qualities: [InnerTube.QualityOption]
        var hdrCandidates: [InnerTube.StreamCandidate]
        var sdrCandidates: [InnerTube.StreamCandidate]
        var selectedQualityHeight: Int?
        var hdrEnabled: Bool
        var hdrAvailable: Bool
        /// 通常動画か（ショート・Musicはfalse）
        var isNormalVideo: Bool
        var audioOnly: Bool
        var hdrFailed: Bool
        var vp9Failed: Bool
        var sdrFailed: Bool
        var avc1Failed: Bool
    }

    private var currentAttemptContext: AttemptContext {
        AttemptContext(
            candidates: candidates, qualities: qualities,
            hdrCandidates: hdrCandidates,
            sdrCandidates: sdrHighCandidates,
            selectedQualityHeight: selectedQualityHeight,
            hdrEnabled: hdrEnabled, hdrAvailable: hdrAvailable,
            isNormalVideo: sponsorBlockEnabled,
            audioOnly: currentAudioOnly,
            hdrFailed: hdrFailed, vp9Failed: vp9Failed,
            sdrFailed: sdrHighFailed, avc1Failed: avc1Failed)
    }

    /// HDR経路（VP9.2 HLS／AV1 HDR合成）を使いたい状態か。
    /// ショート・MusicはHDR対象外のまま（コーデック優先を
    /// 変えてもショートをHDR再生にはしない）
    private func hdrPlaybackWanted(
        _ context: AttemptContext) -> Bool {
        context.isNormalVideo && !context.audioOnly
            && context.hdrEnabled
            && AVPlayer.eligibleForHDRPlayback
            && context.qualities.contains { $0.isHDRSupported }
    }

    /// 選択画質に合うHDR候補。指定画質以下で最も高いもの、
    /// 自動は1080p以下で最も高いもの（固定ビットレートで
    /// ABRが無いため、自動で4Kを掴むと枯渇・発熱しやすい）
    private func pickedHDRCandidate(
        _ context: AttemptContext)
        -> InnerTube.StreamCandidate? {
        guard context.hdrEnabled, context.hdrAvailable,
              !context.hdrFailed else { return nil }
        let cap = context.selectedQualityHeight ?? 1080
        // 上限以下が無ければ合成を使わない（選択画質・自動上限を
        // 超える固定画質で再生しない）
        return context.hdrCandidates.first {
            ($0.hdrHeight ?? 0) <= cap
        }
    }

    /// 選択画質に合うSDR AV1合成候補。1080p超は従来通り
    /// （HLSではVP9 variantしか無く1080p止まりになるため。
    /// ショートはコーデック優先が自動以外の場合だけ）。
    /// 1080p以下はコーデック優先=VP9／AV1優先の時だけ、
    /// VP9 HLSの受け皿として使う。HDR再生時は使わない
    /// （SDR合成がHDR候補より前に来ないようにするため）
    private func pickedSDRCandidate(
        _ context: AttemptContext)
        -> InnerTube.StreamCandidate? {
        guard !context.sdrFailed,
              !hdrPlaybackWanted(context) else { return nil }
        let preference = Settings.codecPreference
        if let height = context.selectedQualityHeight,
           height > 1080 {
            guard context.isNormalVideo
                    || preference != .auto else { return nil }
            return context.sdrCandidates.first {
                ($0.hdrHeight ?? 0) <= height
            }
        }
        guard preference == .vp9AV1 else { return nil }
        let cap = context.selectedQualityHeight ?? 1080
        return context.sdrCandidates.first {
            ($0.hdrHeight ?? 0) <= cap
        }
    }

    /// 合成経路で使う候補を試行順に並べたもの。HDRとSDRの
    /// うち高い方を先にし（同高さならHDR優先）、もう一方も
    /// 受け皿として後ろに残す。2160p選択時にHDR候補が
    /// 1080pまでしか無くSDR AV1に2160pがあれば、選択画質を
    /// 優先してSDRで再生し、それが失敗したら1080pの
    /// HDR合成を試してからHLSへ落ちる。逆にHDR 2160pが
    /// 重くて失敗した場合も、HLSの1080pへ直行せず
    /// SDR AV1 2160pを試す。
    /// AV1のHWデコードが無い端末では合成候補自体を外し、
    /// VP9 HLS→従来HLSへ直行させる（ソフトウェアAV1で
    /// 再生できるかは旧端末で未確認で、失敗する場合は
    /// 構築・準備の待ちと重さだけが増えるため）。
    /// 候補一覧（hdrCandidates／sdrHighCandidates）は
    /// 統計表示とHDR対応判定に使うため消さない。
    /// Music（音声のみ）では使わない
    private func pickedCompositionCandidates(
        context: AttemptContext? = nil)
        -> [InnerTube.StreamCandidate] {
        let context = context ?? currentAttemptContext
        guard !context.audioOnly,
              VideoDecoderSupport.av1HardwareSupported
        else { return [] }
        return [pickedHDRCandidate(context),
                pickedSDRCandidate(context)]
            .compactMap { $0 }
            .sorted {
                let lhs = $0.hdrHeight ?? 0
                let rhs = $1.hdrHeight ?? 0
                if lhs != rhs { return lhs > rhs }
                return $0.hdrLabel != nil && $1.hdrLabel == nil
            }
    }

    /// 絞り込み候補の元になるHLS候補
    private func baseHLSCandidate(
        _ context: AttemptContext)
        -> InnerTube.StreamCandidate? {
        context.candidates.first(where: {
            $0.hdrHeight == nil && !$0.audioOnlyFormat
                && ($0.url.path.contains("manifest")
                    || $0.url.pathExtension == "m3u8")
        })
    }

    /// HLSマスターからVP9 variantだけを残して再生する候補。
    /// 使うのは、HDRオンで動画がHDR対応の時（VP9.2 HDR）、
    /// 1080p超を選んだ時（VP9 SDR。従来HLSはH.264が
    /// 1080pまでしか無く、VP9 variantはAVPlayerが
    /// 選ばなかった）、コーデック優先=VP9／AV1優先で
    /// 1080p以下SDRの時（VP9 SDR）。自動・avc1優先の
    /// 1080p以下SDRでは使わない。VP9のHWデコードが
    /// 無い端末とMusicでは使わない。ショートは
    /// コーデック優先が自動以外の場合だけ対象
    private func vp9Candidate(
        context: AttemptContext? = nil)
        -> InnerTube.StreamCandidate? {
        let context = context ?? currentAttemptContext
        guard !context.audioOnly, !context.vp9Failed,
              VideoDecoderSupport.vp9HardwareSupported
        else { return nil }
        let preference = Settings.codecPreference
        let hdrWanted = hdrPlaybackWanted(context)
        let highWanted = (context.selectedQualityHeight ?? 0) > 1080
            && context.qualities.contains { $0.height > 1080 }
            && (context.isNormalVideo || preference != .auto)
        let sdrWanted = preference == .vp9AV1 && !hdrWanted
            && (context.selectedQualityHeight ?? 1080) <= 1080
        guard hdrWanted || highWanted || sdrWanted,
              var candidate = baseHLSCandidate(context)
        else { return nil }
        candidate.vp9HLSHDR = hdrWanted
        candidate.vp9MaxHeight =
            context.selectedQualityHeight ?? 1080
        return candidate
    }

    /// HLSマスターからavc1 SDR variantだけを残して
    /// 再生する候補（コーデック優先=avc1優先）。
    /// 1080p以下SDRだけが対象で、1080p超／HDR再生時は
    /// VP9／AV1を許可するため使わない。avc1 variantが
    /// 無いマスターではローダー側で取得失敗になり、
    /// 従来HLS候補へ落ちる。Musicでは使わない
    private func avc1Candidate(
        context: AttemptContext? = nil)
        -> InnerTube.StreamCandidate? {
        let context = context ?? currentAttemptContext
        guard Settings.codecPreference == .avc1,
              !context.audioOnly, !context.avc1Failed,
              !hdrPlaybackWanted(context),
              (context.selectedQualityHeight ?? 1080) <= 1080,
              var candidate = baseHLSCandidate(context)
        else { return nil }
        candidate.avc1HLSMaxHeight =
            context.selectedQualityHeight ?? 1080
        return candidate
    }

    /// 再生候補の試行順。絞り込みHLS（VP9／avc1）を先頭に
    /// 置き、失敗したら合成候補（HDR／SDR AV1）、
    /// それも失敗したら従来のHLS候補へ落ちる
    private func buildAttempts(
        context: AttemptContext? = nil)
        -> [(candidate: InnerTube.StreamCandidate, proxied: Bool)] {
        let context = context ?? currentAttemptContext
        func expand(_ candidate: InnerTube.StreamCandidate)
            -> [(candidate: InnerTube.StreamCandidate, proxied: Bool)] {
            // 直接取得が弾かれている間は中継を先にするが、
            // 直接取得自体は受け皿として残す。中継だけにすると、
            // プロキシ経路側の失敗（-12881等）で全候補が
            // 全滅して再生エラーになるため
            Self.directBlocked
                ? [(candidate, true), (candidate, false)]
                : [(candidate, false), (candidate, true)]
        }
        var result: [(candidate: InnerTube.StreamCandidate,
                      proxied: Bool)] = []
        // 合成候補は各1回だけ試す。合成は直接／中継とも
        // 常にプロキシローダー経由で経路が同じため、2回試すと
        // 403やデコード不可のような確定的な失敗で
        // 同じ再生・同じ失敗を繰り返し、HLSへ落ちるまでの
        // 待ちが倍になるだけになる
        // 絞り込みHLSを合成より先に試す。実機ではAV1合成が
        // 失敗してVP9 HLS／従来HLSのVP9 HDRで再生される
        // 形が多く、合成の構築・準備タイムアウト（各12秒）
        // を先に待つとHDR開始が10秒超になるため。
        // HLSなので開始が速く、失敗したら合成・従来HLSへ
        // 落ちる。マスター絞り込みが要るため必ずプロキシ経由
        if let vp9 = vp9Candidate(context: context) {
            result.append((vp9, true))
        } else if let avc1 = avc1Candidate(context: context) {
            result.append((avc1, true))
        }
        for candidate in pickedCompositionCandidates(
            context: context) {
            result.append((candidate, Self.directBlocked))
        }
        result += context.candidates.flatMap(expand)
        return result
    }

    /// HDRトグル切替。位置を保持して経路を作り直す
    func setHDR(enabled: Bool) {
        Settings.hdrPlayback = enabled
        hdrEnabled = enabled
        hdrFailed = false
        vp9Failed = false
        avc1Failed = false
        sdrHighFailed = false
        guard hdrAvailable, !candidates.isEmpty else { return }
        if currentTime > 1 { pendingResumeTime = currentTime }
        cancelCompositionBuild()
        compositionStallTask?.cancel()
        compositionStallTask = nil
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
        // 画質を変えたら合成経路の失敗記憶を解除する。
        // 自動（1080p HDR）で失敗した後に2160pを選んでも
        // hdrFailedが残っていると候補自体が選ばれず、
        // HLSの1080p avc1のままになるため
        if height != selectedQualityHeight {
            hdrFailed = false
            vp9Failed = false
            avc1Failed = false
        }
        selectedQualityHeight = height
        sdrHighFailed = false
        // 先頭候補が変わる場合だけ作り直す。従来HLS再生中に
        // 2160pを選んだ場合（VP9／合成が先頭になる）、
        // 絞り込みHLSの上限が変わった場合、合成の固定画質が
        // 変わった場合、2160p→1080p以下で合成が不要に
        // なった場合等。先頭が同じ従来HLSのままなら
        // アイテムの上限変更だけで済ませる
        func identity(
            _ candidate: InnerTube.StreamCandidate) -> String {
            "\(candidate.url.absoluteString)"
                + "|\(candidate.vp9HLSHDR.map { "\($0)" } ?? "-")"
                + "|\(candidate.vp9MaxHeight ?? -1)"
                + "|\(candidate.avc1HLSMaxHeight ?? -1)"
                + "|\(candidate.hdrHeight ?? -1)"
                + "|\(candidate.hdrLabel ?? "-")"
        }
        let newAttempts = buildAttempts()
        let firstChanged = newAttempts.first.map {
            identity($0.candidate)
        } != currentStreamCandidate.map(identity)
        if firstChanged, !candidates.isEmpty {
            if currentTime > 1 { pendingResumeTime = currentTime }
            cancelCompositionBuild()
            compositionStallTask?.cancel()
            compositionStallTask = nil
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
            // 新しいアイテムで開き直す（loadFileは頭から再生する
            // ため、位置と一時停止状態を後から戻す）
            let savedChapters = chapters
            let savedDuration = duration
            loadFile(url: fileURL, videoID: videoID,
                     audioOnly: currentAudioOnly,
                     expectedDuration: expectedDuration)
            chapters = savedChapters
            if savedDuration > 0 { duration = savedDuration }
            bufferedFraction = 0
            if !shouldPlay { pause() }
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
            // セグメントを取り直す。HDR／SDR高画質の失敗記憶も
            // 消して、合成経路から試し直す
            pendingResumeTime = position
            pendingSeekTarget = position > 0 ? position : nil
            pendingSeekStartedAt = Date()
            hdrFailed = false
            vp9Failed = false
            avc1Failed = false
            sdrHighFailed = false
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
            cancelCompositionBuild()
            compositionStallTask?.cancel()
            compositionStallTask = nil
            statusObservation?.invalidate()
            statusObservation = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            streamLoader = nil
            extraStreamLoaders = []
            compositionSourceAssets = []
            hdrPlayheadBox = nil
            currentTime = position
            startCandidate(autoplay: shouldPlay,
                           generation: loadGeneration)
            return
        }
        // 候補が無い（解決失敗・解決中）場合は解決からやり直す。
        // 先読み済み解決結果と待機アイテムは使わず、画質・
        // チャプター・字幕・位置は引き継ぐ
        let savedQuality = selectedQualityHeight
        let savedChapters = chapters
        let savedDuration = duration
        let cacheKey = Self.prefetchKey(videoID: videoID,
                                        audioOnly: currentAudioOnly)
        prefetched[cacheKey] = nil
        prefetchedAt[cacheKey] = nil
        if standbyVideoID == videoID { clearStandby() }
        reloadResumeTime = position > 0 ? position : nil
        captionRestorePending = true
        captionRestoreID = selectedCaptionID
        cancelCompositionBuild()
        compositionStallTask?.cancel()
        compositionStallTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        streamLoader = nil
        extraStreamLoaders = []
        compositionSourceAssets = []
        hdrPlayheadBox = nil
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

    private func applyQuality(
        to item: AVPlayerItem, initial: Bool = false,
        candidate: InnerTube.StreamCandidate? = nil) {
        // 絞り込みHLS（VP9／avc1）は上限高さまでABRに任せ、
        // ビットレート上限は付けない（画質行のビットレートは
        // AV1形式の値で、variantのBANDWIDTHとずれて低い
        // variantに張り付くことがあるため）。開始画質制限が
        // ONの時だけ、自動画質の開始直後を低めから始めて、
        // 準備完了後の上限解除で候補の上限まで上げる。
        // ショートは開始画質制限の対象外
        if let candidate, candidate.isFilteredHLS {
            if Settings.startQualityCapEnabled,
               sponsorBlockEnabled,
               selectedQualityHeight == nil,
               initial || !playbackStarted {
                item.preferredMaximumResolution =
                    CGSize(width: 854, height: 480)
                item.preferredPeakBitRate = 1_500_000
            } else {
                let cap = candidate.vp9MaxHeight
                    ?? candidate.avc1HLSMaxHeight
                    ?? selectedQualityHeight ?? 1080
                item.preferredMaximumResolution = CGSize(
                    width: CGFloat(cap) * 16.0 / 9.0,
                    height: CGFloat(cap))
                item.preferredPeakBitRate = 0
            }
            return
        }
        if let height = selectedQualityHeight {
            item.preferredMaximumResolution = CGSize(
                width: CGFloat(height) * 16.0 / 9.0, height: CGFloat(height))
            if let quality = qualities.first(where: { $0.height == height }),
               quality.bitrate > 0 {
                item.preferredPeakBitRate = Double(quality.bitrate) * 1.3
            } else {
                item.preferredPeakBitRate = 0
            }
        } else {
            // 開始画質制限（デフォルトOFF）がONの時だけ、
            // 自動画質の開始直後は低めのvariantから始めて初回フレームを
            // 早くする（再生開始3秒後に上限を外す）。上限無しだと
            // 高ビットレートvariantの初回セグメント待ちが長くなる。
            // 800kbpsまで下げた回は開始が悪化した（2.7秒→3.38秒）
            // ため1.5Mbpsへ戻す。低すぎると開始直後のvariant切替が
            // 増える分だけ逆効果になり得る。
            // 直接取得では中継側の先読みキャッシュが使えず
            // マスター→variant→初回セグメントが直列になるため、
            // 解像度も開始直後だけ480pまでに絞って初回セグメント
            // 自体を小さくする（実測: 解決0.63秒/準備完了1.55秒・直接）。
            // ショート／Music（sponsorBlockEnabled=false）は短く、
            // 画質が上がる前に終わるため解像度もビットレートも
            // 絞らない。制限OFFでは最初から上限なし
            if !Settings.startQualityCapEnabled
                || !self.sponsorBlockEnabled
                || (self.playbackStarted && !initial) {
                item.preferredMaximumResolution = .zero
                item.preferredPeakBitRate = 0
            } else {
                item.preferredMaximumResolution =
                    CGSize(width: 854, height: 480)
                item.preferredPeakBitRate = 1_500_000
            }
        }
    }

    func selectCaption(_ track: InnerTube.CaptionTrackInfo?) {
        selectedCaptionID = track?.id
        captionCues = []
        currentCaption = nil
        guard let track else { return }
        let videoID = currentVideoID
        Task {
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
            guard currentVideoID == videoID, selectedCaptionID == track.id else { return }
            captionCues = cues
            updateCaption(at: currentTime)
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
        var lo = 0
        var hi = chapters.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if chapters[mid].start <= currentTime {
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
    func loadFile(url: URL, videoID: String,
                  audioOnly: Bool = false,
                  expectedDuration: Double = 0) {
        // ローカル再生はサーバー履歴に送らない
        // （trackingURLを取るための解決をしないため）
        flushWatchHistory()
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        cancelCompositionBuild()
        compositionStallTask?.cancel()
        compositionStallTask = nil
        seekResumeTask?.cancel()
        seekResumeTask = nil
        seekGeneration += 1
        pendingSeekTarget = nil
        pendingResumeTime = 0
        boosting = false
        boostWasPlaying = false
        clearStandby()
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
        // ローカルファイルに開始画質制限・前動画の固定画質は
        // 掛けない（ファイル自体の画質で再生する）
        selectedQualityHeight = nil
        chapters = []
        sponsorSegments = []
        qualities = []
        // ローカルファイルにHDR候補は無い。前の動画のHDR状態が
        // 残るとトグルだけ出て切り替えても効かないため消す
        hdrCandidates = []
        sdrHighCandidates = []
        sdrHighFailed = false
        compositionActiveHeight = nil
        hdrAvailable = false
        hdrActiveHeight = nil
        hdrFailed = false
        vp9Failed = false
        avc1Failed = false
        compositionFailureStatus = ""
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        extraStreamLoaders = []
        compositionSourceAssets = []
        hdrPlayheadBox = nil
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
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
        isLoading = true
        isBuffering = false
        errorMessage = nil
        ended = false
        currentTime = 0
        bufferedFraction = 0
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
        }
        play()
    }

    func play() {
        boosting = false
        boostWasPlaying = false
        wantsToPlay = true
        // 音声セッションは再生開始時に有効化する（起動時に有効化すると
        // 他アプリの音楽を止めてしまうため、App側ではカテゴリ設定のみ）
        try? AVAudioSession.sharedInstance().setActive(true)
        if ended {
            ended = false
            player.seek(to: .zero)
        }
        player.playImmediately(atRate: rate)
        effectiveRate = rate
        isPlaying = true
        refreshBuffering()
    }

    func pause() {
        boosting = false
        boostWasPlaying = false
        effectiveRate = rate
        wantsToPlay = false
        hdrPlayheadBox?.wantsToPlay = false
        seekResumeTask?.cancel()
        seekResumeTask = nil
        player.pause()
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
        if wantsToPlay { pause() } else { play() }
    }

    func setRate(_ newRate: Float) {
        rate = newRate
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
        ended = false
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeekTarget = seconds
        pendingSeekStartedAt = Date()
        // HDR先読み制限の基準をシーク先へ先に移す
        hdrPlayheadBox?.value = seconds
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        let buffered = player.currentItem?.loadedTimeRanges.contains {
            let range = $0.timeRangeValue
            return seconds >= range.start.seconds - 0.5
                && seconds <= range.start.seconds
                    + range.duration.seconds + 0.5
        } ?? false
        let tolerance: CMTime = exact || buffered || loopEnabled
            || currentAudioOnly
            || abs(seconds - currentTime) <= 2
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
                      generation == self.seekGeneration else { return }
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
            startSeekResumeWatchdog(generation: generation)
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
    private func startSeekResumeWatchdog(generation: Int) {
        seekResumeTask?.cancel()
        seekResumeTask = Task { [weak self] in
            for tick in 0..<60 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      generation == self.seekGeneration else { return }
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

    func seekBy(_ delta: Double) {
        let target = min(max(currentTime + delta, 0),
                         duration > 0 ? duration : currentTime + delta)
        seek(to: target)
    }

    /// 現在の統計情報（歯車メニュー表示用、1行分）
    struct PlaybackStat: Identifiable {
        var label: String
        var value: String
        var id: String { label }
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
    /// variantを選び得るため、AV1合成・VP9 HLS候補が失敗して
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

    /// HDR再生状態を実際の映像トラックへ合わせる（HLS経路のみ。
    /// 合成経路は候補側で確定しているため触らない）。
    /// 表示用だけなので、歯車メニュー／統計の表示中だけ
    /// 呼ぶ（再生中の定期確認はしない）。ABRでvariantが
    /// 切り替わっても、表示中は1秒ごとの呼び出しで追従する。
    /// トラック情報が取れない間は候補側の判定のままにする
    func refreshHDRActiveHeightWithActualTrack() {
        guard currentStreamCandidate?.hdrHeight == nil,
              !currentAudioOnly,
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
    /// VP9 HLS・AV1合成・HDR variant除外で強制的に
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
            let poLabel: String?
            switch routeSource.contentPoTokenContext {
            case .some(.guest):
                poLabel = L("ゲストPO")
            case .some(.cookie):
                poLabel = "Cookie PO"
            case nil:
                poLabel = nil
            }
            if let poLabel {
                source = "\(routeSource.clientName)"
                    + "（\(routeSource.auth.label)／\(poLabel)）"
            } else {
                source = "\(routeSource.clientName)"
                    + "（\(routeSource.auth.label)）"
            }
        } else {
            source = L("解決元不明")
        }
        let format: String
        if candidate.isVP9HLS {
            format = Lf("VP9 HLS（%@）",
                        candidate.vp9HLSHDR == true
                            ? "HDR" : "SDR")
        } else if candidate.isAVC1HLS {
            format = "avc1 HLS（SDR）"
        } else if let height = candidate.hdrHeight {
            format = Lf("AV1合成（%@ %@p）",
                        candidate.hdrLabel != nil
                            ? "HDR" : "SDR",
                        "\(height)")
        } else {
            switch candidate.streamKind {
            case .some(.hls):
                format = L("通常HLS")
            case .some(.progressive):
                format = L("プログレッシブ")
            case .some(.audioOnly):
                format = L("音声のみ")
            case .some(.av1Composition):
                format = L("AV1合成")
            case .some(.adaptive):
                format = "adaptive"
            case nil:
                format = candidate.audioOnlyFormat
                    ? L("音声のみ") : L("形式不明")
            }
        }
        let proxied = currentAttemptProxied
            || candidate.isFilteredHLS
            || candidate.hdrHeight != nil
            || excludesHDRVariants(candidate)
        return "\(source) → \(format)・"
            + (proxied ? L("中継") : L("直接"))
            + (isBuildingComposition
                ? "（" + L("構築中") + "）" : "")
    }

    /// 取得できる範囲の再生統計。表示中だけ1秒ごとに呼ばれる想定で、
    /// 常時監視はしない（負荷を増やさない）
    func playbackStats() -> [PlaybackStat] {
        // 合成構築中は旧アイテムが残るため、その実トラックで
        // 新候補のHDR状態を上書きしない
        if !isBuildingComposition {
            refreshHDRActiveHeightWithActualTrack()
        }
        var rows: [PlaybackStat] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty {
                rows.append(PlaybackStat(label: label, value: value))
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
        add(L("HDR表示対応"),
            AVPlayer.eligibleForHDRPlayback ? L("対応") : L("非対応"))
        // 起動時に登録した補助デコーダ込みのHWデコード対応。
        // VP9 HDR候補が使えるか・AV1合成がHWで回っているかの
        // 切り分け用。対応と出ても解像度・プロファイル次第で
        // 実際にHWで再生されるとは限らない
        add(L("VP9 HWデコード"),
            VideoDecoderSupport.vp9HardwareSupported
                ? L("対応") : L("非対応"))
        add(L("AV1 HWデコード"),
            VideoDecoderSupport.av1HardwareSupported
                ? L("対応") : L("非対応"))
        // 候補種別ではなく実際の映像トラックでも判定する
        // （従来HLSがVP9 HDR variantを掴んでいる場合に
        // 「オフ（SDR経路）」と食い違わないように）
        let actualTrack = isBuildingComposition
            ? nil : actualVideoTrackInfo
        let actualHDRHeight = actualTrack?.isHDR == true
            ? (actualTrack?.height ?? hdrActiveHeight) : nil
        add(L("HDR再生"),
            (actualHDRHeight ?? hdrActiveHeight).map {
                Lf("オン（%@p）", "\($0)")
            } ?? (hdrAvailable
                ? (hdrEnabled ? L("オフ（SDR経路）") : L("オフ"))
                : L("非対応動画")))
        // 2160p等が1080p止まりになる時の切り分け用。
        // 候補自体が無いのか、候補はあるが失敗して
        // HLSへ落ちたのかを統計で見分けられるようにする
        func candidateHeights(
            _ candidates: [InnerTube.StreamCandidate],
            failed: Bool) -> String {
            let heights = candidates.compactMap { $0.hdrHeight }
            guard !heights.isEmpty else { return L("なし") }
            let text = heights.map { "\($0)p" }
                .joined(separator: "/")
            return failed ? text + L("（失敗）") : text
        }
        add(L("合成候補"),
            // SDR候補一覧は1080p以下分も保持するように
            // なったため、表示は従来通り1080p超だけ出す
            "SDR " + candidateHeights(
                sdrHighCandidates.filter {
                    ($0.hdrHeight ?? 0) > 1080
                },
                failed: sdrHighFailed)
            + " / HDR " + candidateHeights(hdrCandidates,
                                           failed: hdrFailed))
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
        // 合成が失敗してSDRへ落ちた時、取得側で何が
        // 起きたか（HTTP 403等）を統計で見分けられるように。
        // HLSへ落ちた後はlastLoaderStatusが上書きされるため、
        // 合成失敗時の理由・取得状態を優先して出す。
        // 通常候補の失敗で次候補へ落ちた場合も、短縮済みの
        // エラー診断があれば後ろに残す（次候補側のHTTP状態
        // だけでは、なぜ落ちたか分からなくなるため）
        // 合成とVP9 HLSの失敗理由は分けて並べる
        // （片方で上書きされると、もう片方がなぜ
        // 落ちたか統計で切り分けられなくなるため）
        let failureStatuses = [
            compositionFailureStatus.isEmpty
                ? nil : L("合成") + ": " + compositionFailureStatus,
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
        // 合成経路はgooglevideo取得にGVS PO Tokenが
        // 付いていないと先頭約60秒分しか取れず403に
        // なることがある（VM実測）。付与有無と設定を
        // 統計で見分けられるようにする
        if currentFileURL != nil {
            add("PO Token", L("対象外（ローカル）"))
        } else {
            add("PO Token",
                (currentStreamCandidate?.gvsPoToken != nil
                    ? L("付与あり") : L("付与なし"))
                + (Settings.poTokenEnabled
                    ? L("（設定オン）") : L("（設定オフ）")))
        }
        // 合成構築中は旧アイテムの解像度・トラック・エラー情報を
        // 新候補の統計として並べない
        guard !isBuildingComposition,
              let item = player.currentItem else { return rows }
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

    func stop() {
        flushWatchHistory()
        wantsToPlay = false
        seekResumeTask?.cancel()
        seekResumeTask = nil
        pendingSeekTarget = nil
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        prefetchTask?.cancel()
        compositionStallTask?.cancel()
        compositionStallTask = nil
        cancelCompositionBuild()
        clearStandby()
        statusObservation?.invalidate()
        statusObservation = nil
        candidates = []
        hdrCandidates = []
        sdrHighCandidates = []
        sdrHighFailed = false
        compositionActiveHeight = nil
        hdrAvailable = false
        hdrActiveHeight = nil
        hdrFailed = false
        vp9Failed = false
        avc1Failed = false
        compositionFailureStatus = ""
        vp9FailureStatus = ""
        lastFailureDiagnostic = ""
        lastLoaderStatus = ""
        lastLoaderStatusCandidateURL = nil
        allAttemptsFailed = false
        candidatesResolvedAt = nil
        boosting = false
        boostWasPlaying = false
        extraStreamLoaders = []
        compositionSourceAssets = []
        hdrPlayheadBox = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoID = nil
        currentAudioOnly = false
        currentFileURL = nil
        expectedDuration = 0
        pendingExpectedDuration = 0
        duration = 0
        isPlaying = false
        isBuffering = false
        errorMessage = nil
    }
}

/// インターフェースの向き制御（横全画面でアプリ本体も回転させる）。
/// 対応向きマスクを切り替えた上で回転を要求する。マスクが横のみ／
/// 縦のみの間は回転ロック中でもその向きになる（公式の全画面方式）。
/// iPadは従来通り全向き許可のままにする。
@MainActor
enum OrientationController {
    static var mask: UIInterfaceOrientationMask = .portrait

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

/// ミニプレーヤー遷移の進行度だけを持つ状態。
/// 以前はPlaybackSessionの@Publishedだったため、指追従ドラッグで
/// 進行度が変わるたびにセッション購読者全員（RootView＝タブ全体・
/// ホームのカード群・Music画面・動画ページ下部コンテンツまで）が
/// 再評価され、遷移が重く感じられていた。進行度は遷移に直接
/// 関わるビュー（プレーヤー・ページのフェード・ミニプレーヤー）
/// だけが購読する形に分離する
@MainActor
final class PageTransitionState: ObservableObject {
    /// 最小化ドラッグの進行度 0=動画ページ 1=ミニプレーヤー（指追従遷移用）。
    /// 最小化・拡大遷移もこの値の補間だけで駆動し、枠と映像を一体で運ぶ
    @Published var pageDragProgress: CGFloat = 0
    /// サムネイル起点の拡大遷移の進行度 0=サムネ位置 1=動画ページ
    @Published var openProgress: CGFloat = 1
    /// ミニプレーヤーのスナップ位置（右下基準オフセット）。
    /// 遷移の着地／起点を実位置に合わせるため保持する
    @Published var miniBaseOffset: CGSize = .zero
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
/// 動画ページは全面表示、閉じるとフローティングミニプレーヤーになる（公式方式）。
@MainActor
final class PlaybackSession: NSObject, ObservableObject,
                             AVPictureInPictureControllerDelegate {
    let player = PlayerController()
    /// ミニプレーヤー遷移の進行度（購読範囲を絞るため別オブジェクト）
    let transition = PageTransitionState()
    /// 全画面回転・プルの進行度（同上）
    let fullscreenTransition = FullscreenTransitionState()
    /// 弾幕（インライン/全画面で共有するためセッション側に置く）
    let danmaku = DanmakuController()
    @Published var danmakuOn = Settings.danmakuEnabled
    /// 現在再生中（ミニプレーヤー含む）の動画
    @Published var currentVideo: VideoItem?
    /// 現在の再生がMusicの曲か（音声のみ再生）。
    /// YTLite側ミニプレーヤーは映像の代わりにアートワークを
    /// 表示し、タップでMusicへ切り替わって再生画面が開く
    @Published var isMusicTrack = false
    /// ミニプレーヤータップでMusic再生画面を開く信号
    /// （MusicViewが受けて展開する）
    @Published private(set) var musicNowPlayingRequestCounter = 0
    func requestMusicNowPlaying() {
        musicNowPlayingRequestCounter += 1
    }
    /// 初回フレーム待ちの下敷きに使うサムネイル。
    /// カードで表示していたDeArrowサムネイルがあればそちらを
    /// 優先する（通常サムネイルは未取得のことがあり、
    /// 下敷きが真っ黒になっていた）
    var currentThumbnailURL: URL? {
        guard let currentVideo else { return nil }
        return DeArrowStore.shared.thumbnailURL(for: currentVideo.id)
            ?? currentVideo.thumbnailURL
    }
    /// 全面表示中の動画ページ（nil ならミニプレーヤー表示）
    @Published var presentedVideo: VideoItem? {
        didSet { updateOrientationMask() }
    }
    /// open() の呼び出し回数。動画ページ上の自前スタック（チャンネル等）が
    /// 動画選択を検知して自分を閉じるために使う
    @Published var openCounter = 0
    /// 現在動画の関連動画（動画ページが取得して入れる。
    /// 横全画面の上プル「その他の動画」欄で使う）
    @Published var upNext: [VideoItem] = []
    /// 進行度・スナップ位置はtransition側が実体（購読範囲を絞るため）。
    /// ここはセッション内部の読み書き用の転送だけ
    var pageDragProgress: CGFloat {
        get { transition.pageDragProgress }
        set { transition.pageDragProgress = newValue }
    }
    var miniBaseOffset: CGSize {
        get { transition.miniBaseOffset }
        set { transition.miniBaseOffset = newValue }
    }
    /// ミニプレーヤー定位置（右下）の実測フレーム（画面座標）。
    /// RootViewが実測して入れる。遷移の着地位置を計算値
    /// （セーフエリア+58pt）で求めると、タブバーの実高さ
    /// （既存デザインの自前バー分など）と食い違い、着地で
    /// タブバーへ侵入してから上へ戻って見えていた
    @Published var miniRestingFrame: CGRect = .zero
    /// 最小化遷移中か（完了まで動画ページを残してプレーヤー自体を運ぶ）。
    /// 遷移中のタッチで動画ページ側ジェスチャーが進行度を0へ戻して
    /// 急に動画ページが再表示されるのを防ぐため、RootViewが
    /// この間タッチを吸収する
    @Published private(set) var isMinimizing = false
    /// 差し替え直前にミニプレーヤーを先に表示するフラグ。
    /// 動画ページ側プレーヤーが着地位置に重なった状態でミニを
    /// 上に重ねてから動画ページを取り除くことで、差し替え瞬間の
    /// 黒点滅・位置の跳びを無くす
    @Published private(set) var miniRevealed = false
    /// ミニプレーヤーの消去フェード中か。閉じる時にいきなり
    /// 消えず、薄れてから取り除く（RootViewがopacityに使う）
    @Published private(set) var miniClosing = false
    private var minimizeTask: Task<Void, Never>? = nil
    private var closeTask: Task<Void, Never>? = nil
    /// サムネイル起点の拡大遷移の進行度（実体はtransition側）
    var openProgress: CGFloat {
        get { transition.openProgress }
        set { transition.openProgress = newValue }
    }
    /// 拡大遷移の起点フレーム（nilなら遷移なし）
    @Published var openSourceFrame: CGRect?
    /// 全画面表示中か。インラインと全画面は同一のPlayerView／
    /// AVPlayerLayerを共有し、全画面時はその枠を画面いっぱいへ
    /// 広げてインターフェース自体も横向きに回転させる（公式方式）。
    /// レイヤーを張り替えないため回転の繋ぎ（静止画等）は不要
    @Published var isFullscreen = false
    /// インターフェースが実際に横向きになっているか（RootViewが実寸で更新）。
    /// ジェスチャー座標の変換と、全画面解除時のオーバーレイ除去判定に使う
    @Published var interfaceIsLandscape = false {
        didSet {
            if interfaceIsLandscape != oldValue {
                handleInterfaceOrientationChange()
            }
        }
    }
    /// 全画面遷移の進行度 0=インライン位置 1=横全画面。
    /// オーバーレイの枠の高さ・上端位置をこの値で連続補間する。
    /// 以前は縦向きかどうかの二値で枠を切り替えていたため、回転の
    /// 途中でレイアウトが跳び、プレーヤーがダイナミックアイランドに
    /// 隠れるくらい上がってから下がり、最後に定位置へワープしていた
    var fullscreenProgress: CGFloat {
        get { fullscreenTransition.progress }
        set { fullscreenTransition.progress = newValue }
    }
    /// 縦向き時の上部セーフエリア（ステータスバー表示中に記録）。
    /// 全画面中はステータスバー非表示でセーフエリアが変わるため、
    /// その場で測ると着地位置がインライン位置とずれてワープする
    @Published var portraitSafeTop: CGFloat = 0
    /// 縦→横の遷移中か。枠の高さを16:9相当で頭打ちにし、
    /// 映像が枠の中で上下に滑らず一体で拡大するようにする
    private(set) var fullscreenEntering: Bool {
        get { fullscreenTransition.entering }
        set { fullscreenTransition.entering = newValue }
    }

    /// 縦向き・ステータスバー表示中の上部セーフエリアを記録する
    func capturePortraitSafeTop() {
        guard !interfaceIsLandscape, !isFullscreen else { return }
        let top = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.top ?? 0
        if top > 0 { portraitSafeTop = top }
    }
    /// 上プルから入る時のプル量（開始位置を指の位置に合わせ、跳びを無くす）
    var fullscreenStartPull: CGFloat {
        get { fullscreenTransition.startPull }
        set { fullscreenTransition.startPull = newValue }
    }
    /// 全画面で上下プル中の垂直オフセット（横向き座標の下方向が正）。
    /// ドラッグ中は回転させず垂直にだけ指追従し、離してから回転して戻る
    /// （公式方式）。以前はドラッグ中から回転・縮小が進んでいた
    var fullscreenDragOffset: CGFloat {
        get { fullscreenTransition.dragOffset }
        set { fullscreenTransition.dragOffset = newValue }
    }
    /// 「その他の動画」欄の表示量（0〜開き切るまでのドラッグ量）。
    /// 欄は映像の上に半透明で重なる（公式方式）ため枠は縮めない
    var upNextReveal: CGFloat {
        get { fullscreenTransition.upNextReveal }
        set { fullscreenTransition.upNextReveal = newValue }
    }
    /// 横全画面⇄縦画面の遷移が始まるたびに増える信号。
    /// 両プレーヤーがこれを受けてコントロール（オーバーレイ）を閉じる。
    /// 解除はisFullscreenがfalseになるのが回転完了後で遅いため、
    /// 遷移開始の時点で閉じられるよう別信号にする
    @Published private(set) var fullscreenTransitionCounter = 0
    private var fullscreenExitTask: Task<Void, Never>? = nil
    /// 全画面解除の回転中か。解除完了前に再び入る操作が来たら
    /// 解除を取り消してそのまま全画面を継続する
    private(set) var fullscreenExiting = false
    /// 端末回転で自動で入った全画面か。自動の間は対応向きを縦・横
    /// 両方許可したままにし、縦に戻したら自動で解除する。
    /// 手動（ボタン／上プル）は横のみに絞って回転ロック中でも回す
    private var fullscreenIsAuto = false
    /// 手動で全画面を解除した直後、端末が横向きの間は自動で
    /// 再び入らないようにする（縦に戻したら解除）
    private var suppressAutoFullscreen = false
    /// 手動全画面中に端末が横向きになったか。横→縦と回した時だけ
    /// 自動解除し、縦持ちのまま傾けた程度では解除しない
    private var manualFullscreenSawLandscape = false
    /// 手動全画面で固定する横向き（単体）。マスクを両横向きにすると
    /// マスク切替の時点でシステムがどちらかへ先に回転し、その後に
    /// 指定向きへもう一度回転して合計180度回って見えるため、
    /// 指定向き単体に絞る
    private var manualLandscapeMask: UIInterfaceOrientationMask = .landscapeLeft

    private var pipController: AVPictureInPictureController?
    private weak var pipPlayerLayer: AVPlayerLayer?
    /// PiPから戻る時に動画ページを開き直すか
    private var restorePresentedOnPiPStop = false
    private var autoPiPSettingObserver: NSObjectProtocol?

    /// Musicの次曲／前曲（キューはMusicView側が持つため、
    /// リモート操作の実行先をMusicViewが登録する）
    var musicNextHandler: (() -> Void)?
    var musicPreviousHandler: (() -> Void)?
    /// ショート表示中はNow Playingを出さない。ショートは
    /// 別プレーヤーで再生するため、そのまま出すと止めた
    /// 通常動画／曲の表示が残って食い違う
    var nowPlayingSuppressed = false {
        didSet {
            if nowPlayingSuppressed {
                NowPlayingCenter.shared.clear()
            } else {
                refreshNowPlaying(force: true)
            }
        }
    }
    private var nowPlayingCancellables: Set<AnyCancellable> = []

    override init() {
        super.init()
        // 設定で自動PiPをOFFにしても、既に作られたコントローラの
        // canStartPictureInPictureAutomaticallyFromInline がONのまま
        // 残り、ホームに戻るとPiPが始まっていた。設定変更を
        // その場で既存コントローラへ反映する
        autoPiPSettingObserver = NotificationCenter.default.addObserver(
            forName: .ytAutoPiPSettingChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAutoPiPSetting()
            }
        }
        setupNowPlaying()
    }

    // MARK: - Now Playing（ダイナミックアイランド等）／リモート操作

    /// Now Playing表示とリモート操作を登録する。
    /// Music・通常動画の両方が対象（ショートは対象外で、
    /// 表示中はnowPlayingSuppressedで消す）。
    /// LCゲストでシステム表示に出るかは実機未確認
    private func setupNowPlaying() {
        let center = NowPlayingCenter.shared
        center.configureIfNeeded()
        center.onPlay = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            self.player.play()
            self.refreshNowPlaying(force: true)
        }
        center.onPause = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            self.player.pause()
            self.refreshNowPlaying(force: true)
        }
        center.onTogglePlayPause = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            self.player.togglePlayPause()
            self.refreshNowPlaying(force: true)
        }
        center.onNext = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            if self.isMusicTrack {
                self.musicNextHandler?()
            } else if let next = self.upNext.first {
                self.open(next)
            }
        }
        center.onPrevious = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            if self.isMusicTrack {
                self.musicPreviousHandler?()
            } else {
                // 通常動画は頭出し（前の動画の履歴は持たない）
                self.player.seek(to: 0)
                self.refreshNowPlaying(force: true)
            }
        }
        center.onSeek = { [weak self] position in
            guard let self, self.currentVideo != nil else { return }
            let duration = self.player.duration
            let target = duration > 0
                ? min(max(position, 0), duration)
                : max(position, 0)
            self.player.seek(to: target)
            self.refreshNowPlaying(force: true)
        }
        center.onSkip = { [weak self] delta in
            guard let self, self.currentVideo != nil else { return }
            self.player.seekBy(delta)
            self.refreshNowPlaying(force: true)
        }
        // 状態変化で表示を更新する。@Publishedは値が入る前に
        // 通知されるため、receive(on:)で次のメインループまで
        // 遅らせて確定後の値を読む。位置監視（0.25秒ごと）も
        // 流すが、書き直しはNowPlayingCenter側で署名と
        // 補間ずれを見て間引く
        let triggers: [AnyPublisher<Void, Never>] = [
            $currentVideo.map { _ in () }.eraseToAnyPublisher(),
            $isMusicTrack.map { _ in () }.eraseToAnyPublisher(),
            $upNext.map { _ in () }.eraseToAnyPublisher(),
            player.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            player.$duration.map { _ in () }.eraseToAnyPublisher(),
            player.$effectiveRate.map { _ in () }
                .eraseToAnyPublisher(),
            player.$ended.map { _ in () }.eraseToAnyPublisher(),
            player.$currentVideoID.map { _ in () }
                .eraseToAnyPublisher(),
            player.clock.$currentTime.map { _ in () }
                .eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshNowPlaying()
            }
            .store(in: &nowPlayingCancellables)
    }

    /// 現在の再生内容をNow Playingへ反映する。
    /// 再生対象が無い（閉じた・停止した）時は表示を消す
    func refreshNowPlaying(force: Bool = false) {
        guard !nowPlayingSuppressed,
              let video = currentVideo,
              player.currentVideoID == video.id else {
            NowPlayingCenter.shared.clear()
            return
        }
        let duration = player.duration > 0
            ? player.duration
            : Double(video.durationSeconds ?? 0)
        let elapsed = duration > 0
            ? min(max(player.currentTime, 0), duration)
            : max(player.currentTime, 0)
        NowPlayingCenter.shared.update(
            videoID: video.id,
            title: DeArrowStore.shared.title(for: video.id)
                ?? video.title,
            artist: video.channelTitle,
            isMusic: isMusicTrack,
            isLive: video.isLive,
            isPlaying: player.isPlaying && !player.ended,
            rate: Double(player.effectiveRate),
            duration: duration,
            elapsed: elapsed,
            artworkURL: currentThumbnailURL,
            canNext: isMusicTrack
                ? musicNextHandler != nil
                : !upNext.isEmpty,
            canPrevious: true,
            canSeek: !video.isLive && duration > 0,
            force: force)
    }

    /// fromMini=true はミニプレーヤーのタップ拡大（進行度補間）。
    /// それ以外はカードのサムネイル位置から拡大する（公式方式）。
    /// 以前は開く時もミニプレーヤー起点の遷移が流用され、
    /// 右下から画面が現れていた。
    func open(_ video: VideoItem, fromMini: Bool = false) {
        // 遷移に使わない開き方（ミニ起点・既表示）でも、
        // タップ時の記録を残して後から古い位置で拡大しない
        if fromMini || presentedVideo != nil {
            _ = ThumbnailFrameStore.shared.consume(for: video.id)
        }
        closeTask?.cancel()
        miniClosing = false
        // Music再生で切ったSponsorBlockを通常動画では戻す
        player.sponsorBlockEnabled = true
        // Musicの曲を通常動画として開く場合は音声のみ再生を
        // やめて映像付きで読み直す（同じIDでも候補が違う）
        let wasMusicTrack = isMusicTrack
        isMusicTrack = false
        openCounter += 1
        LocalWatchHistory.record(video)
        let wasPresented = presentedVideo != nil
        if currentVideo?.id != video.id {
            currentVideo = video
            upNext = []
            player.load(videoID: video.id)
        } else if player.currentVideoID == nil || wasMusicTrack
                    || player.currentAudioOnly {
            player.load(videoID: video.id)
        }
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        if fromMini, !wasPresented {
            // ミニプレーヤーの実位置・実サイズに重なった姿（進行度1）で
            // 挿入してから0へ進め、枠と映像一体で拡大する。
            // matched geometryは映像部分だけが動いて枠とずれるため使わない
            openSourceFrame = nil
            openProgress = 1
            pageDragProgress = 1
            // 挿入時のopacity遷移を無効化（進行度補間だけで見せる。
            // フェードが混ざると動画ページが一瞬浮いて見える）
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                presentedVideo = video
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentedVideo?.id == video.id else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                    self.pageDragProgress = 0
                }
            }
        } else if !fromMini, !wasPresented,
           let frame = ThumbnailFrameStore.shared.consume(for: video.id),
           frame.width > 40, frame.height > 20 {
            // サムネイルの位置・大きさからプレーヤーへ拡大
            pageDragProgress = 0
            openSourceFrame = frame
            openProgress = 0
            presentedVideo = video
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentedVideo?.id == video.id else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                    self.openProgress = 1
                }
            }
        } else {
            pageDragProgress = 0
            openSourceFrame = nil
            openProgress = 1
            withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                presentedVideo = video
            }
        }
    }

    /// ダウンロード済みファイルを開く
    func openLocal(video: VideoItem, fileURL: URL) {
        closeTask?.cancel()
        miniClosing = false
        openCounter += 1
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        pageDragProgress = 0
        isMusicTrack = false
        // Music再生で切ったSponsorBlockを通常動画では戻す
        // （HDRトグルの有効条件にも使っているため）
        player.sponsorBlockEnabled = true
        currentVideo = video
        player.loadFile(url: fileURL, videoID: video.id)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            presentedVideo = video
        }
    }

    /// 動画ページを閉じてミニプレーヤーへ。
    /// 遷移完了まで動画ページを残し、プレーヤー自体（枠＋映像一体）を
    /// 進行度補間でミニプレーヤーの実位置まで運んでから差し替える。
    /// 先にpresentedVideoをnilにすると、枠は着地位置に先に出て映像だけが
    /// matched geometryで上部レイアウト枠から降りてきてしまい、
    /// 「枠内にプレーヤーが上から降りてくる」見え方になっていた。
    /// 進行度は1のまま残し、次回拡大の起点にする。
    /// 着地は常に右下定位置：ミニプレーヤーを上に置いたままタップで
    /// 拡大しても、再度最小化したら右下に戻す。スナップ位置の
    /// リセットは進行度と同じアニメーションで同時に行い、
    /// ドラッグ最小化でも着地位置が跳ばないようにする。
    func minimize() {
        guard presentedVideo != nil, !isMinimizing else { return }
        closeTask?.cancel()
        miniClosing = false
        isMinimizing = true
        miniRevealed = false
        openSourceFrame = nil
        openProgress = 1
        // damping 1.0: 行き過ぎると着地位置より下（タブバー）へ
        // 侵入してから上へ戻る動きになるため、過減衰で止める
        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
            miniBaseOffset = .zero
            pageDragProgress = 1
        }
        minimizeTask?.cancel()
        minimizeTask = Task { [weak self] in
            // 着地後にミニプレーヤーを動画ページ側プレーヤーの上に
            // 重ねて先に表示する。差し替えと同時にミニを出すと、
            // ミニ側レイヤーの初回フレーム待ちとopacityアニメーションで
            // 黒く点滅して見えるため、重なった状態を数フレーム作る。
            // 以前は340msで表示していたが、その時点ではスプリングが
            // まだ着地しておらず遷移中プレーヤーが最終位置より
            // 上に残っていたため、最終位置のミニが手前に現れた
            // 瞬間に下へガタッと跳んで見えていた。残り移動が
            // 1〜2pt以下になる440msまで待ってから重ねる
            try? await Task.sleep(nanoseconds: 440_000_000)
            guard let self, !Task.isCancelled, self.isMinimizing else { return }
            var revealTransaction = Transaction()
            revealTransaction.animation = nil
            withTransaction(revealTransaction) {
                self.miniRevealed = true
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, self.isMinimizing else { return }
            self.isMinimizing = false
            // 着地位置・着地サイズのままミニプレーヤーへ差し替え。
            // opacity遷移でフェードアウトを残すと、直後にミニを
            // 上へ動かした時に残像の動画ページが一瞬見えるため、
            // アニメーション無しで即座に取り除く
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                self.presentedVideo = nil
            }
        }
    }

    /// ミニプレーヤーを閉じて再生終了
    func close() {
        if isFullscreen {
            fullscreenExitTask?.cancel()
            fullscreenExiting = false
            isFullscreen = false
            fullscreenIsAuto = false
            suppressAutoFullscreen = false
            manualFullscreenSawLandscape = false
            fullscreenProgress = 0
            fullscreenDragOffset = 0
            upNextReveal = 0
            fullscreenStartPull = 0
            fullscreenEntering = false
            OrientationController.apply(mask: .portrait, request: .portrait)
        }
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        // ミニプレーヤー表示中はフェードアウトしてから取り除く。
        // currentVideoを即nilにすると階層から外れて
        // アニメーションの余地が無く、いきなり消えて見えていた。
        // ドラッグ消去時は既に薄れている所から更に薄れる
        if showsMiniPlayer, !miniClosing {
            player.stop()
            withAnimation(.easeOut(duration: 0.25)) {
                miniClosing = true
            }
            closeTask?.cancel()
            closeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 260_000_000)
                guard let self, !Task.isCancelled,
                      self.miniClosing else { return }
                self.finishClose()
            }
            return
        }
        finishClose()
    }

    /// 消去フェード完了後の後始末（位置リセットは消えた後に行い、
    /// フェード中にミニプレーヤーが定位置へ跳ばないようにする）
    private func finishClose() {
        closeTask?.cancel()
        presentedVideo = nil
        currentVideo = nil
        isMusicTrack = false
        miniBaseOffset = .zero
        pageDragProgress = 0
        miniClosing = false
        player.stop()
    }

    var showsMiniPlayer: Bool {
        currentVideo != nil && presentedVideo == nil
    }

    // MARK: 全画面（回転遷移）

    /// 横全画面へ。インターフェース自体を横向きに回転させる（公式方式）。
    /// 対応向きを横のみに切り替えて回転を要求するため、回転ロック中でも
    /// 横向きになる。オーバーレイは実寸いっぱいに置くだけで、
    /// システムの回転アニメーションにそのまま乗る（手動回転補間は
    /// 二重回転になるため使わない）。
    /// 端末が既に横向きなら、その向きに合わせて回転方向を決める
    /// （逆向きに回すと映像が上下逆になってしまうため）。
    func enterFullscreen(fromPull pull: CGFloat = 0, auto: Bool = false) {
        guard !isFullscreen || fullscreenExiting else { return }
        fullscreenExitTask?.cancel()
        fullscreenExiting = false
        // 遷移中はオーバーレイを閉じる（縦側・横側とも）
        fullscreenTransitionCounter += 1
        // UIDeviceOrientation.landscapeLeft（端末の上が左）は
        // インターフェースではlandscapeRight、手動回転は反時計回り
        let deviceLandscapeLeft =
            UIDevice.current.orientation == .landscapeLeft
        // プルジェスチャーと右下の全画面ボタンで入る時は
        // 回転方向を逆にする（凌の好み）。
        // 自動（端末回転）経路は端末の向きに合わせるため従来通り
        let reversePullRotation = !auto
        fullscreenStartPull = pull
        // 回転はインターフェース回転一本に統一する。以前はここで
        // 手動回転補間（progress 0→1で90度）も同時に走らせていたため、
        // 映像が手動で90度回った後にインターフェースも90度回り、
        // 2回回転して見えた上、補間完了まで回転が遅れて感じられた。
        // progressは回転角ではなく枠の高さ・位置の補間にだけ使う。
        // 着地位置の基準になる縦向きセーフエリアは、ステータスバーが
        // 消える前に記録しておく
        capturePortraitSafeTop()
        let alreadyLandscape = interfaceIsLandscape
        fullscreenDragOffset = 0
        fullscreenIsAuto = auto
        suppressAutoFullscreen = false
        manualFullscreenSawLandscape = false
        // 自動（端末回転）の時は既に横向きのインターフェース向きを
        // そのまま要求する（逆向きを要求すると反転してしまう）。
        // 対応向きは縦・横両方許可のままにし、縦に戻したら
        // システムが回転して自動解除できるようにする。
        // 手動の時は横のみに絞り、回転ロック中でも横向きにする
        var request: UIInterfaceOrientationMask =
            deviceLandscapeLeft ? .landscapeRight : .landscapeLeft
        if reversePullRotation {
            request = request == .landscapeLeft
                ? .landscapeRight : .landscapeLeft
        }
        if auto,
           let scene = UIApplication.shared.connectedScenes
               .compactMap({ $0 as? UIWindowScene }).first,
           scene.interfaceOrientation.isLandscape {
            request = scene.interfaceOrientation == .landscapeLeft
                ? .landscapeLeft : .landscapeRight
        }
        manualLandscapeMask = request
        let mask: UIInterfaceOrientationMask =
            auto ? [.portrait, .landscape] : request
        if alreadyLandscape {
            // 端末回転で自動で入った時は既に横向きなので補間しない
            OrientationController.apply(mask: mask, request: request)
            isFullscreen = true
            fullscreenProgress = 1
            fullscreenEntering = false
        } else if isFullscreen {
            // 解除の回転中に再び入る場合：オーバーレイは既にあるため、
            // 回転要求と進行度を同じタイミングで開始する（解除時と同じ）
            fullscreenEntering = true
            OrientationController.apply(mask: mask, request: request)
            withAnimation(.easeInOut(duration: 0.35)) {
                fullscreenProgress = 1
            }
            scheduleEnteringEnd()
        } else {
            // 先にオーバーレイをインライン位置（進行度0）で挿入し、
            // 次のフレームで回転要求と進行度アニメーションを同時に
            // 開始する。以前は回転要求が挿入より先で、進行度も
            // その後から始まっていたため、回転だけ先に進んで枠の
            // 拡大が遅れて追い付き、縦→横だけ滑らかでなかった。
            // 横→縦が滑らかなのは、オーバーレイが既にあり回転要求と
            // 進行度が同時に始まるためで、その順序に揃える
            fullscreenEntering = true
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                fullscreenProgress = 0
                isFullscreen = true
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isFullscreen,
                      !self.fullscreenExiting else { return }
                OrientationController.apply(mask: mask, request: request)
                withAnimation(.easeInOut(duration: 0.35)) {
                    self.fullscreenProgress = 1
                }
                self.scheduleEnteringEnd()
            }
        }
    }

    /// 縦→横の遷移が終わったら枠の高さの頭打ちを外す。
    /// 固定時間で外すと、回転が遅れた回だけ頭打ちが先に外れて
    /// 枠が縦長になり、映像が一瞬小さく／中央へ寄って見えるため、
    /// 実際に横向きになるまで待つ（回転が効かない環境向けに上限付き）
    private func scheduleEnteringEnd(attempt: Int = 0) {
        let counter = fullscreenTransitionCounter
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.isFullscreen,
                  !self.fullscreenExiting,
                  self.fullscreenTransitionCounter == counter else { return }
            if self.interfaceIsLandscape || attempt >= 40 {
                self.fullscreenEntering = false
            } else {
                self.scheduleEnteringEnd(attempt: attempt + 1)
            }
        }
    }

    /// インターフェースを縦に戻し、回転しながらインライン位置へ戻る。
    /// 対応向きを縦のみに戻すため、回転ロック中でも縦に戻る
    func exitFullscreen() {
        guard isFullscreen, !fullscreenExiting else { return }
        fullscreenExiting = true
        fullscreenEntering = false
        // 遷移中はオーバーレイを閉じる（縦側・横側とも）
        fullscreenTransitionCounter += 1
        // 入る時のプル量は着地位置に残さない（インライン定位置へ戻す）。
        // アニメーションで消すと着地直前まで位置がずれるため即時クリア
        fullscreenStartPull = 0
        // 端末が横向きのまま手動解除した場合は、縦に戻すまで
        // 自動で再び全画面に入らないよう抑止し、縦のみに絞る。
        // 端末が縦向きなら動画ページの間は縦・横両方許可に戻し、
        // 次に横にしたらまた自動で入れるようにする
        suppressAutoFullscreen = UIDevice.current.orientation.isLandscape
        fullscreenIsAuto = false
        manualFullscreenSawLandscape = false
        // マスクも縦単体にする。両方許可のまま回転要求だけ出すと
        // 二段回転の余地が残る。解除完了後にupdateOrientationMaskで
        // 動画ページ用の両方許可へ戻す
        OrientationController.apply(mask: .portrait, request: .portrait)
        // 戻りもインターフェース回転一本（手動の逆回転補間はしない）。
        // 枠の高さ・位置だけ進行度でインライン位置へ連続して戻し、
        // プルでずれた分も回転と同時に吸収する。進行度0の枠は
        // インライン位置と完全に一致するため、オーバーレイ除去で跳ばない
        withAnimation(.easeInOut(duration: 0.35)) {
            fullscreenProgress = 0
            fullscreenDragOffset = 0
            // その他の動画欄も回転と一緒に閉じる
            upNextReveal = 0
        }
        fullscreenExitTask?.cancel()
        fullscreenExitTask = Task {
            // インターフェースが縦に戻るまでオーバーレイを残す。
            // 先に消すと横向きのまま動画ページが見えてしまう。
            // 回転が効かない環境でも止まらないよう上限付き
            for index in 0..<24 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, fullscreenExiting else { return }
                // 自動解除ではインターフェースは既に縦向きのため、
                // 回転＋着地補間（0.35秒）が終わるまで最低限残す
                if index >= 8, !interfaceIsLandscape { break }
            }
            guard !Task.isCancelled, fullscreenExiting else { return }
            fullscreenExiting = false
            isFullscreen = false
            fullscreenProgress = 0
            fullscreenStartPull = 0
            updateOrientationMask()
        }
    }

    /// 状態に応じた対応向きマスクへ切り替える（回転要求なし）。
    /// 動画ページ表示中は縦・横両方許可し、端末回転でシステムが
    /// インターフェースを回せるようにする（回転ロック中は回らない）。
    /// それ以外は縦のみ。手動全画面中は横のみ、自動全画面中は両方。
    func updateOrientationMask() {
        let mask: UIInterfaceOrientationMask
        if isFullscreen {
            mask = fullscreenIsAuto
                ? [.portrait, .landscape] : manualLandscapeMask
        } else if presentedVideo != nil, !suppressAutoFullscreen {
            mask = [.portrait, .landscape]
        } else {
            mask = .portrait
        }
        OrientationController.setMask(mask)
    }

    /// インターフェースの実回転を検知して自動で全画面へ／解除する
    /// （公式方式）。動画ページで端末を横にしたら横全画面、
    /// 縦に戻したら解除。ミニプレーヤーや他タブでは何もしない
    private func handleInterfaceOrientationChange() {
        if interfaceIsLandscape {
            guard presentedVideo != nil, !isFullscreen,
                  !suppressAutoFullscreen else { return }
            enterFullscreen(auto: true)
        } else if isFullscreen, fullscreenIsAuto {
            exitFullscreen()
        }
    }

    /// 端末の物理的な向きの変化（RootViewが通知を受けて呼ぶ）。
    /// 手動全画面中に横→縦と回したら解除し、手動解除の抑止は
    /// 縦に戻した時点で解く
    func handleDeviceOrientation() {
        let orientation = UIDevice.current.orientation
        if orientation.isLandscape {
            if isFullscreen, !fullscreenIsAuto {
                manualFullscreenSawLandscape = true
            }
            return
        }
        guard orientation == .portrait else { return }
        if suppressAutoFullscreen {
            suppressAutoFullscreen = false
            updateOrientationMask()
        }
        if isFullscreen, !fullscreenIsAuto, manualFullscreenSawLandscape {
            exitFullscreen()
        }
    }

    /// 全画面で上下プル中：回転はさせず、横向きの垂直方向にだけ
    /// 指追従で下がる（公式方式。離してから回転して縦に戻る）。
    /// 下プル・上プルどちらでも同じ
    func updateFullscreenDrag(downAmount: CGFloat) {
        guard isFullscreen else { return }
        fullscreenExitTask?.cancel()
        let amount = abs(downAmount)
        // 240ptまでは1:1、それ以上はゴムのように鈍らせる
        let damped = amount <= 240
            ? amount
            : 240 + (amount - 240) * 0.35
        let newOffset = downAmount < 0 ? -damped : damped
        if fullscreenDragOffset != newOffset {
            fullscreenDragOffset = newOffset
        }
    }

    /// 全画面上下プルの終了：勢い・距離で解除かキャンセルか判定。
    /// 解除ならここから回転してインラインへ戻る
    func finishFullscreenDrag(downAmount: CGFloat, predicted: CGFloat) {
        guard isFullscreen else { return }
        if abs(downAmount) > 90 || abs(predicted) > 320 {
            exitFullscreen()
        } else {
            fullscreenExitTask?.cancel()
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                fullscreenDragOffset = 0
            }
        }
    }

    // MARK: PiP

    /// 現在の設定を既存のPiPコントローラへ反映する。
    /// 設定変更時と、アプリが非アクティブ／バックグラウンドへ
    /// 移る直前に呼ぶ（自動PiPの判定はその時点で効くため）
    func refreshAutoPiPSetting() {
        // Musicの曲は音声のみで映像が無いためPiPにしない
        pipController?.canStartPictureInPictureAutomaticallyFromInline =
            Settings.autoPiP && Settings.backgroundPlayback
            && !isMusicTrack
    }

    /// 表示中のプレーヤーレイヤーを登録（ボタン開始・自動PiPの起点）。
    /// レイヤーが差し替わったらコントローラを作り直す。
    func registerPiPLayer(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipPlayerLayer === layer, pipController != nil {
            // 設定変更を既存コントローラにも反映する
            refreshAutoPiPSetting()
            return
        }
        pipPlayerLayer = layer
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        // ホームに戻った時に自動でPiPへ（公式方式、iOS 14.2+。設定でOFF可）
        controller?.canStartPictureInPictureAutomaticallyFromInline =
            Settings.autoPiP && Settings.backgroundPlayback
            && !isMusicTrack
        pipController = controller
    }

    func startPiP() {
        guard let pipController, !isMusicTrack,
              !pipController.isPictureInPictureActive,
              player.currentVideoID != nil else { return }
        restorePresentedOnPiPStop = presentedVideo != nil
        pipController.startPictureInPicture()
    }

    /// アプリがバックグラウンドへ移る時、再生中ならPiP開始（公式方式）
    func startPiPIfPlaying() {
        // 設定OFFの時は手動開始もしない（呼び出し側の判定に加えた二重防御）
        guard Settings.autoPiP, Settings.backgroundPlayback,
              player.isPlaying else { return }
        startPiP()
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            if restorePresentedOnPiPStop, let video = currentVideo {
                pageDragProgress = 0
                presentedVideo = video
            }
            completionHandler(true)
        }
    }
}

/// AVPlayerLayer を載せるだけのビュー。レイヤーを外に渡せる（PiP用）。
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var zoomed: Bool = false
    var onLayerReady: ((AVPlayerLayer) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        onLayerReady?(view.playerLayer)
        view.playerLayer.videoGravity = zoomed ? .resizeAspectFill : .resizeAspect
        // 背景は透明にし、下に敷いた黒／サムネイルを見せる。
        // レイヤー自体が黒いと、差し替え直後の初回フレーム待ちが
        // 黒点滅になる（下のサムネイルで繋ぐ）
        view.backgroundColor = .clear
        view.playerLayer.backgroundColor = UIColor.clear.cgColor
        return view
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        // 同じプレーヤーを毎回再代入しない。遷移アニメーション中は
        // SwiftUIの更新が毎フレーム来るため、再代入のたびにレイヤーが
        // フレームを張り直して拡大がガタつき、差し替え瞬間に
        // 黒く点滅する原因になっていた
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        let gravity: AVLayerVideoGravity = zoomed
            ? .resizeAspectFill : .resizeAspect
        if uiView.playerLayer.videoGravity != gravity {
            uiView.playerLayer.videoGravity = gravity
        }
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}


/// 動画レイヤー上のジェスチャー（コントロールボタンより下に置く）。
/// ボタン類のタップを奪わないよう、オーバーレイの背景は hit test を通す前提。
struct PlayerGestureLayer: View {
    @ObservedObject var controller: PlayerController
    var isScrubbing: Bool = false
    @Binding var zoomed: Bool
    @Binding var seekIndicator: String?
    /// ダブルタップ表示を出す側（true=右）。公式はタップした側に波紋表示
    @Binding var seekIndicatorRight: Bool
    @Binding var isBoosting: Bool
    /// コントロール表示中か（シングルタップ即時表示の判定用）
    var controlsVisible: Bool = false
    /// タップ系操作（表示切替・±10秒・長押し倍速・ピンチ）を
    /// 受け付けるか。最小化ドラッグ／遷移中はfalseにし、
    /// 縦ドラッグ追従だけを残す
    var tapsEnabled: Bool = true
    var onShowControls: () -> Void = {}
    var onHideControls: () -> Void = {}
    /// 縦ドラッグ追従（下方向を正として渡す）
    var onVerticalDragChanged: ((CGFloat) -> Void)? = nil
    /// 縦ドラッグ終了（最終値と予測値、下方向が正）
    var onVerticalDragEnded: ((CGFloat, CGFloat) -> Void)? = nil
    /// プレーヤー自体を90度回して横全画面にしている状態
    /// （インターフェース回転が効いていない間のフォールバック）。
    /// この時「下」は画面座標では横方向になるため変換する。
    /// インターフェース自体が横向きの時はfalse（通常の座標でよい）
    var landscapeRotated: Bool = false
    /// 手動回転の向き（+1=時計回り / -1=反時計回り）
    var rotationSign: Double = 1

    @State private var accumulatedSeek: Double = 0
    @State private var seekResetTask: Task<Void, Never>? = nil
    @State private var boostTask: Task<Void, Never>? = nil
    @State private var lastTapDate: Date? = nil
    /// 縦ドラッグが始まったか。一度縦方向と判定したら、途中で
    /// 横成分が勝っても追従を止めない（指のぶれでプルが
    /// 引っかかったり、止まってから跳んだりするのを防ぐ）
    @State private var verticalDragActive = false
    @State private var pendingHideTask: Task<Void, Never>? = nil

    /// ドラッグ量を「プレーヤーにとっての下方向」へ変換する。
    /// 座標はglobalで取る：プレーヤー自体が指に追従して動くため、
    /// local座標だと自分の移動がtranslationに混ざって追従が崩れる
    private func downAmount(_ translation: CGSize) -> CGFloat {
        guard landscapeRotated else { return translation.height }
        // 時計回り90度: プレーヤーの下=画面の左 / 反時計回り: 下=画面の右
        return rotationSign >= 0 ? -translation.width : translation.width
    }
    private func sideAmount(_ translation: CGSize) -> CGFloat {
        guard landscapeRotated else { return translation.width }
        return rotationSign >= 0 ? translation.height : -translation.height
    }

    var body: some View {
        GeometryReader { geo in
            gestureContent(width: geo.size.width)
        }
    }

    private func gestureContent(width: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            // シングルタップは即時反応（ダブルタップ判定待ちで
            // オーバーレイ表示が遅れないようにする。公式方式）。
            // 表示・非表示とも即時。ダブルタップの2回目は
            // lastTapDate判定で表示状態を変えない
            .simultaneousGesture(
                SpatialTapGesture(count: 1).onEnded { _ in
                    guard tapsEnabled else { return }
                    let now = Date()
                    if let last = lastTapDate,
                       now.timeIntervalSince(last) < 0.12 {
                        // 2回目: ダブルタップ側がシークする。表示は変えない
                        pendingHideTask?.cancel()
                        pendingHideTask = nil
                        lastTapDate = nil
                        return
                    }
                    lastTapDate = now
                    if !controlsVisible {
                        onShowControls()
                    } else {
                        // 非表示も即時。ダブルタップの2回目は上の
                        // lastTapDate判定で表示に戻らないため、
                        // 猶予を置かなくても点滅しない
                        pendingHideTask?.cancel()
                        pendingHideTask = nil
                        onHideControls()
                    }
                }
            )
            // ダブルタップ ±10秒（連続で累積、公式方式）
            .simultaneousGesture(
                SpatialTapGesture(count: 2)
                    .onEnded { value in
                        guard tapsEnabled else { return }
                        let delta: Double = value.location.x < width / 2 ? -10 : 10
                        if (accumulatedSeek > 0) != (delta > 0) {
                            accumulatedSeek = 0
                        }
                        accumulatedSeek += delta
                        seekIndicatorRight = delta > 0
                        controller.seekBy(delta)
                        seekIndicator = Lf("%@秒", "\(abs(Int(accumulatedSeek)))")
                        seekResetTask?.cancel()
                        seekResetTask = Task {
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            guard !Task.isCancelled else { return }
                            accumulatedSeek = 0
                            seekIndicator = nil
                        }
                    }
            )
            // 長押しで2倍速（離すと戻る）。シーク中は無効。
            // 判定は100ms（250msでも遅いとの指摘）。タップは通常
            // それより短く離れるため誤爆しにくく、開始前の移動
            // 12pt超で判定を取り消す。開始後は指を動かしても
            // 解除せず、下の縦プルも受け付けない（倍速中に
            // プルで最小化・全画面化しないようにする）
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        guard tapsEnabled else { return }
                        // 倍速中は移動で解除しない。離すまで倍速のまま
                        guard !isBoosting else { return }
                        if verticalDragActive
                            || abs(value.translation.width) > 12
                            || abs(value.translation.height) > 12 {
                            boostTask?.cancel()
                            boostTask = nil
                            return
                        }
                        guard boostTask == nil, !isScrubbing else { return }
                        boostTask = Task {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            guard !Task.isCancelled, !isScrubbing,
                                  !verticalDragActive else { return }
                            isBoosting = true
                            controller.setBoosting(true)
                        }
                    }
                    .onEnded { _ in
                        boostTask?.cancel()
                        boostTask = nil
                        if isBoosting {
                            isBoosting = false
                            controller.setBoosting(false)
                        }
                    }
            )
            // 縦ドラッグで指追従遷移（上=全画面 / 下=最小化・全画面解除、公式方式）
            .simultaneousGesture(
                // 判定距離が長いと、指を動かし始めてからプレーヤーが
                // 動き出すまで間が空き、その分だけ一気に跳んで
                // 引っかかったように感じるため短くする
                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .onChanged { value in
                        // 長押し倍速中はプルを受け付けない。倍速は
                        // 移動で解除されないため、同じタッチの途中で
                        // プルが始まって跳ぶこともない
                        guard !isBoosting else { return }
                        if !verticalDragActive {
                            guard abs(downAmount(value.translation))
                                    > abs(sideAmount(value.translation))
                            else { return }
                            verticalDragActive = true
                            // プルが先に始まったら倍速判定は取り消す
                            boostTask?.cancel()
                            boostTask = nil
                        }
                        onVerticalDragChanged?(downAmount(value.translation))
                    }
                    .onEnded { value in
                        // 縦ドラッグとして始まっていないもの（横移動等）で
                        // 終了処理を走らせない
                        guard verticalDragActive else { return }
                        verticalDragActive = false
                        onVerticalDragEnded?(
                            downAmount(value.translation),
                            downAmount(value.predictedEndTranslation))
                    }
            )
            // ピンチでズーム（画面いっぱいに拡大 / 戻す、公式方式）
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard tapsEnabled else { return }
                        if value.magnification > 1.15 {
                            zoomed = true
                        } else if value.magnification < 0.9 {
                            zoomed = false
                        }
                    }
            )
    }
}


/// 公式方式シークバー：通常はつまみ無しの細い赤バー、
/// ドラッグ中だけ白丸と太いバーになる。
struct SeekBarView: View {
    @Binding var scrubValue: Double
    @Binding var isScrubbing: Bool
    var currentTime: Double
    var duration: Double
    var bufferedFraction: Double = 0
    var chapters: [Chapter] = []
    /// 縦画面用：バーをプレーヤー枠の下端ぴったりに沿わせる
    /// （公式方式。時間表示・全画面矢印の列とは分けて全幅に置く）
    var flushBottom: Bool = false
    var onSeek: (Double) -> Void
    /// 横ドラッグ判定でシークが始まった時（オーバーレイ非表示中でも
    /// シークできるよう、親がコントロールを表示するために使う）
    var onScrubStart: () -> Void = {}
    /// ドラッグ開始時点の再生位置。公式同様、指の位置へ跳ばず
    /// ここを基準に指の移動量だけ相対的に動かす
    @State private var dragBaseTime: Double? = nil
    /// 横ドラッグと判定してシーク中か。縦プル（最小化・全画面・
    /// その他の動画欄）でシークバーまで動かないよう、方向を
    /// 最初に固定する
    @State private var dragActive = false
    /// 縦ドラッグと判定して無視中か（離すまでシークしない）
    @State private var dragIgnored = false
    /// 横ドラッグ判定時点の横移動量。判定までの移動分で
    /// シーク位置が一気に跳ばないよう差し引く
    @State private var dragStartOffset: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let shown = isScrubbing ? scrubValue : currentTime
            let fraction = duration > 0
                ? min(max(shown / duration, 0), 1) : 0
            // 枠沿いでは端が丸まらないよう矩形、通常はカプセル
            let barShape = flushBottom
                ? AnyShape(Rectangle()) : AnyShape(Capsule())
            ZStack(alignment: flushBottom ? .bottomLeading : .leading) {
                barShape
                    .fill(Color.white.opacity(0.35))
                    .frame(height: isScrubbing ? 5 : 3)
                // バッファ済み（公式の明るいグレー部分）
                barShape
                    .fill(Color.white.opacity(0.6))
                    .frame(width: width * min(max(bufferedFraction, fraction), 1),
                           height: isScrubbing ? 5 : 3)
                barShape
                    .fill(YTColor.red)
                    .frame(width: width * fraction,
                           height: isScrubbing ? 5 : 3)
                // チャプター区切り（公式のセグメント表示）
                if duration > 0 {
                    ForEach(chapters.dropFirst()) { chapter in
                        Rectangle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 2, height: isScrubbing ? 5 : 3)
                            .offset(x: width * min(max(chapter.start / duration, 0), 1) - 1)
                    }
                }
                if isScrubbing {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                        // 枠沿い（flushBottom）はZStackが下端揃えのため、
                        // そのままだとつまみの中心がバーの中心より
                        // (14-5)/2=4.5pt上にずれる。バー中心に合わせる
                        .offset(x: min(max(width * fraction - 7, 0),
                                       width - 14),
                                y: flushBottom ? 4.5 : 0)
                }
            }
            // バーの下端は操作中も枠の下端に固定する（持ち上げると
            // シーク開始のたびにバーが上に浮いて見える）。つまみの
            // 下半分（4.5pt）は枠からはみ出すが、プレーヤー側の
            // clipShapeを操作中だけ下へ広げて見切れないようにする
            // frameの既定alignmentは.centerのため、指定しないと
            // 枠沿い指定でもバーが24pt帯の中央に置かれ、オーバーレイ
            // 表示時だけ枠下端から浮いた前の位置に戻って見えていた
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: flushBottom ? .bottomLeading : .leading)
            .contentShape(Rectangle())
            // simultaneous: オーバーレイ非表示時はジェスチャー層が
            // シークバー帯まで覆うため、縦プル（最小化・全画面解除）を
            // 奪わない。横判定ならシーク、縦判定ならプル側が動く
            .simultaneousGesture(
                // global座標で取る：プル中はプレーヤー自体が拡大・
                // 移動するため、local座標だと自分の移動がtranslationに
                // 混ざってシーク位置が勝手に動く
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        guard duration > 0, !dragIgnored else { return }
                        if !dragActive {
                            // 方向が決まるまでは動かさない。縦成分が
                            // 勝ったらプルとして無視し、離すまで
                            // シークバーは動かさない
                            let w = abs(value.translation.width)
                            let h = abs(value.translation.height)
                            guard max(w, h) > 6 else { return }
                            guard w > h else {
                                dragIgnored = true
                                return
                            }
                            dragActive = true
                            onScrubStart()
                            dragStartOffset = value.translation.width
                            // 触れた瞬間は現在位置のまま（指の位置へ
                            // 跳ばない公式方式）。以降は移動量だけ動く
                            dragBaseTime = min(max(currentTime, 0), duration)
                            scrubValue = dragBaseTime ?? 0
                        }
                        isScrubbing = true
                        let delta = Double((value.translation.width
                                            - dragStartOffset) / width)
                            * duration
                        scrubValue = min(max((dragBaseTime ?? 0) + delta, 0),
                                         duration)
                    }
                    .onEnded { _ in
                        let wasActive = dragActive
                        dragActive = false
                        dragIgnored = false
                        dragStartOffset = 0
                        dragBaseTime = nil
                        isScrubbing = false
                        // 縦プル・タップだけではシークしない
                        guard wasActive, duration > 0 else { return }
                        onSeek(scrubValue)
                    }
            )
            .animation(.easeOut(duration: 0.15), value: isScrubbing)
        }
        // 枠沿いでも指判定は上に18pt取る（バー自体は下端）。
        // 以前は24ptで、その分だけ時間・矢印の列が上に浮いていた
        .frame(height: flushBottom ? 18 : 28)
    }
}

/// 再生位置の更新でこのビューだけが再描画されるシークバー。
/// ドラッグ中位置もScrubState経由で受け、PlayerView全体が
/// ドラッグのたびに再評価されないようにする
struct ObservedSeekBarView: View {
    @ObservedObject var controller: PlayerController
    @ObservedObject var clock: PlaybackClock
    @ObservedObject var scrubState: ScrubState
    @Binding var isScrubbing: Bool
    var flushBottom: Bool = false
    var onSeek: (Double) -> Void
    var onScrubStart: () -> Void = {}

    var body: some View {
        SeekBarView(scrubValue: Binding(
                        get: { scrubState.value },
                        set: { scrubState.value = $0 }),
                    isScrubbing: $isScrubbing,
                    currentTime: clock.currentTime,
                    duration: controller.duration,
                    bufferedFraction: clock.bufferedFraction,
                    chapters: controller.chapters,
                    flushBottom: flushBottom,
                    onSeek: onSeek,
                    onScrubStart: onScrubStart)
    }
}

/// 「現在位置 / 全体」表示（位置更新でこのビューだけ再描画）
struct PlaybackTimeLabelView: View {
    @ObservedObject var controller: PlayerController
    @ObservedObject var clock: PlaybackClock
    @ObservedObject var scrubState: ScrubState
    var isScrubbing: Bool
    /// ライブ中は終わりが無いので「 / 全体」を出さず現在位置だけ
    var isLive: Bool = false

    var body: some View {
        Text(Format.timeLabel(isScrubbing ? scrubState.value
                              : clock.currentTime)
             + (isLive ? ""
                : " / " + Format.timeLabel(controller.duration)))
    }
}

/// 現在のチャプター名（位置更新でこのビューだけ再描画）
struct CurrentChapterLabelView: View {
    @ObservedObject var controller: PlayerController
    @ObservedObject var clock: PlaybackClock

    var body: some View {
        // 位置更新で再評価されるよう明示的に読む
        let _ = clock.currentTime
        if let chapter = controller.currentChapter {
            HStack {
                Text(chapter.title)
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 2)
        }
    }
}

/// ミニプレーヤーの赤プログレス線（位置更新でこのビューだけ再描画）
struct MiniProgressLineView: View {
    @ObservedObject var controller: PlayerController
    @ObservedObject var clock: PlaybackClock
    var isCurrent: Bool = true

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // 地色・バッファ色はプレーヤーのシークバーと同色
                // （以前は不透明グレーで、差し替え時に色が変わって
                // 見えていた）
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                Rectangle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: geo.size.width * buffered)
                Rectangle()
                    .fill(YTColor.red)
                    .frame(width: geo.size.width * progress)
            }
        }
    }

    private var buffered: CGFloat {
        guard isCurrent else { return 0 }
        return min(max(CGFloat(clock.bufferedFraction), progress), 1)
    }

    private var progress: CGFloat {
        guard isCurrent, controller.duration > 0 else { return 0 }
        return min(max(CGFloat(clock.currentTime / controller.duration),
                       0), 1)
    }
}

/// ダブルタップ±10秒の表示（公式方式: タップした側に半円の波紋＋秒数）
struct SeekRippleView: View {
    let text: String
    let rightSide: Bool

    var body: some View {
        GeometryReader { geo in
            // 以前は340ptの円で、縦画面（高さ約220pt）では
            // 白い背景が画面の大部分を覆って大きすぎた。
            // プレーヤーの高さに合わせて円を小さくし、
            // 画面端の半円として見える範囲だけを出す
            let diameter = min(max(geo.size.height * 0.95, 190), 280)
            HStack(spacing: 0) {
                if rightSide { Spacer() }
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: diameter, height: diameter)
                        .offset(x: rightSide
                                ? diameter * 0.40 : -diameter * 0.40)
                    VStack(spacing: 4) {
                        Image(systemName: rightSide
                              ? "forward.fill" : "backward.fill")
                            .font(.title3)
                        Text(text)
                            .font(.subheadline.bold())
                    }
                    .foregroundColor(.white)
                }
                .frame(width: diameter * 0.42)
                .clipped()
                if !rightSide { Spacer() }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .allowsHitTesting(false)
    }
}

/// 長押し2倍速の表示（公式方式: 上部中央のピル）
struct BoostPillView: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("2x")
                .font(.caption.bold())
            Image(systemName: "forward.fill")
                .font(.caption2)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .ytGlassCapsule()
        .allowsHitTesting(false)
    }
}

/// 中央の再生/一時停止ボタン（公式のタッチ感覚）。
/// Buttonは指を離した時に発火して遅く感じるため、指を置いた瞬間に
/// 反応し、押し込みで縮むフィードバックを返す。判定はアイコンより
/// 一回りだけ広く取り、周囲のタップを拾いすぎないようにする。
struct CenterPlayButton: View {
    let isPlaying: Bool
    /// 終了後は三角（再生）ではなく「もう一度見る」の記号にする
    var isEnded: Bool = false
    var size: CGFloat = 48
    var action: () -> Void
    @State private var pressed = false

    var body: some View {
        Image(systemName: isEnded
              ? "arrow.counterclockwise"
              : isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: size))
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.4), radius: 6)
            .frame(width: size + 24, height: size + 24)
            .contentShape(Rectangle())
            .scaleEffect(pressed ? 0.88 : 1.0)
            .opacity(pressed ? 0.75 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.6),
                       value: pressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        action()
                    }
                    .onEnded { _ in
                        pressed = false
                    }
            )
    }
}

/// インライン／横全画面共通の単一プレーヤー＋コントロール
/// （公式寄せ：中央再生、右上設定、下部シーク＋全画面）。
/// 枠の大きさ・位置は親（VideoView）が決め、全画面時は同じ
/// ビュー／AVPlayerLayerのまま枠を画面いっぱいへ広げる。
/// コントロール配置と縦ドラッグの意味だけモードで切り替えるため、
/// 回転でレイヤーが張り替わらず映像が途切れない
struct PlayerView: View {
    @ObservedObject var controller: PlayerController
    /// ミニプレーヤー遷移の進行度（セッション全体ではなく
    /// これだけを購読し、ドラッグ中の再評価をプレーヤーに閉じる）
    @ObservedObject var transition: PageTransitionState
    /// 全画面プル・その他の動画欄の指追従量（セッション全体ではなく
    /// これだけを購読し、ドラッグ中の再評価をプレーヤーに閉じる）
    @ObservedObject var fullscreenTransition: FullscreenTransitionState
    var onMinimize: (() -> Void)? = nil
    var danmakuEnabled: Binding<Bool>? = nil
    /// インターフェース自体が横向きか（全画面コントロールの
    /// セーフエリア回避に使う）
    var interfaceLandscape: Bool = false

    // 再生開始時はコントロールを出さない（公式方式。タップで表示）
    @State private var showControls = false
    @State private var controlsHideTask: Task<Void, Never>? = nil
    @State private var isScrubbing = false
    /// ドラッグ中位置。@Stateで参照だけ保持し購読しない
    /// （購読するとドラッグのたびにプレーヤー全体が再評価
    /// される。購読するのはシークバーと時間表示だけ）
    @State private var scrubState = ScrubState()
    /// 全画面プルの進行度 0〜1（指追従）
    @State private var fullscreenPull: CGFloat = 0
    /// 縦画面プルの方向固定（公式方式）：一度のタッチで
    /// 拡大（上プル）かミニプレーヤー化（下プル）のどちらか
    /// しかできない。指を戻せば元の位置までは戻せるが、
    /// 原点を越えて反対側の動作には移らない
    @State private var portraitDragDirection: CGFloat = 0
    @State private var showSettings = false
    @State private var seekIndicator: String? = nil
    @State private var seekIndicatorRight = true
    @State private var isBoosting = false
    @State private var zoomed = false
    @State private var playerLayer: AVPlayerLayer?
    /// 上プルで出す「その他の動画」欄（横全画面、公式方式）
    @State private var showUpNext = false
    /// 欄のドラッグが始まったか（縦判定を一度で固定し、
    /// 指のぶれで追従が止まらないようにする）
    @State private var upNextDragActive = false
    /// 横全画面プルの方向固定（公式方式）：一度のタッチで
    /// 画面回転（下プル解除）かその他の動画表示（上プル）の
    /// どちらかしかできない。指を戻せば元の位置までは戻せるが、
    /// 原点を越えて反対側の動作には移らない
    @State private var fullscreenDragDirection: CGFloat = 0
    /// その他の動画欄のチップ選択（すべて／おすすめ）
    @State private var upNextChip = 0
    /// その他の動画カード「…」メニューの再生リスト保存先
    @State private var upNextSaveTarget: VideoItem?
    /// 「…」メニューの保存結果表示（無反応に見えないように）
    @State private var upNextNotice: String?
    @State private var upNextNoticeTask: Task<Void, Never>?
    /// 欄を開き切るまでのドラッグ量。欄自体は画面全面に
    /// 半透明で重なるため、これは表示量の基準値
    private let upNextPanelHeight: CGFloat = 240
    /// 横→縦の遷移でインライン配置に戻った直後、シークバーが
    /// いきなり現れないようフェードインさせるための不透明度
    @State private var seekBarOpacity: Double = 1
    /// 公式埋め込み確認の回答。動画ID＋エラー文をキーにし、
    /// 同じエラーでは再表示せず、別の動画・別のエラーでは
    /// 改めて確認する
    @State private var embedApprovedKey: String? = nil
    @State private var embedDeclinedKey: String? = nil
    @EnvironmentObject private var session: PlaybackSession

    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// 方向固定を適用した実効ドラッグ量（下方向が正）。
    /// 最初の方向を固定し、その方向側の量だけを返す。
    /// 指を戻せば原点（0）までは戻れるが、原点を越えて
    /// 反対側へは行けない（公式方式）
    private func lockedPortraitDrag(_ down: CGFloat) -> CGFloat {
        if portraitDragDirection == 0 {
            guard abs(down) > 4 else { return 0 }
            portraitDragDirection = down > 0 ? 1 : -1
        }
        return portraitDragDirection > 0
            ? max(down, 0)
            : min(down, 0)
    }

    private func resetPortraitDragLock() {
        portraitDragDirection = 0
    }

    /// 横全画面モードか（遷移中含む）。コントロール配置と
    /// 縦ドラッグの意味の切り替えに使う
    private var isFullscreenMode: Bool { session.isFullscreen }

    /// 公式埋め込み確認のキー（動画ID＋エラー文）。
    /// エラーが無い、または動画が特定できない時はnil
    private var embedConfirmationKey: String? {
        guard let error = controller.errorMessage,
              let videoID = controller.currentVideoID else { return nil }
        return videoID + "\n" + error
    }

    /// 確認ダイアログを出すか（未回答のエラーだけ）
    private var showsEmbedConfirmation: Bool {
        guard let key = embedConfirmationKey else { return false }
        return embedApprovedKey != key && embedDeclinedKey != key
    }

    /// 公式埋め込みを実際に表示してよいか（「再生」選択後だけ）
    private var showsEmbedPlayer: Bool {
        guard let key = embedConfirmationKey else { return false }
        return embedApprovedKey == key
    }

    /// 方向固定を適用した横全画面の実効ドラッグ量（下方向が正）
    private func lockedFullscreenDrag(_ down: CGFloat) -> CGFloat {
        if fullscreenDragDirection == 0 {
            guard abs(down) > 4 else { return 0 }
            fullscreenDragDirection = down > 0 ? 1 : -1
        }
        return fullscreenDragDirection > 0
            ? max(down, 0)
            : min(down, 0)
    }

    private func resetFullscreenDragLock() {
        fullscreenDragDirection = 0
    }

    /// 横全画面プル中のオーバーレイ不透明度。横はシークバーも
    /// プレーヤーの中にあるため一緒に消す（縦は枠下端に残す）
    private var fullscreenOverlayPullOpacity: Double {
        let pullPoints = max(abs(fullscreenTransition.dragOffset),
                             fullscreenTransition.upNextReveal)
        return Double(max(0, 1 - pullPoints / 40))
    }

    private var fullscreenControlsOpacity: Double {
        showControls ? fullscreenOverlayPullOpacity : 0
    }

    var body: some View {
        ZStack {
            Color.black
            // 読み込み中はサムネイルを表示したまま繋ぐ
            // （初回フレーム待ちで黒くならない。映像と同じ16:9の
            // 範囲に収める。枠全体に広げると黒帯部分にサムネイルが
            // はみ出して見える）。
            // 最小化の進行度では敷かない：再生中のレイヤーは
            // フレームを持ち続けるため不要で、敷くと16:9でない
            // 動画の黒帯部分にサムネイルが入り、差し替え後に
            // 下敷きが外れた瞬間に上下の黒帯が一瞬目立っていた。
            // 回転ではレイヤーを張り替えないため、遷移用の
            // 静止画・サムネイルの繋ぎは不要
            if !controller.playbackStarted
                || transition.openProgress < 1,
               let thumb = session.currentThumbnailURL {
                thumbnailUnderlay(thumb)
            }
            PlayerLayerView(player: controller.player, zoomed: zoomed) { layer in
                playerLayer = layer
                session.registerPiPLayer(layer)
            }

            // ジェスチャーはボタンより下のレイヤー（ボタンが確実に押せる）
            PlayerGestureLayer(
                controller: controller,
                isScrubbing: isScrubbing,
                zoomed: $zoomed,
                seekIndicator: $seekIndicator,
                seekIndicatorRight: $seekIndicatorRight,
                isBoosting: $isBoosting,
                controlsVisible: showControls,
                tapsEnabled: session.presentedVideo != nil
                    && !session.isMinimizing
                    && transition.pageDragProgress == 0,
                onShowControls: { setControls(true) },
                onHideControls: { setControls(false) },
                onVerticalDragChanged: { rawHeight in
                    if isFullscreenMode {
                        fullscreenDragChanged(rawHeight)
                        return
                    }
                    // 方向固定（公式方式）：一度のタッチで拡大か
                    // ミニプレーヤー化のどちらかだけ。指を戻せば
                    // 原点までは戻れるが、反対側には移らない
                    let height = lockedPortraitDrag(rawHeight)
                    if height > 0 {
                        // 下ドラッグ: ミニプレーヤーへ指追従で縮小
                        fullscreenPull = 0
                        transition.pageDragProgress = min(height / 460, 1)
                    } else {
                        // 上プル: 全画面へ。本家は下端を変えずに
                        // 上と左右へサイズが大きくなる（下端固定で拡大）。
                        // 全画面側も開始位置・大きさを合わせて繋ぐため、
                        // 切り替え瞬間に一回小さく見えない
                        transition.pageDragProgress = 0
                        // 線形＋上限で硬く止まる形だと拡大が硬く感じるため、
                        // 判定距離10pt分を引いて0から始め、引くほど
                        // 緩やかになる指数カーブ（ゴムバンド）にする。
                        // 上限1には漸近するだけで硬い停止が無い
                        let pullDistance = max(-height - 10, 0)
                        fullscreenPull = 1 - exp(-pullDistance / 95)
                    }
                },
                onVerticalDragEnded: { rawHeight, rawPredicted in
                    if isFullscreenMode {
                        fullscreenDragEnded(rawHeight, rawPredicted)
                        return
                    }
                    // 判定も方向固定後の実効量で行う（原点まで
                    // 戻して離せばキャンセルになる）。予測量も
                    // 固定した方向側だけを渡し、原点へ戻す勢いで
                    // 反対側の動作が発火しないようにする
                    let height = lockedPortraitDrag(rawHeight)
                    let direction = portraitDragDirection
                    resetPortraitDragLock()
                    let predicted = direction > 0
                        ? max(rawPredicted, 0)
                        : direction < 0
                            ? min(rawPredicted, 0)
                            : rawPredicted
                    if height > 0 {
                        if height > 110 || predicted > 320 {
                            onMinimize?()
                        } else {
                            withAnimation(.spring(response: 0.38,
                                                  dampingFraction: 0.86)) {
                                transition.pageDragProgress = 0
                            }
                        }
                    } else if height < 0 {
                        if height < -80 || predicted < -300 {
                            // プルで上がった位置からそのまま横全画面へ
                            session.enterFullscreen(fromPull: fullscreenPull)
                            // 全画面オーバーレイの裏で縮むアニメーションが
                            // 見えないよう、リセットは即時反映する
                            withTransaction(Transaction(
                                animation: nil)) {
                                fullscreenPull = 0
                            }
                        } else {
                            withAnimation(.spring(response: 0.38,
                                                  dampingFraction: 0.86)) {
                                fullscreenPull = 0
                            }
                        }
                    } else if predicted > 320 {
                        // 移動量は小さいが下向きの勢いが強い
                        onMinimize?()
                    } else if predicted < -300 {
                        session.enterFullscreen(fromPull: fullscreenPull)
                        withTransaction(Transaction(
                            animation: nil)) {
                            fullscreenPull = 0
                        }
                    } else {
                        // 原点まで戻して離した（キャンセル）。
                        // 拡大・縮小のどちらも元の位置へ戻す
                        withAnimation(.spring(response: 0.38,
                                              dampingFraction: 0.86)) {
                            transition.pageDragProgress = 0
                            fullscreenPull = 0
                        }
                    }
                }
            )
            // コントロール表示中は下部の時間・矢印列＋枠沿いシークバー帯を
            // ジェスチャー層から外し、ボタン等が確実に押せるようにする
            .padding(.bottom, showControls
                     ? (isFullscreenMode ? 56 : 54) : 0)

            if session.danmakuOn {
                DanmakuOverlayView(danmaku: session.danmaku,
                                   player: controller,
                                   clock: controller.clock)
                    .allowsHitTesting(false)
            }

            if controller.isBuffering {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
            }

            // SponsorBlockスキップ通知（インラインのみ）
            if !isFullscreenMode, let notice = controller.skipNotice {
                VStack {
                    HStack {
                        Text(notice)
                            .font(.caption.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .ytGlassRounded(14,
                                fallback: Color.black.opacity(0.7))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(10)
                .allowsHitTesting(false)
            }

            // 字幕
            if let caption = controller.currentCaption {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(isFullscreenMode
                              ? .headline.bold() : .subheadline.bold())
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, isFullscreenMode ? 10 : 8)
                        .padding(.vertical, isFullscreenMode ? 4 : 3)
                        .background(Color.black.opacity(0.75))
                        .cornerRadius(4)
                        .padding(.horizontal, isFullscreenMode ? 32 : 16)
                        .padding(.bottom, showControls
                                 ? (isFullscreenMode ? 56 : 62)
                                 : (isFullscreenMode ? 16 : 12))
                }
                .allowsHitTesting(false)
            }

            // プレミア待機画面（インラインのみ）
            if !isFullscreenMode, controller.isUpcoming {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.largeTitle)
                    Text(verbatim: L("プレミア公開はまだ始まっていません"))
                        .font(.subheadline.bold())
                    if let date = controller.premiereDate {
                        Text(verbatim: Lf("開始予定: %@", "\(date.formatted(date: .abbreviated, time: .shortened))"))
                            .font(.footnote)
                    }
                }
                .foregroundColor(.white)
                .padding()
            }

            if showsEmbedPlayer, let videoID = controller.currentVideoID {
                // ストリーム解決に全滅した時の最終フォールバック。
                // 公式埋め込みへ勝手に切り替えず、確認ダイアログで
                // 「再生」を選んだ場合だけ表示する（エラー文は
                // プレーヤー上に被せず、歯車メニュー内に表示する）
                EmbedPlayerView(videoID: videoID)
            }

            // シークバーはコントロール表示状態によらず同じものを
            // 常駐させる。非表示時は細い進行線、表示時はシークバーと
            // 別物に差し替えていたため、表示/非表示のたびに
            // 点滅して見えていた。フェードするのはシークバー以外
            if controller.errorMessage == nil {
                if isFullscreenMode {
                    fullscreenControlsOverlay
                } else {
                    inlineControlsOverlay
                }
            } else {
                // エラー時はコントロールを出さないが、エラー文の
                // 置き場所である歯車メニューだけは開けるようにする
                VStack {
                    HStack {
                        Spacer()
                        settingsMenu
                    }
                    Spacer()
                }
                .font(.title3)
                .padding(.horizontal, 6)
                .padding(.top, 2)
            }

            // 横全画面の「その他の動画」欄・保存結果・設定パネル。
            // 映像レイヤーは共通のまま、オーバーレイだけ重ねる
            // 上プルで出る「その他の動画」欄（公式方式）。
            // 映像の上に半透明の暗い幕が全面に重なり、左上に
            // 「その他の動画」、右上に×、チップ（すべて／おすすめ）、
            // 大きなカードの横スクロールが並ぶ。映像は縮めず
            // 幕の後ろに透けて見える
            if isFullscreenMode, showUpNext || fullscreenTransition.upNextReveal > 0 {
                GeometryReader { geo in
                    let fraction = min(max(
                        fullscreenTransition.upNextReveal / upNextPanelHeight, 0), 1)
                    ZStack {
                        // 半透明の暗い幕（表示量で濃くなる）。
                        // 欄外タップで閉じる
                        Color.black
                            .opacity(0.62 * Double(fraction))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(.spring(response: 0.38,
                                                      dampingFraction: 0.86)) {
                                    showUpNext = false
                                    fullscreenTransition.upNextReveal = 0
                                }
                            }
                        upNextPanel(size: geo.size)
                            // 指追従で下から上がってくる
                            .offset(y: (1 - fraction) * geo.size.height * 0.55)
                            .opacity(Double(min(fraction * 1.6, 1)))
                    }
                    .frame(width: geo.size.width,
                           height: geo.size.height)
                    // プルダウンでも閉じる。欄が画面全体を覆うため
                    // 下のジェスチャー層には届かず、ここで直接受ける
                    // （横スクロールと競合しないよう縦方向が
                    // 支配的な時だけ追従。方向固定で、指を戻せば
                    // 開いた位置までは戻れるが反対側へは行けない）
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                let down = value.translation.height
                                if !upNextDragActive {
                                    guard abs(down)
                                            > abs(value.translation.width)
                                    else { return }
                                    upNextDragActive = true
                                }
                                let locked = lockedFullscreenDrag(down)
                                fullscreenTransition.upNextReveal = min(
                                    max(upNextPanelHeight - max(locked, 0), 0),
                                    upNextPanelHeight)
                            }
                            .onEnded { value in
                                guard upNextDragActive else { return }
                                upNextDragActive = false
                                let locked = lockedFullscreenDrag(
                                    value.translation.height)
                                let direction = fullscreenDragDirection
                                resetFullscreenDragLock()
                                let close = locked > 60
                                    || (direction > 0
                                        && value.predictedEndTranslation.height
                                            > 260)
                                withAnimation(.spring(response: 0.38,
                                                      dampingFraction: 0.86)) {
                                    showUpNext = !close
                                    fullscreenTransition.upNextReveal = close
                                        ? 0 : upNextPanelHeight
                                }
                            }
                    )
                }
                .ignoresSafeArea()
            }
            // その他の動画「…」メニューの保存結果
            if isFullscreenMode, let upNextNotice {
                VStack {
                    Spacer()
                    Text(upNextNotice)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.8))
                        .cornerRadius(10)
                        .padding(.bottom, 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // 横全画面の設定はシートではなく右側パネル
            // （横向きのまま表示される。公式の全画面設定に寄せた形。
            // インラインでは下のfullScreenCoverボトムパネルを使う）
            if isFullscreenMode, showSettings {
                // 暗幕はフェードのみ、パネルだけ右からスライド
                // （一体でスライドさせると黒幕が画面を横切って見える）
                ZStack {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showSettings = false
                            }
                        }
                        .transition(.opacity)
                    HStack(spacing: 0) {
                        Spacer()
                        PlayerSettingsSheet(controller: controller,
                                            danmakuEnabled: $session.danmakuOn) {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showSettings = false
                            }
                        }
                        .frame(width: 380)
                        .frame(maxHeight: .infinity)
                        // セーフエリア分だけ内容を内側へ寄せ、
                        // 背景は上下・右の画面端まで伸ばす
                        // （端が空いて見えないように）
                        .padding(.trailing,
                                 interfaceLandscape ? windowSafeInsets.right : 0)
                        .padding(.top,
                                 interfaceLandscape ? windowSafeInsets.top : 0)
                        .padding(.bottom,
                                 interfaceLandscape ? windowSafeInsets.bottom : 0)
                        .background(YTColor.background)
                    }
                    .ignoresSafeArea()
                    .transition(.move(edge: .trailing))
                }
            }

            // 最小化遷移の後半からミニプレーヤーのボタン（再生／閉じる）を
            // 先に出す。差し替え完了まで待つと、着地してからボタンが
            // 遅れて現れて切り替わりが遅く感じられるため。
            // プレーヤー自体が縮小中なので、ボタンは逆倍率で等倍に戻し、
            // 差し替え先のミニプレーヤーと大きさ・位置を一致させる
            // ミニプレーヤーを重ねて表示した後（miniRevealed）は
            // こちらを消す。残すとミニ側ボタンと二重に重なって
            // 背景が濃くなり、動画ページ除去で戻る分だけ
            // 灰色が一瞬変わって見えていた
            if !isFullscreenMode, session.isMinimizing,
               !session.miniRevealed {
                let appear = min(max(
                    (transition.pageDragProgress - 0.45) / 0.3, 0), 1)
                // 背景は着地先のミニ側ボタンと全く同じガラス円にする。
                // 以前は遷移中だけ半透明黒円（負荷対策）だったが、
                // 差し替えの瞬間に背景の灰色が変わって見えていた。
                // ガラスになるのは遷移後半の短時間だけで、着地後は
                // 従来通りミニ側のガラスが残る
                HStack {
                    Image(systemName: controller.isPlaying
                          ? "pause.fill" : "play.fill")
                        .font(.footnote)
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .ytGlassCircle()
                        .scaleEffect(1 / playerScale, anchor: .topLeading)
                    Spacer()
                    Image(systemName: "xmark")
                        .font(.footnote.bold())
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .ytGlassCircle()
                        .scaleEffect(1 / playerScale, anchor: .topTrailing)
                }
                .padding(6 / playerScale)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .top)
                .opacity(Double(appear))
                .allowsHitTesting(false)
            }
        }
        // 枠の大きさは親が決める（インライン16:9／全画面は全面）。
        // 同じビューのまま枠だけ広げるため回転で跳ばない
        .contentShape(Rectangle())
        // 最小化開始後は展開時のジェスチャー層・コントロールを
        // 受け付けない。動画ページは除去遷移中も階層に残る場合が
        // あり、見た目はミニプレーヤーでも不可視の動画ページ側が
        // 画面上部のダブルタップ（±10秒）等を拾っていた。
        // 指追従ドラッグ中はisMinimizingがまだfalseのため、
        // 最小化ドラッグ自体は途中で切れない
        .allowsHitTesting(session.presentedVideo != nil
                          && !session.isMinimizing)
        // 指追従遷移: 下ドラッグで縮小して下がり、上プルでは
        // 下端固定で上と左右へ拡大する（公式方式）。
        // clipShapeは必ずscale/offsetより前に付ける：後ろに付けると
        // クリップ範囲が移動前のレイアウト枠（画面上部の16:9）に固定され、
        // 下がったプレーヤーが枠の外で切り取られて、フェード中の
        // コンテンツに隠れたように見えていた
        // 角丸はミニプレーヤーの12に一致させる（着地で枠が跳ばない）。
        // クリップは縮小前の座標系なので、倍率で割って見た目の
        // 角丸が進行度×12になるようにする（割らないと着地時点で
        // 見た目約7ptからミニの12ptへ急に丸くなっていた）
        // 縦画面のシーク中は、枠下端に固定したバーのつまみ下半分
        // （4.5pt）が枠からはみ出すため、クリップ範囲だけを
        // 広げてつまみ全体を見せる（バー自体は動かさない）
        .clipShape(RoundedRectangle(
            cornerRadius: dragProgress * 12 / max(playerScale, 0.01))
            .inset(by: isScrubbing && !isFullscreenMode ? -4.5 : 0))
        // ミニプレーヤーの白い縁取りも進行度で育てて繋げる
        // （差し替えの瞬間に縁取りが急に現れないようにする。
        // 線幅は縮小前の座標系なので倍率で割る）
        .overlay {
            RoundedRectangle(
                cornerRadius: dragProgress * 12 / max(playerScale, 0.01))
                .stroke(Color.white.opacity(0.18 * Double(dragProgress)),
                        lineWidth: 1 / max(playerScale, 0.01))
                .allowsHitTesting(false)
        }
        // 縁の影は付けない（凌指示）。影生成の負荷も無くなる
        // 最小化は上端基準で縮小、上プル拡大は下端基準
        // （下は変えずに上と左右が大きくなる、公式方式）
        .scaleEffect(playerScale,
                     anchor: dragProgress > 0 ? .top : .bottom)
        .offset(x: playerOffsetX, y: playerOffsetY)
        // 上プル拡大は指に素早く付いてくるよう補間はごく短くする。
        // responseが長いと拡大が指から遅れて硬く感じる
        .animation(.interactiveSpring(response: 0.07,
                                      dampingFraction: 0.95),
                   value: fullscreenPull)
        .overlay(alignment: .top) {
            if isBoosting {
                BoostPillView()
                    .padding(.top, isFullscreenMode ? 16 : 8)
            }
        }
        .overlay {
            if let seekIndicator {
                SeekRippleView(text: seekIndicator,
                               rightSide: seekIndicatorRight)
                    .transition(.opacity)
            }
        }
        // 公式埋め込み前の確認（プレーヤー中央）。
        // キャンセル時は埋め込みを出さず、歯車からエラー文の
        // 確認・再読み込みができる状態のままにする
        .overlay {
            if showsEmbedConfirmation, let key = embedConfirmationKey {
                ZStack {
                    Color.black.opacity(0.45)
                    VStack(spacing: 8) {
                        Text(verbatim: L("再生できませんでした"))
                            .font(.headline)
                        Text(verbatim: L("公式プレーヤーで再生しますか？"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        HStack(spacing: 28) {
                            Button {
                                embedDeclinedKey = key
                            } label: {
                                Text(verbatim: L("キャンセル"))
                            }
                            Button {
                                embedApprovedKey = key
                            } label: {
                                Text(verbatim: L("再生"))
                                    .fontWeight(.semibold)
                            }
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 32)
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: seekIndicator)
        // iOS 26の部分シートは左右・下に余白が空く浮遊形で、
        // 端まで広げる公開APIが無いため、自前ボトムパネルにする
        // （公式の歯車メニュー同様、画面端まで届く形）
        .fullScreenCover(isPresented: Binding(
            get: { showSettings && !session.isFullscreen },
            set: { showSettings = $0 }
        )) {
            PlayerSettingsBottomPanel(controller: controller,
                                      danmakuEnabled: danmakuEnabled) {
                showSettings = false
            }
            .presentationBackground(.clear)
        }
        // 横全画面⇄縦画面の遷移時はオーバーレイを閉じる
        .onChange(of: session.fullscreenTransitionCounter) { _, counter in
            controlsHideTask?.cancel()
            if showControls { setControls(false) }
            // 横→縦では、オーバーレイ除去の瞬間にシークバーが
            // ぱっと現れないよう一旦消しておき、除去後に
            // フェードインさせる。縦→横では通常表示のまま
            if session.fullscreenExiting {
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) { seekBarOpacity = 0 }
            } else {
                seekBarOpacity = 1
            }
            // 回転と一緒にその他の動画欄も閉じる
            showUpNext = false
        }
        // 横→縦の遷移完了（インライン配置へ復帰）でシークバーを
        // フェードインさせる。映像レイヤーは共通のため、
        // 静止画などの繋ぎは不要
        .onChange(of: session.isFullscreen) { _, fullscreen in
            if !fullscreen {
                showUpNext = false
                fullscreenTransition.upNextReveal = 0
                if seekBarOpacity < 1 {
                    withAnimation(.easeOut(duration: 0.3)) {
                        seekBarOpacity = 1
                    }
                }
            }
        }
        // その他の動画カード「…」→「再生リストに保存」
        .sheet(item: $upNextSaveTarget) { target in
            SaveToPlaylistSheet(video: target)
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    /// サムネイル下敷き（映像の実アスペクト比の範囲に収める。
    /// 枠全体に広げると、正方形アートワーク等の16:9でない
    /// 動画では黒帯部分にサムネイルの補完色がはみ出して見え、
    /// 下敷きが外れた瞬間に黒へ戻っていた。実寸未取得の
    /// 読み込み初期だけ16:9扱い。ズーム時は映像が枠全面に
    /// 広がるため下敷きも全面）。
    /// フェードインさせない：挿入時に薄く出ると、その間だけ
    /// 下の黒が見えて点滅になる
    private func thumbnailUnderlay(_ thumb: URL) -> some View {
        GeometryReader { geo in
            let aspect = zoomed
                ? geo.size.width / max(geo.size.height, 1)
                : (controller.videoAspectRatio ?? 16.0 / 9.0)
            let width = min(geo.size.width,
                            geo.size.height * aspect)
            CachedImage(url: thumb, usesCachedImageOnly: true,
                        fadesIn: false)
                .frame(width: width, height: width / aspect)
                .clipped()
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
        }
        .transition(.opacity)
    }

    /// ミニプレーヤーの寸法（幅240の16:9。プログレス線は映像下端内側）
    private var miniSize: CGSize { CGSize(width: 240, height: 240 * 9.0 / 16.0) }

    /// 遷移進行度（スプリングの行き過ぎで1を超えても
    /// 着地位置より下＝タブバーへ侵入しないよう丸める）
    private var dragProgress: CGFloat {
        min(max(transition.pageDragProgress, 0), 1)
    }

    private var playerScale: CGFloat {
        // 進行度1でちょうどミニプレーヤー幅になる倍率まで縮小する。
        // 上プル（全画面）では下端固定で拡大する（公式方式：
        // 下は変えずに上と左右に大きくなる）。倍率はRootViewの
        // 全画面オーバーレイ開始倍率と揃え、切り替えで跳ばない
        if dragProgress > 0 {
            let screenW = UIScreen.main.bounds.width
            let target = miniSize.width / screenW
            return CGFloat(1.0) - dragProgress * (1.0 - target)
        }
        return 1.0 + fullscreenPull * 0.27
    }

    /// 進行度1でプレーヤーがミニプレーヤーの位置（右下・タブバー上）に
    /// 正確に重なるオフセット。途中で隠れたり、着地で跳んだりしない。
    private var playerOffsetX: CGFloat {
        let screenW = UIScreen.main.bounds.width
        // 実測した定位置を優先（計算値だとタブバー高さ分ずれる）
        let restingCenterX = session.miniRestingFrame.width > 0
            ? session.miniRestingFrame.midX
            : screenW - 10 - miniSize.width / 2
        let miniCenterX = restingCenterX + transition.miniBaseOffset.width
        return dragProgress * (miniCenterX - screenW / 2)
    }

    private var playerOffsetY: CGFloat {
        let screen = UIScreen.main.bounds
        let safe = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
        // scaleEffect(anchor:.top)なので上端基準。定位置は
        // RootViewの実測フレームを使う（計算値の58pt固定だと
        // 自前タブバー分だけ着地が下へずれ、タブバーに侵入して
        // 差し替えで上へ戻っていた）
        let restingTop = session.miniRestingFrame.height > 0
            ? session.miniRestingFrame.minY
            : screen.height - safe.bottom - 58 - miniSize.height
        let miniTop = restingTop + transition.miniBaseOffset.height
        let startTop = safe.top
        // 上プル拡大は下端固定のscaleEffectで上端が上がるため、
        // オフセットでは動かさない（下端が定位置からずれない）
        return dragProgress * (miniTop - startTop)
    }

    private func setControls(_ visible: Bool) {
        // 表示は速く（タップ即時）、非表示は少し緩やかに（公式方式。
        // 横全画面の表示は従来通り少しだけ緩やかにする）
        withAnimation(.easeInOut(duration: visible
                                 ? (isFullscreenMode ? 0.15 : 0.12)
                                 : 0.08)) {
            showControls = visible
        }
        scheduleControlsHide()
    }

    /// 表示中コントロールは再生中なら2秒で自動非表示（公式方式）
    private var windowSafeInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
    }

    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard showControls else { return }
        controlsHideTask = Task {
            // 自動非表示は2秒（3秒だとタッチしてから閉じるまで遅く感じる）
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, controller.isPlaying,
                  !isScrubbing, !showSettings else { return }
            withAnimation(.easeInOut(duration: 0.08)) {
                showControls = false
            }
        }
    }

    /// プル中のオーバーレイ（シークバー以外）不透明度。
    /// プルし始めたらフェードで消え、キャンセルで戻ったら
    /// 再び出す（進行度から求めるので戻りアニメーションにも
    /// そのまま追従する）
    private var inlineOverlayPullOpacity: Double {
        // 進行度を指の移動量（pt）に戻して上下プルで揃える。
        // 上プルの判定距離10ptは含めない：含めるとプルしていない
        // 時でも移動量10pt扱いになり、不透明度が0.75に張り付いて
        // ボタンの判定まで無効になっていた
        let upPullPoints = fullscreenPull > 0
            ? -log(max(1 - fullscreenPull, 0.001)) * 95 : 0
        let pullPoints = max(transition.pageDragProgress * 460,
                             upPullPoints)
        return Double(max(0, 1 - pullPoints / 40))
    }

    /// 上プル拡大中のシークバー不透明度。拡大に追従して
    /// 横に伸びて見えないよう、他のオーバーレイと同じく
    /// プル量に応じてフェードで消す（下プル最小化では残す）
    private var seekBarPullOpacity: Double {
        guard fullscreenPull > 0 else { return 1 }
        let pullPoints = -log(max(1 - fullscreenPull, 0.001)) * 95
        return Double(max(0, 1 - pullPoints / 40))
    }

    /// 上プル拡大の逆倍率。プレーヤー全体の拡大にシークバーが
    /// 含まれると横幅・太さが一緒に伸びてついてくるため、
    /// シークバーだけ下端基準で逆倍率を掛け、元の枠下端の
    /// 位置・大きさに留めたままフェードさせる
    private var seekBarCounterScale: CGFloat {
        fullscreenPull > 0 ? 1 / playerScale : 1
    }

    /// シークバー以外のオーバーレイ不透明度。表示/非表示の
    /// フェードに加え、プル中もフェードで消える
    private var inlineControlsOpacity: Double {
        showControls ? inlineOverlayPullOpacity : 0
    }

    private var inlineControlsOverlay: some View {
        ZStack {
            // 背景はタップを通す（下のジェスチャーレイヤーが受ける）
            Color.black.opacity(0.3)
                .opacity(inlineControlsOpacity)
                .allowsHitTesting(false)

            // 中央: 再生・一時停止のみ（公式方式。±10秒はダブルタップ）
            // 終了後は関連動画カードは出さず、この中央ボタンが
            // 「もう一度見る」の記号になって残るだけにする
            // （コントロール非表示中でも記号だけは出す）
            CenterPlayButton(isPlaying: controller.isPlaying,
                             isEnded: controller.ended, size: 48) {
                controller.togglePlayPause()
                scheduleControlsHide()
            }
            .opacity(controller.ended
                     ? inlineOverlayPullOpacity
                     : inlineControlsOpacity)
            .allowsHitTesting((showControls || controller.ended)
                              && inlineOverlayPullOpacity >= 1)

            // spacing 0：下端のシークバーが枠から浮かないように
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    if let onMinimize {
                        Button(action: onMinimize) {
                            Image(systemName: "chevron.down")
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                                .ytGlassCircleOnly()
                                .contentShape(Rectangle())
                        }
                    }
                    Spacer()
                    settingsMenu
                }
                .font(.title3)
                .padding(.horizontal, 6)
                .padding(.top, 2)

                Spacer()

                CurrentChapterLabelView(controller: controller,
                                        clock: controller.clock)
                // 公式方式: 時間は左下、全画面矢印は右下。
                // シークバーはこの列の中ではなく、枠の下端に沿わせて
                // 全幅で置く（列と重ならないよう下に分ける）
                HStack(spacing: 8) {
                    PlaybackTimeLabelView(controller: controller,
                                          clock: controller.clock,
                                          scrubState: scrubState,
                                          isScrubbing: isScrubbing,
                                          isLive: session.currentVideo?.isLive ?? false)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .ytGlassCapsule()
                    Spacer()
                    Button {
                        session.enterFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .foregroundColor(.white)
                            .font(.footnote)
                            .frame(width: 44, height: 36)
                            .ytGlassCircleOnly(
                                fallback: Color.black.opacity(0.65))
                            .contentShape(Rectangle())
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 2)
                // 時間・矢印の列をもう少し下へ（シークバー帯の上部に
                // 少し重ねる。矢印の判定は十分残る）
                .offset(y: 6)
                // シークバーの置き場所（実体は下の常駐レイヤー）。
                // 高さを確保して時間・矢印の列の位置を変えない
                Color.clear.frame(height: 18)
            }
            .opacity(inlineControlsOpacity)
            .allowsHitTesting(showControls && inlineOverlayPullOpacity >= 1)

            // 常駐シークバー：表示/非表示では消えないが、上プル
            // 拡大中は拡大についていかないよう、元の枠下端の
            // 位置・大きさに留めたままフェードで消す。
            // 操作はコントロール表示中だけ
            VStack(spacing: 0) {
                Spacer()
                ObservedSeekBarView(controller: controller,
                                    clock: controller.clock,
                                    scrubState: scrubState,
                                    isScrubbing: $isScrubbing,
                                    flushBottom: true) { target in
                    controller.seek(to: target)
                    scheduleControlsHide()
                } onScrubStart: {
                    // オーバーレイ非表示中でもシークバーは反応させる。
                    // 掴んだらコントロールも出して位置を見せる
                    if !showControls { setControls(true) }
                }
            }
            .scaleEffect(seekBarCounterScale, anchor: .bottom)
            .opacity(controller.duration > 0
                     ? seekBarOpacity * seekBarPullOpacity : 0)
            // 非表示中も細い進行線は見えているため、掴めばシークできる
            .allowsHitTesting(inlineOverlayPullOpacity >= 1)
        }
    }

    /// 横全画面の縦ドラッグ追従：下プルで垂直に下がり離すと
    /// 回転して縦に戻る、上プルで「その他の動画」欄が出る。
    /// 方向固定で一度のタッチではどちらかだけ（公式方式）
    private func fullscreenDragChanged(_ rawDown: CGFloat) {
        let down = lockedFullscreenDrag(rawDown)
        if showUpNext {
            // 欄表示中：下プルで閉じる方向にだけ追従
            fullscreenTransition.upNextReveal = min(
                max(upNextPanelHeight - max(down, 0), 0),
                upNextPanelHeight)
            session.updateFullscreenDrag(downAmount: 0)
        } else if down < 0 {
            // 上プル：「その他の動画」欄が指追従で出る
            fullscreenTransition.upNextReveal = min(-down, upNextPanelHeight)
            session.updateFullscreenDrag(downAmount: 0)
        } else {
            // 下プルで垂直に下がり、離すと回転して縦に戻る
            fullscreenTransition.upNextReveal = 0
            session.updateFullscreenDrag(downAmount: down)
        }
    }

    private func fullscreenDragEnded(_ rawDown: CGFloat,
                                     _ predicted: CGFloat) {
        // 判定も方向固定後の実効量で行う（原点まで
        // 戻して離せばキャンセルになる）
        let down = lockedFullscreenDrag(rawDown)
        let direction = fullscreenDragDirection
        resetFullscreenDragLock()
        if showUpNext {
            let close = down > 70
                || (direction > 0 && predicted > 280)
            withAnimation(.spring(response: 0.38,
                                  dampingFraction: 0.86)) {
                showUpNext = !close
                fullscreenTransition.upNextReveal = close ? 0 : upNextPanelHeight
            }
            session.updateFullscreenDrag(downAmount: 0)
        } else if down < 0 {
            // 上プル確定で欄を開く（勢い・距離で判定）
            let open = -down > 70 || -predicted > 280
            withAnimation(.spring(response: 0.38,
                                  dampingFraction: 0.86)) {
                showUpNext = open
                fullscreenTransition.upNextReveal = open ? upNextPanelHeight : 0
            }
            session.updateFullscreenDrag(downAmount: 0)
        } else {
            fullscreenTransition.upNextReveal = 0
            session.finishFullscreenDrag(
                downAmount: down,
                // 原点へ戻す勢いで解除しないよう、
                // 下向きの予測だけを渡す
                predicted: direction > 0
                    ? max(predicted, 0) : 0)
        }
    }

    /// 横全画面のコントロール（常駐させ不透明度だけで出し入れする。
    /// 条件挿入＋transitionが重なるとシークバーが点滅して見えた）
    private var fullscreenControlsOverlay: some View {
            ZStack {
                    Color.black.opacity(0.3)
                        .opacity(fullscreenControlsOpacity)
                        .allowsHitTesting(false)
                    CenterPlayButton(isPlaying: controller.isPlaying,
                                     isEnded: controller.ended, size: 56) {
                        controller.togglePlayPause()
                        scheduleControlsHide()
                    }
                    .opacity(controller.ended
                             ? fullscreenOverlayPullOpacity
                             : fullscreenControlsOpacity)
                    .allowsHitTesting((showControls || controller.ended)
                                      && fullscreenOverlayPullOpacity >= 1)
                    VStack {
                        HStack(spacing: 4) {
                            Button { session.exitFullscreen() } label: {
                                Image(systemName: "chevron.down")
                                    .foregroundColor(.white)
                                    .font(.title3)
                                    .frame(width: 48, height: 48)
                                    .ytGlassCircleOnly(size: 40)
                                    .contentShape(Rectangle())
                            }
                            Spacer()
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showSettings = true
                                }
                            } label: {
                                Image(systemName: "gearshape")
                                    .foregroundColor(.white)
                                    .font(.title3)
                                    .frame(width: 48, height: 48)
                                    .ytGlassCircleOnly(size: 40)
                                    .contentShape(Rectangle())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .opacity(fullscreenControlsOpacity)
                        .allowsHitTesting(showControls
                                          && fullscreenOverlayPullOpacity >= 1)
                        Spacer()
                        HStack(spacing: 8) {
                            PlaybackTimeLabelView(controller: controller,
                                                  clock: controller.clock,
                                                  scrubState: scrubState,
                                                  isScrubbing: isScrubbing,
                                                  isLive: session.currentVideo?.isLive ?? false)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .ytGlassCapsule()
                                .opacity(fullscreenControlsOpacity)
                            ObservedSeekBarView(controller: controller,
                                                clock: controller.clock,
                                                scrubState: scrubState,
                                                isScrubbing: $isScrubbing) { target in
                                controller.seek(to: target)
                                scheduleControlsHide()
                            } onScrubStart: {
                                if !showControls { setControls(true) }
                            }
                            // プル中は他のオーバーレイと一緒に
                            // フェードアウト（横はプレーヤーの中）。
                            // 表示/非表示でも同じフェードに乗り、
                            // 点滅しない
                            .opacity((showControls || isScrubbing)
                                     && controller.duration > 0
                                     ? fullscreenOverlayPullOpacity : 0)
                            // 非表示中も下端帯を掴めばシーク開始できる
                            // （掴んだ時点でコントロールを表示する）
                            .allowsHitTesting(fullscreenOverlayPullOpacity >= 1)
                            Button { session.exitFullscreen() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .foregroundColor(.white)
                                    .frame(width: 48, height: 48)
                                    .ytGlassCircleOnly(
                                        size: 40,
                                        fallback: Color.black.opacity(0.65))
                                    .contentShape(Rectangle())
                            }
                            .opacity(fullscreenControlsOpacity)
                            .allowsHitTesting(showControls
                                              && fullscreenOverlayPullOpacity >= 1)
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 6)
                        .padding(.bottom, 8)
                    }
                    // 横向きインターフェースでは左右のセーフエリア
                    // （ダイナミックアイランド側）を避ける。
                    // 暗幕まで縮めないようボタン列だけに付ける
                    .padding(.leading,
                             interfaceLandscape ? windowSafeInsets.left : 0)
                    .padding(.trailing,
                             interfaceLandscape ? windowSafeInsets.right : 0)
            }
    }

    /// 「その他の動画」欄（公式レイアウト）：左上タイトル、右上×、
    /// チップ（すべて／おすすめ）、大きなカードの横スクロール。
    /// タップでその動画に切り替え、全画面は維持する
    private func upNextPanel(size: CGSize) -> some View {
        // カードは画面幅の約4割（公式スクショ相当）
        let cardWidth = min(330, max(250, size.width * 0.39))
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: L("その他の動画"))
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.38,
                                          dampingFraction: 0.86)) {
                        showUpNext = false
                        fullscreenTransition.upNextReveal = 0
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3)
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 12)
            .padding(.top, 10)

            HStack(spacing: 10) {
                ForEach(Array([L("すべて"), L("おすすめ")].enumerated()),
                        id: \.offset) { index, label in
                    Button {
                        upNextChip = index
                    } label: {
                        Text(label)
                            .font(.subheadline.bold())
                            .foregroundColor(upNextChip == index
                                             ? .black : .white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(upNextChip == index
                                        ? Color.white
                                        : Color.white.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 24)

            if session.upNext.isEmpty {
                Text(verbatim: L("関連動画を読み込み中…"))
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.7))
                    .padding(.horizontal, 24)
                Spacer()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(session.upNext) { next in
                            upNextCard(next, width: cardWidth)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
    }

    /// その他の動画カード：大きなサムネ（右下に再生時間バッジ）＋
    /// 下にチャンネルアイコン・タイトル・チャンネル名／視聴回数／日時。
    /// 「…」はカードのボタンに含めず独立したメニューにする
    /// （含めるとタップが動画切替になり、メニューが開かない）
    private func upNextCard(_ next: VideoItem,
                            width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                openUpNext(next)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Rectangle()
                        .fill(YTColor.placeholder)
                        .overlay {
                            CachedImage(url: next.thumbnailURL, maxPixelSize: 1024)
                        }
                        .frame(width: width, height: width * 9.0 / 16.0)
                        .clipped()
                        .cornerRadius(12)
                    if next.isLive {
                        Text(verbatim: L("ライブ"))
                            .font(.caption2.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red)
                            .cornerRadius(4)
                            .padding(8)
                    } else if let duration = next.durationText
                        ?? Format.duration(next.durationSeconds) {
                        Text(duration)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.8))
                            .cornerRadius(5)
                            .padding(8)
                    }
                }
                // fillではみ出した画像の当たり判定を表示枠に一致させる
                // （大カードのサムネイルと同じ扱い）
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(alignment: .top, spacing: 10) {
                Button {
                    openUpNext(next)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        AvatarView(url: next.channelAvatarURL, size: 36,
                                   initial: next.channelTitle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(next.title)
                                .font(.subheadline)
                                .foregroundColor(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(upNextMetaLine(next))
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.65))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    Button {
                        saveUpNextToWatchLater(next)
                    } label: {
                        Label(L("後で見るに保存"), systemImage: "clock")
                    }
                    Button {
                        upNextSaveTarget = next
                    } label: {
                        Label(L("再生リストに保存"),
                              systemImage: "list.bullet.rectangle")
                    }
                    if let url = URL(
                        string: "https://www.youtube.com/watch?v=\(next.id)") {
                        ShareLink(item: url) {
                            Label(L("共有"),
                                  systemImage: "arrowshape.turn.up.right")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .foregroundColor(.white)
                        .font(.footnote)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
            }
            .frame(width: width, alignment: .leading)
        }
    }

    private func openUpNext(_ next: VideoItem) {
        withAnimation(.spring(response: 0.38,
                              dampingFraction: 0.86)) {
            showUpNext = false
            fullscreenTransition.upNextReveal = 0
        }
        // 全画面のまま次の動画へ切り替え
        session.open(next)
    }

    private func saveUpNextToWatchLater(_ next: VideoItem) {
        Task { @MainActor in
            let ok = await InnerTubeData()
                .saveToWatchLater(videoID: next.id)
            showUpNextNotice(ok
                ? L("「後で見る」に保存しました")
                : (Settings.isLoggedIn
                   ? L("保存に失敗しました")
                   : L("ログインすると保存できます")))
        }
    }

    private func showUpNextNotice(_ text: String) {
        upNextNoticeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            upNextNotice = text
        }
        upNextNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                upNextNotice = nil
            }
        }
    }

    private func upNextMetaLine(_ video: VideoItem) -> String {
        var parts: [String] = []
        if !video.channelTitle.isEmpty { parts.append(video.channelTitle) }
        if let views = Format.viewCountDisplay(
            text: video.viewCountText, value: video.viewCount) {
            parts.append(views)
        }
        if let age = Format.normalizePublishedText(video.publishedText)
            ?? Format.relativeTime(video.publishedAt) {
            parts.append(age)
        }
        return parts.joined(separator: "  ")
    }

    // Menu は再生位置の定期更新で再描画され点滅するため、
    // 公式同様ボトムシートで設定を開く
    private var settingsMenu: some View {
        Button {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { showSettings = true }
        } label: {
            Image(systemName: "gearshape")
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .ytGlassCircleOnly()
                .contentShape(Rectangle())
        }
    }

    private func speedLabel(_ speed: Float) -> String {
        speed == 1.0 ? L("標準") : String(format: L("%g倍"), speed)
    }
}

/// フローティングミニプレーヤー（公式現行方式：左上再生/一時停止、右上閉じる、下端赤プログレス）
struct MiniPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var controller: PlayerController
    /// スナップ済み位置はtransition.miniBaseOffset（遷移の着地／起点と共有）
    @ObservedObject private var transition: PageTransitionState
    @State private var dragOffset: CGSize = .zero
    /// 差し替え直後だけサムネイルを映像の下に敷く
    /// （レイヤーの初回フレーム待ちで黒く点滅しないため。
    /// 16:9でない動画の黒帯に残らないよう短時間で消す）
    @State private var showThumbnailUnderlay = false
    /// タップ判定用。SwiftUIのonTapGestureには押下時間の上限が無く、
    /// 長押しして離してもタップとして拡大してしまうため、同時ドラッグ
    /// （追従開始0ptで触れた瞬間に始まる）で触れた時刻と最大移動量を
    /// 記録し、0.3秒以内・移動10pt以内の時だけ拡大する
    @State private var miniTouchStart: Date? = nil
    @State private var miniTouchMaxMove: CGFloat = 0
    @State private var miniTouchEnded = true
    /// Musicの曲のタップ時（Musicへ切り替えて再生画面を開く）。
    /// RootViewがmusicMode切替と合わせて渡す
    private let onMusicTap: () -> Void

    init(session: PlaybackSession,
         onMusicTap: @escaping () -> Void = {}) {
        _controller = ObservedObject(wrappedValue: session.player)
        _transition = ObservedObject(wrappedValue: session.transition)
        self.onMusicTap = onMusicTap
    }

    var body: some View {
        if let video = session.currentVideo {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    ZStack {
                        Color.black
                        if session.isMusicTrack {
                            // Musicの曲は音声のみ再生で映像が無いため、
                            // アートワーク＋曲名を表示する
                            musicArtwork(video)
                        } else {
                            if showThumbnailUnderlay
                                || !controller.playbackStarted,
                               let thumb = session.currentThumbnailURL
                                   ?? video.thumbnailURL {
                                // 下敷きは映像の実アスペクト比の
                                // 範囲だけに収める。枠全面（240×135）に
                                // 敷くと、正方形アートワーク等の
                                // 16:9でない動画では黒帯部分に
                                // サムネイルの補完色が見え、0.5秒後に
                                // 下敷きが外れて黒へ戻るまで一瞬
                                // 背景色が見えていた。寸法も固定し、
                                // サムネイルの縦横比で枠の高さが
                                // 揺れないようにする
                                let underlay = miniUnderlaySize
                                CachedImage(url: thumb, maxPixelSize: 720,
                                            usesCachedImageOnly: true)
                                    .frame(width: underlay.width,
                                           height: underlay.height)
                                    .clipped()
                                    .transition(.opacity)
                            }
                            PlayerLayerView(player: controller.player) { layer in
                                session.registerPiPLayer(layer)
                            }
                        }
                    }
                    // 高さは遷移側の着地サイズ（幅240の16:9）と
                    // 寸法固定で一致させる。aspectRatio任せだと
                    // 子（下敷き等）の寸法で高さが揺れる余地がある
                    .frame(width: 240, height: 240 * 9.0 / 16.0)

                    HStack {
                        Button { controller.togglePlayPause() } label: {
                            Image(systemName: controller.isPlaying
                                  ? "pause.fill" : "play.fill")
                                .font(.footnote)
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .ytGlassCircle()
                        }
                        Spacer()
                        Button { session.close() } label: {
                            Image(systemName: "xmark")
                                .font(.footnote.bold())
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .ytGlassCircle()
                        }
                    }
                    .padding(6)
                    // ドラッグ中はボタン無効（枠が指に追従し、離した時も
                    // ボタンが指の下に残って誤発火するため）
                    .allowsHitTesting(dragOffset == .zero)

                    if controller.isBuffering {
                        ProgressView().tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                // 赤プログレスラインは映像の下端内側に重ねる。
                // 映像の下（外側）に置くと、最小化遷移で映像下端に
                // 付いてきたシークバーと位置がずれ、差し替えの
                // 瞬間にガクっと少し下へ跳んで見えていた
                .overlay(alignment: .bottom) {
                    MiniProgressLineView(controller: controller,
                                         clock: controller.clock)
                        .frame(height: 2.5)
                }
                .contentShape(Rectangle())
                // タップ拡大はonTapGestureではなくドラッグのonEndedで
                // 判定する。以前はonTapGesture側で、同時ドラッグの
                // onChangedが記録した開始時刻を参照していたが、素早い
                // タップではonChangedが届く前に離れて開始時刻が無い
                // （または前回の古い時刻のまま）ため、0.3秒以内でも
                // 判定に落ちて反応しなかった
            }
            .frame(width: 240)
            // 縁の影は付けない（凌指示）
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .offset(CGSize(width: transition.miniBaseOffset.width + dragOffset.width,
                           height: transition.miniBaseOffset.height + dragOffset.height))
            // 下へ運ぶと薄れて閉じる予告（横・上では薄れない。本家方式）
            .opacity(miniDragOpacity)
            .onChange(of: session.miniRevealed) { _, revealed in
                guard revealed else { return }
                showThumbnailUnderlay = true
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    // いきなり外すと黒帯部分のサムネイルが
                    // 急に黒へ切り替わって目立つため、映像へ
                    // 溶けるようフェードアウトする
                    withAnimation(.easeOut(duration: 0.25)) {
                        showThumbnailUnderlay = false
                    }
                }
            }
            // ドラッグは自由移動（四隅スナップ）。動画ページへは
            // タップでのみ拡大する。閉じるのは公式同様、画面下部
            // （タブバー付近）まで運んだ時だけ。上の方に置いた状態で
            // 少し下げても閉じない
            // 追従開始は0pt（凌指示）。minimumDistance: 0 のドラッグは
            // 通常の .gesture だとタップ（動画ページへ拡大）を奪うため
            // simultaneousGesture にして、動かさないタップは拡大、
            // 動かしたらドラッグとして両立させる
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        // タップ判定用に触れた時刻と最大移動量を記録。
                        // 前回が終了済みなら新しいタッチとして取り直す
                        // （キャンセルでonEndedが来なかった場合の保険に、
                        // 移動ゼロで前回開始から1秒以上経っていたら
                        // 新しいタッチとみなす）
                        if miniTouchEnded
                            || (value.translation == .zero
                                && (miniTouchStart.map {
                                    value.time.timeIntervalSince($0) > 1
                                } ?? true)) {
                            miniTouchStart = value.time
                            miniTouchMaxMove = 0
                            miniTouchEnded = false
                        }
                        miniTouchMaxMove = max(
                            miniTouchMaxMove,
                            hypot(value.translation.width,
                                  value.translation.height))
                        // 指に1:1で追従し、四隅の範囲を超えた分は
                        // 硬く止めずゴムバンドで抵抗させる（公式／
                        // iOS標準の吸い付き感）。ジェスチャーが
                        // キャンセルされてonEndedが来なくても画面外へ
                        // 飛ばない。下方向は定位置（タブバー上）から
                        // 160pt下まで運べる。上方向は上隅スナップ位置
                        // まで（ドラッグ中もダイナミックアイランドに
                        // 被らない）
                        let screen = UIScreen.main.bounds
                        let leftX = -(screen.width - 240 - 20)
                        let totalX = transition.miniBaseOffset.width
                            + value.translation.width
                        let totalY = transition.miniBaseOffset.height
                            + value.translation.height
                        dragOffset = CGSize(
                            width: rubberBand(totalX, min: leftX, max: 0)
                                - transition.miniBaseOffset.width,
                            height: rubberBand(totalY, min: topSnapY, max: 160)
                                - transition.miniBaseOffset.height)
                    }
                    .onEnded { value in
                        // 短いタップ（0.3秒以内・移動10pt以内）の時だけ
                        // 拡大。長押しして離した時や動かして戻した時は
                        // 反応しない。onChangedが一度も届かなかった
                        // （miniTouchEndedがtrueのまま）タッチは、届く前に
                        // 離れた素早いタップとみなす
                        let endMove = hypot(value.translation.width,
                                            value.translation.height)
                        let isTap: Bool
                        if miniTouchEnded {
                            isTap = endMove <= 10
                        } else if let start = miniTouchStart {
                            isTap = value.time.timeIntervalSince(start) <= 0.3
                                && max(miniTouchMaxMove, endMove) <= 10
                        } else {
                            isTap = endMove <= 10
                        }
                        miniTouchEnded = true
                        if isTap {
                            // 再生／閉じるボタン上から始まったタップは
                            // ボタン側に任せて拡大しない
                            let frame = session.miniRestingFrame
                                .offsetBy(dx: transition.miniBaseOffset.width,
                                          dy: transition.miniBaseOffset.height)
                            let p = value.startLocation
                            let onButton = frame.width > 0
                                && p.y < frame.minY + 44
                                && (p.x < frame.minX + 44
                                    || p.x > frame.maxX - 44)
                            if !onButton {
                                dragOffset = .zero
                                if session.isMusicTrack {
                                    // Musicの曲は動画ページではなく
                                    // Musicへ切り替えて再生画面を開く
                                    onMusicTap()
                                } else {
                                    session.open(video, fromMini: true)
                                }
                                return
                            }
                        }
                        // 画面下部の消えるゾーン（定位置＝タブバー上より
                        // 50pt下）まで運んで離したら閉じる。上の隅から
                        // 少し下げただけでは届かない（公式方式）。
                        // 以前は離した時の速度が大きいと閉じない条件が
                        // あり、素早く下げるとゾーン内でも消えなかった。
                        // 速度は下向きの勢いとして到達予測にだけ使い、
                        // 素早い下フリックでも閉じられるようにする
                        // （上・横方向の勢いでは閉じない）
                        let flingX = value.predictedEndTranslation.width
                            - value.translation.width
                        let flingY = value.predictedEndTranslation.height
                            - value.translation.height
                        let totalY = transition.miniBaseOffset.height
                            + value.translation.height
                        let projectedY = totalY
                            + min(max(flingY, 0), 240) * 0.35
                        if projectedY > 50,
                           value.translation.height > 0,
                           value.translation.height
                               > abs(value.translation.width) {
                            // フェードアウトしてから消える。
                            // 位置リセットは消えた後にセッション側で
                            // 行う（ここで戻すとフェード中に跳ぶ）
                            session.close()
                            return
                        }
                        // 四隅スナップ（右下が原点）。離した位置だけでなく
                        // 速度の予測到達点を混ぜて行き先を決めるので、
                        // 中点手前でも隅方向へ弾けばその隅へ吸い付く
                        // （公式方式）。予測分はそのまま使うと行き過ぎる
                        // ため係数で弱め、上限も付ける
                        let screen = UIScreen.main.bounds
                        let leftX = -(screen.width - 240 - 20)
                        let projX = min(max(flingX * 0.35, -180), 180)
                        let projY = min(max(flingY * 0.35, -180), 180)
                        let targetX = transition.miniBaseOffset.width
                            + value.translation.width + projX
                        let targetY = transition.miniBaseOffset.height
                            + value.translation.height + projY
                        withAnimation(.spring(response: 0.35,
                                              dampingFraction: 0.8)) {
                            transition.miniBaseOffset = CGSize(
                                width: targetX < leftX / 2 ? leftX : 0,
                                height: targetY < topSnapY / 2 ? topSnapY : 0)
                            dragOffset = .zero
                        }
                    }
            )
        }
    }

    /// Music曲のミニ表示（左に正方形アートワーク、右に曲名）。
    /// 枠寸法は通常ミニと同じ240×135に固定する
    private func musicArtwork(_ video: VideoItem) -> some View {
        // オフライン曲の保存済みアートワークがあれば使う
        // （保存画質が512pxに足りない場合だけオンライン時に
        // リモートを使う）
        let artworkURL: URL? = {
            if let thumbnailURL = video.thumbnailURL,
               thumbnailURL.isFileURL {
                return thumbnailURL
            }
            if let local = MusicCacheStore.shared
                .artworkFileURL(forVideoID: video.id),
               MusicCacheStore.shared.isOffline
                   || local.quality >= 512 {
                return local.url
            }
            return video.thumbnailURL
        }()
        return HStack(spacing: 0) {
            ZStack {
                Color(white: 0.15)
                CachedImage(url: artworkURL,
                            maxPixelSize: 512, fadesIn: false)
            }
            .frame(width: 240 * 9.0 / 16.0, height: 240 * 9.0 / 16.0)
            .clipped()
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .lineLimit(3)
                let artist = Self.musicArtist(video.channelTitle)
                if !artist.isEmpty {
                    Text(artist)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 240, height: 240 * 9.0 / 16.0)
        .background(Color(white: 0.08))
    }

    /// Musicのsubtitle（「曲 • アーティスト」形式）から
    /// アーティスト部分だけを取り出す
    private static func musicArtist(_ subtitle: String) -> String {
        var parts = subtitle
            .components(separatedBy: "•")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let first = parts.first,
           ["曲", "動画", "アルバム", "Song", "Video"]
               .contains(first) {
            parts.removeFirst()
        }
        return parts.joined(separator: " • ")
    }

    /// 範囲内はそのまま、超えた分はUIScrollViewと同じ式で
    /// 抵抗させて少しだけはみ出させる（ゴムバンド）
    private func rubberBand(_ value: CGFloat,
                            min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        func resist(_ excess: CGFloat) -> CGFloat {
            let dimension: CGFloat = 320
            return (1 - 1 / (excess * 0.55 / dimension + 1)) * dimension
        }
        if value < lo { return lo - resist(lo - value) }
        if value > hi { return hi + resist(value - hi) }
        return value
    }

    /// ミニプレーヤーの高さ（幅240の16:9。プログレス線は映像下端内側）
    private var miniHeight: CGFloat { 240 * 9 / 16 }

    /// サムネイル下敷きの寸法。映像の実アスペクト比で
    /// 240×135の枠内に収まる大きさ（resizeAspectの映像範囲と
    /// 一致）。実寸未取得の読み込み初期だけ枠全面
    private var miniUnderlaySize: CGSize {
        let frame = CGSize(width: 240, height: miniHeight)
        guard let aspect = controller.videoAspectRatio,
              aspect > 0 else { return frame }
        if frame.width / frame.height > aspect {
            return CGSize(width: frame.height * aspect,
                          height: frame.height)
        }
        return CGSize(width: frame.width,
                      height: frame.width / aspect)
    }

    /// 上隅スナップ時のYオフセット（右下の定位置が原点）。
    /// 上端はセーフエリア内（ダイナミックアイランドの下）＋10ptに置く。
    /// 定位置の上端は画面下端セーフエリアから58pt上（RootView）
    private var topSnapY: CGFloat {
        let screen = UIScreen.main.bounds
        let safe = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
        let safeTop = session.portraitSafeTop > 0
            ? session.portraitSafeTop : safe.top
        let restingTop = session.miniRestingFrame.height > 0
            ? session.miniRestingFrame.minY
            : screen.height - safe.bottom - 58 - miniHeight
        return (safeTop + 10) - restingTop
    }

    private var miniDragOpacity: Double {
        // 定位置（タブバー上）より10pt下から薄れ始め、
        // 消えるゾーン（50pt下）でかなり薄くなる。上の方で
        // 下げても薄れない（公式方式）
        let totalY = transition.miniBaseOffset.height + dragOffset.height
        let down = min(max(totalY - 10, 0) / 40, 1)
        return 1 - down * 0.75
    }
}


/// 再生位置（秒）をメインスレッドからローダーのキューへ
/// 渡すための箱。HDR先読み制限の判定に使う
final class StreamPlayheadBox {
    private let lock = NSLock()
    private var stored: Double
    private var storedWantsToPlay: Bool
    init(initial: Double, wantsToPlay: Bool = false) {
        stored = initial
        storedWantsToPlay = wantsToPlay
    }
    var value: Double {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
    /// 再生意図があるか。先読み制限で止めた取得が
    /// 詰まった時に、一時停止中と区別して緩めるために使う
    var wantsToPlay: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedWantsToPlay
        }
        set {
            lock.lock()
            storedWantsToPlay = newValue
            lock.unlock()
        }
    }
}

/// googlevideo のメディア取得を URLSession 経由に差し替えるローダー。
/// AVPlayer の直fetchは IP/UA の不一致で 403 になることがあるため、
/// API と同じ経路・同じ UA で取得して AVPlayer に渡す。
final class StreamProxyLoader: NSObject, AVAssetResourceLoaderDelegate,
                               URLSessionDataDelegate {
    static let queue = DispatchQueue(label: "ytlite.stream-proxy")
    static let scheme = "ytproxy"
    var onStatus: ((String) -> Void)?
    /// AVPlayerへ渡した累計バイト数。合成再生で位置だけ
    /// 進んで取得が走っていない形（真っ暗・無音）の検知用
    private let deliveredBytesLock = NSLock()
    private var deliveredBytesValue: Int64 = 0
    var deliveredBytes: Int64 {
        deliveredBytesLock.lock()
        defer { deliveredBytesLock.unlock() }
        return deliveredBytesValue
    }
    fileprivate func addDeliveredBytes(_ count: Int) {
        deliveredBytesLock.lock()
        deliveredBytesValue += Int64(count)
        deliveredBytesLock.unlock()
    }
    var userAgent = "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"
    /// GVS用セッション束縛PO Token。googlevideo取得URLへ &pot= で付ける。
    var gvsPoToken: String?
    /// 絞り込みHLS候補のvariant選択条件。nilなら通常取得。
    /// 設定時はHLSマスターから条件に合うvariantだけを
    /// 残してAVPlayerへ渡す（合うvariantが無ければ
    /// 取得失敗にして、呼び出し側が従来候補へ落とす）
    enum HLSVariantSelection {
        case vp9(hdr: Bool, maxHeight: Int?)
        case avc1(maxHeight: Int?)

        var maxHeight: Int? {
            switch self {
            case .vp9(_, let maxHeight), .avc1(let maxHeight):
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
    /// HLSマスター／プレイリストの取得用ローダーか。
    /// HLSのセグメントはカスタムスキームのままデータで
    /// 渡すとAVPlayerが「custom url not redirect」
    /// （CoreMediaErrorDomain -12881）で失敗するため、
    /// セグメント要求はhttpsへリダイレクトして答える。
    /// 合成・プログレッシブ・音声のみのメディア本体は
    /// 従来通りローダーがデータを渡す（区切り取得・
    /// 先読み制限のため）
    var isHLSProxy = false
    /// 先読み制限（HDR用）。再生位置+この秒数を超える分は
    /// 取得を止め、位置が進んだら範囲指定で再開する。
    /// nilなら制限なし（通常のHLS・音声のみ等は従来通り）
    var forwardBufferLimitSeconds: Double? = nil
    /// 制限のバイト→秒換算に使うメディア実長（秒）
    var mediaDurationSeconds: Double? = nil
    var playheadBox: StreamPlayheadBox? = nil
    /// 応答で判明したリソース全体長。次の範囲要求を
    /// 開始前に先読み制限へ掛ける判定に使う（queue上のみ）
    var knownTotalLength: Int64? = nil
    /// 1回の取得で要求する最大バイト数。googlevideoの
    /// 範囲要求には時間換算で約60秒分の上限がある
    /// （VM実測2026-12-20、動画2Zhv7SjAKeg: 音声
    /// 130kbpsは1MB=約62秒分まで206・1.1MBから403、
    /// 映像1080p60 HDRは44MB=約60秒分まで206・
    /// 45MBから403。末尾までの開いた要求も403）。
    /// 固定8MB区切りだと映像は約11秒分で通るのに
    /// 音声は約490秒分になって403で失敗し、合成
    /// アイテムが再生されずSDRへ落ちていた（HDRオン
    /// でもSDR 720pになる実機報告）。全体長と実長が
    /// 分かる取得は約25秒分に区切り、分からない取得は
    /// この上限以下に区切って、足りない分は完了後に
    /// 続きを取る。403が返ったら区切りを半分にして
    /// 取り直す受け皿も付ける（下の応答処理）
    static let fetchChunkBytes: Int64 = 8_000_000
    /// 403時に区切りを下げていく下限
    static let minFetchChunkBytes: Int64 = 262_144

    /// このローダーの取得区切り。全体長と実長が分かれば
    /// 約25秒分（上限の約60秒に対して余裕を持たせる）、
    /// 分からなければ固定上限
    var fetchChunkLimit: Int64 {
        guard let total = knownTotalLength, total > 0,
              let duration = mediaDurationSeconds, duration > 0
        else { return Self.fetchChunkBytes }
        let bytes = Double(total) / duration * 25
        return min(max(Int64(bytes), Self.minFetchChunkBytes),
                   Self.fetchChunkBytes)
    }

    /// googlevideo URLへ pot= を付与する（既にある場合はそのまま）。
    static func appendingPoToken(_ url: URL, token: String?) -> URL {
        guard let token, !token.isEmpty,
              url.host?.contains("googlevideo.com") == true,
              var components = URLComponents(url: url,
                                             resolvingAgainstBaseURL: false)
        else { return url }
        var items = components.queryItems ?? []
        guard !items.contains(where: { $0.name == "pot" }) else { return url }
        items.append(URLQueryItem(name: "pot", value: token))
        components.queryItems = items
        return components.url ?? url
    }

    /// 進行中リクエスト。プレイリストだけ書き換えのため全体を溜め、
    /// セグメント/プログレッシブは受け取りながら渡す（メモリピークと開始遅延を削減）。
    private struct Pending {
        let loadingRequest: AVAssetResourceLoadingRequest
        /// キャンセル時に即止めるためのタスク参照。getAllTasks
        /// 経由だと非同期で、その間も旧位置のセグメント取得が
        /// 接続と帯域を取り合い、シーク先の取得が遅れる
        var task: URLSessionDataTask
        /// 取得URL。発行が間に合わなかったGVS PO Tokenを
        /// 再開時に付け足せるよう書き換え可能にする
        var url: URL
        /// pot付与前のURL（先読みキャッシュのキー）
        let cacheKey: String
        let userAgent: String
        var gvsPoToken: String?
        weak var loader: StreamProxyLoader?
        var playlistData: Data? // nil=逐次方式 / 非nil=プレイリスト蓄積中
        var mimeType: String?
        /// 先読み制限用。要求開始時点のローダー設定を写す
        let bufferLimitSeconds: Double?
        let mediaDurationSeconds: Double?
        let playheadBox: StreamPlayheadBox?
        /// メディア本体の要求か。小さい要求（索引・
        /// メタデータ）は制限に掛けると開始自体が詰まるため除く。
        /// ただし閾値を大きくすると、AVPlayerが小さい範囲要求を
        /// 繰り返す形で全体を読み切ってしまう（3000秒先まで
        /// 読んだ実機報告）ため、メタデータ級の小ささに絞る
        let isMediaDataRequest: Bool
        /// AVPlayerへ渡し終えた末尾のバイト位置
        var deliveredEndOffset: Int64
        /// 要求範囲の末尾（排他）。末尾まで要求ならnil。
        /// 先読み制限で止めた取得を範囲指定で再開する時に使う
        let requestedEndOffset: Int64?
        /// リソース全体の長さ（応答で判明したら入る）
        var totalLength: Int64? = nil
        /// contentInformationを渡し済みか（再開時に二重に渡さない）
        var infoSent = false
        /// 先読み制限で待機に入った時刻と、その時の再生位置。
        /// 位置が進まないまま待機が続いたら詰まりとして緩める
        var waitingSince: Date? = nil
        var waitingPlayhead: Double = 0
        /// 詰まり回避で再開した時に、ここまでの取得は
        /// 上限を超えていても止めない（バイト位置）
        var graceUntilOffset: Int64 = 0
        /// 今回取得する範囲の末尾（排他）。区切って取る場合の
        /// 続き判定に使う
        var fetchEndOffset: Int64? = nil
        /// この要求の取得区切り（バイト）。403で半分に
        /// 下げたら、続きもその大きさで取る
        var fetchChunkLimit: Int64 =
            StreamProxyLoader.fetchChunkBytes
        /// 要求範囲を区切って今回分だけ取る形か。全体長を
        /// 応答長から推定してはいけない判定に使う
        var isChunkTruncated = false
    }
    /// 進行中リクエストはタスクIDで引く。アクセスは全てSelf.queue上
    /// （resourceLoaderデリゲートもURLSessionデリゲートも同じキュー）
    private static var pending: [Int: Pending] = [:]
    /// 先読み制限で止めている要求。再生位置が進んだら
    /// 範囲指定で取得を再開する（queue上のみ）
    private static var bufferWaiting: [Pending] = []

    // MARK: 再生開始の先読みキャッシュ
    //
    // HLS開始は「マスター→variantプレイリスト→初回セグメント」と
    // 往復が直列に3回並ぶ。マスター取得完了の時点でvariant
    // プレイリストを並行先読みし、初期上限（1.5Mbps）内で
    // 選ばれそうなvariantの初回セグメントまで先読みしておくと、
    // AVPlayerの要求がキャッシュ命中／進行中取得への相乗りになり、
    // 往復1〜2回分（推定50〜300ms）開始が早くなる。
    // キャッシュは1回使ったら捨てる（ライブの古いプレイリストを
    // 繰り返し渡さないため）。命中しなければ従来経路そのまま。
    private struct CachedResponse {
        var data: Data
        var mimeType: String?
        var isPlaylist: Bool
        var storedAt: Date
        var ttl: TimeInterval
    }
    private struct Waiter {
        let loadingRequest: AVAssetResourceLoadingRequest
        let url: URL
        let cacheKey: String
        let userAgent: String
        let gvsPoToken: String?
        weak var loader: StreamProxyLoader?
    }
    private struct Prefetch {
        let cacheKey: String
        let url: URL
        let isPlaylist: Bool
        /// variantプレイリストの場合、初回セグメントも先読みするか
        let prefetchSegments: Bool
        let userAgent: String
        let gvsPoToken: String?
        let task: URLSessionDataTask
        var data = Data()
        var mimeType: String?
        var failed = false
        var waiters: [Waiter] = []
    }
    private static var responseCache: [String: CachedResponse] = [:]
    private static var prefetches: [Int: Prefetch] = [:]
    private static var prefetchByKey: [String: Int] = [:]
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

    /// 先読み済み解決結果のマニフェストを温めておく（次動画の
    /// 先読み解決後に呼ぶ）。マスター→variant→初回セグメントまで
    /// 先読みキャッシュに入るので、タップ時の開始が往復分早くなる。
    static func warmUp(url: URL, userAgent: String, gvsPoToken: String?) {
        guard url.path.contains("manifest")
                || url.pathExtension == "m3u8" else { return }
        queue.async {
            startPrefetch(url: url, isPlaylist: true,
                          prefetchSegments: false,
                          userAgent: userAgent, gvsPoToken: gvsPoToken)
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let originalURL = Self.original(requestURL) else { return false }
        let url = Self.appendingPoToken(originalURL, token: gvsPoToken)
        let cacheKey = originalURL.absoluteString
        // HLSセグメント（プレイリスト以外）はカスタムスキームの
        // ままデータを渡さず、httpsへリダイレクトして答える。
        // プレイリストはカスタムスキームで渡せるが、セグメントは
        // リダイレクトでないとAVPlayerが-12881
        // 「custom url not redirect」で失敗する（VP9 HLS候補と
        // HDRオフの従来HLSがプロキシ経由になった#229〜#230で
        // 実機発生）。potはリダイレクト先URLに付け、UAも
        // リダイレクト要求に載せる
        // プレイリスト判定は拡張子だけ。セグメントURLにも
        // /api/manifest/.../sq/... や
        // .../playlist/index.m3u8/sq/.../file/seg.ts の形で
        // "manifest" が含まれるため、path.contains("manifest")
        // で判定するとセグメントまでプレイリスト扱いになり
        // リダイレクトされず-12881になる（HDRオフ実機報告）
        if isHLSProxy,
           originalURL.pathExtension != "m3u8" {
            var redirect = AppNetwork.request(url: url)
            redirect.setValue(userAgent,
                              forHTTPHeaderField: "User-Agent")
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
                       isPlaylist: cached.isPlaylist,
                       hlsSelection: hlsSelection,
                       excludeHDRVariants: excludeHDRVariants)
            // 選ばれたvariantが先読み対象外だった場合でも、
            // ここで初回セグメント先読みを始める（マスターは
            // 先読み完了時に連鎖済みなので除く）
            if cached.isPlaylist,
               let text = String(data: cached.data, encoding: .utf8),
               !text.contains("#EXT-X-STREAM-INF") {
                Self.prefetchFirstSegments(
                    playlistText: text, baseURL: originalURL,
                    userAgent: userAgent, gvsPoToken: gvsPoToken)
            }
            return true
        }
        // 先読みが進行中なら相乗る（重複取得しない）。
        // 先読みが失敗したら通常取得へ落とす
        if let taskID = Self.prefetchByKey[cacheKey],
           var prefetch = Self.prefetches[taskID] {
            prefetch.waiters.append(Waiter(
                loadingRequest: loadingRequest, url: url,
                cacheKey: cacheKey, userAgent: userAgent,
                gvsPoToken: gvsPoToken, loader: self))
            Self.prefetches[taskID] = prefetch
            return true
        }
        Self.startFetch(loadingRequest: loadingRequest, url: url,
                        cacheKey: cacheKey, userAgent: userAgent,
                        gvsPoToken: gvsPoToken, loader: self)
        return true
    }

    private static func startFetch(
        loadingRequest: AVAssetResourceLoadingRequest, url: URL,
        cacheKey: String, userAgent: String, gvsPoToken: String?,
        loader: StreamProxyLoader?) {
        var request = AppNetwork.request(url: url)
        // サムネイル等の通常取得より優先させる
        request.networkServiceType = .responsiveAV
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // プレイリストは全体を溜めて書き換えるため区切らない。
        // メディア本体はfetchChunkBytes以下に区切る（大きい
        // 範囲・開いた範囲要求はgooglevideoに403で弾かれる
        // ことがあるため。続きは完了処理で取り足す）
        let isPlaylistURL = url.pathExtension == "m3u8"
        var fetchEndOffset: Int64? = nil
        var isChunkTruncated = false
        let chunkLimit = loader?.fetchChunkLimit
            ?? fetchChunkBytes
        if let dataRequest = loadingRequest.dataRequest {
            let start = dataRequest.requestedOffset
            if let total = loader?.knownTotalLength, total > 0,
               start >= total, !isPlaylistURL {
                // 既知の終端より先の要求は、データ無しで
                // 完了させる（416で失敗にしない）
                if let info = loadingRequest
                    .contentInformationRequest {
                    info.isByteRangeAccessSupported = true
                    info.contentLength = total
                }
                loadingRequest.finishLoading()
                return
            }
            if isPlaylistURL {
                // プレイリストは範囲指定せず全体を取る。
                // Range付きで206の部分プレイリストが返ると、
                // serve側が全体として扱って切り取り位置がずれ、
                // 壊れたマスターを渡して-12881で失敗し得る
                // （HTTP 206 manifestで-12881の実機報告）。
                // 要求範囲への切り取りはserve側で行う
            } else {
                let requestedEnd: Int64? = dataRequest
                    .requestsAllDataToEndOfResource
                    ? nil
                    : start + Int64(dataRequest.requestedLength)
                var fetchEnd = min(requestedEnd
                                       ?? start + chunkLimit,
                                   start + chunkLimit)
                if let total = loader?.knownTotalLength, total > 0 {
                    fetchEnd = min(fetchEnd, total)
                }
                fetchEndOffset = fetchEnd
                isChunkTruncated = requestedEnd == nil
                    ? (loader?.knownTotalLength ?? 0) <= 0
                        || fetchEnd
                            < (loader?.knownTotalLength ?? fetchEnd)
                    : fetchEnd < (requestedEnd ?? fetchEnd)
                if fetchEnd > start {
                    request.setValue(
                        "bytes=\(start)-\(fetchEnd - 1)",
                        forHTTPHeaderField: "Range")
                }
            }
        }
        let task = session.dataTask(with: request)
        let dataRequest = loadingRequest.dataRequest
        var entry = Pending(
            loadingRequest: loadingRequest, task: task,
            url: url, cacheKey: cacheKey,
            userAgent: userAgent, gvsPoToken: gvsPoToken, loader: loader,
            playlistData: nil, mimeType: nil,
            bufferLimitSeconds: loader?.forwardBufferLimitSeconds,
            mediaDurationSeconds: loader?.mediaDurationSeconds,
            playheadBox: loader?.playheadBox,
            isMediaDataRequest: dataRequest.map {
                $0.requestsAllDataToEndOfResource
                    || $0.requestedLength > 65_536
            } ?? false,
            deliveredEndOffset: dataRequest?.requestedOffset ?? 0,
            requestedEndOffset: dataRequest.flatMap {
                $0.requestsAllDataToEndOfResource
                    ? nil
                    : $0.requestedOffset + Int64($0.requestedLength)
            })
        entry.totalLength = loader?.knownTotalLength
        entry.fetchEndOffset = fetchEndOffset
        entry.isChunkTruncated = isChunkTruncated
        entry.fetchChunkLimit = chunkLimit
        // 開始位置自体が再生位置+上限より先の要求は、
        // 取得を始めずに止めておく（小さい範囲要求の繰り返しで
        // 全体を読み切る経路を塞ぐ）。全体長がまだ分からない
        // 最初の要求は通し、応答で全体長を覚えて次から掛ける
        if shouldWaitForBuffer(entry) {
            entry.waitingSince = Date()
            entry.waitingPlayhead = entry.playheadBox?.value ?? 0
            bufferWaiting.append(entry)
            task.cancel()
            scheduleBufferResumeCheck()
            return
        }
        pending[task.taskIdentifier] = entry
        task.resume()
    }

    // MARK: 先読み制限（HDR用、Self.queue上でのみ呼ぶ）
    //
    // HDRは映像+音声のプログレッシブ取得で、
    // preferredForwardBufferDurationを指定しても
    // 140秒先まで一気に読む実機報告があった。渡した
    // バイト位置を全体長と実長から秒へ換算し（VBRのため
    // 近似）、再生位置+上限を超えたら取得を止め、位置が
    // 進んで余裕が戻ったら範囲指定で再開する。
    // 以前はURLSessionTask.suspend()任せ＋1MB以上の要求だけ
    // 対象だったが、それでは止まらず3000秒先まで読んだ
    // 実機報告があったため、(1)対象をメタデータ級より大きい
    // 要求全てに広げ、(2)開始位置が上限より先の要求は取得を
    // 始めずに止め、(3)進行中の取得はsuspendではなく
    // キャンセルして渡し済み位置から範囲再開する形にした。
    // 換算材料が揃わない場合は制限せず従来通り流す
    // （開始を止めない）。
    // ただしバイト→秒換算は平均ビットレートによる近似で、
    // 序盤のビットレートが高い動画では、実際に渡した映像の
    // 末尾が換算値より手前になり得る。その場合、再生が
    // バッファ末尾で止まっても換算上は上限超過のままで
    // 再開条件（位置が進む）を満たせず、取得待ちと再生待ちが
    // 向かい合って止まり続ける（HDRオン後しばらくして
    // 動かなくなる実機報告）。再生意図があるのに位置が
    // 進まない待機が続いたら詰まりとみなし、一定量だけ
    // 上限を超えて取得を再開して回避する

    private static var bufferResumeCheckScheduled = false

    /// バイト位置を秒へ換算。判定できない場合はnil
    private static func seconds(
        ofOffset offset: Int64, in entry: Pending) -> Double? {
        guard entry.isMediaDataRequest,
              entry.bufferLimitSeconds != nil,
              let duration = entry.mediaDurationSeconds,
              duration > 0,
              let total = entry.totalLength, total > 0
        else { return nil }
        return Double(offset) / (Double(total) / duration)
    }

    /// 渡し終えた末尾の秒位置。判定できない場合はnil
    private static func deliveredSeconds(
        _ entry: Pending) -> Double? {
        seconds(ofOffset: entry.deliveredEndOffset, in: entry)
    }

    /// 終端近くの要求か。止めても得が無く、末尾の
    /// メタデータ取得を止めると開始が詰まるため除く
    private static func isNearEnd(_ entry: Pending) -> Bool {
        guard let total = entry.totalLength, total > 0
        else { return false }
        let bytesPerSecond = Double(total)
            / (entry.mediaDurationSeconds ?? 1)
        let margin = max(Int64(bytesPerSecond * 2), 2_000_000)
        return entry.deliveredEndOffset >= total - margin
    }

    /// この要求を取得開始前に止めておくべきか
    private static func shouldWaitForBuffer(
        _ entry: Pending) -> Bool {
        guard entry.deliveredEndOffset >= entry.graceUntilOffset,
              let limit = entry.bufferLimitSeconds,
              let start = deliveredSeconds(entry),
              !isNearEnd(entry)
        else { return false }
        let playhead = entry.playheadBox?.value ?? 0
        return start > playhead + limit
    }

    /// 進行中の取得が上限を超えたらキャンセルして待機へ移す。
    /// 渡し済み位置は覚えているので、再開時はそこから
    /// 範囲指定で取り直す（未渡しの受信分だけ取り直しになる）
    private static func pauseIfBeyondBufferLimit(taskID: Int) {
        guard var entry = pending[taskID],
              entry.deliveredEndOffset >= entry.graceUntilOffset,
              let limit = entry.bufferLimitSeconds,
              let delivered = deliveredSeconds(entry),
              !isNearEnd(entry)
        else { return }
        let playhead = entry.playheadBox?.value ?? 0
        guard delivered > playhead + limit else { return }
        entry.waitingSince = Date()
        entry.waitingPlayhead = playhead
        pending[taskID] = nil
        bufferWaiting.append(entry)
        entry.task.cancel()
        scheduleBufferResumeCheck()
    }

    /// 待機中の要求を渡し済み位置から範囲指定で再開する
    private static func restartFetch(_ entry: Pending) {
        var entry = entry
        // 要求開始後にGVS PO Tokenが発行されていたら、
        // 続きの取得から付ける。トークン無しでは先頭
        // 約60秒分を超えた範囲が403になるため、発行が
        // 間に合わなかった初回取得の続きで付け直す
        if entry.gvsPoToken == nil,
           let token = entry.loader?.gvsPoToken {
            entry.gvsPoToken = token
            entry.url = appendingPoToken(entry.url, token: token)
        }
        var request = AppNetwork.request(url: entry.url)
        request.networkServiceType = .responsiveAV
        request.setValue(entry.userAgent,
                         forHTTPHeaderField: "User-Agent")
        let start = entry.deliveredEndOffset
        // 再開も区切って取る。末尾までの開いた範囲要求は
        // googlevideoに403で弾かれることがあり、再開の
        // たびに失敗して再生が止まる経路になっていた
        var fetchEnd = min(entry.requestedEndOffset
                               ?? start + entry.fetchChunkLimit,
                           start + entry.fetchChunkLimit)
        if let total = entry.totalLength, total > 0 {
            fetchEnd = min(fetchEnd, total)
        }
        guard fetchEnd > start else {
            entry.loadingRequest.finishLoading()
            return
        }
        entry.fetchEndOffset = fetchEnd
        entry.isChunkTruncated = entry.requestedEndOffset == nil
            ? (entry.totalLength ?? 0) <= 0
                || fetchEnd < (entry.totalLength ?? fetchEnd)
            : fetchEnd < (entry.requestedEndOffset ?? fetchEnd)
        request.setValue("bytes=\(start)-\(fetchEnd - 1)",
                         forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        entry.task = task
        pending[task.taskIdentifier] = entry
        task.resume()
    }

    private static func scheduleBufferResumeCheck() {
        guard !bufferResumeCheckScheduled else { return }
        bufferResumeCheckScheduled = true
        queue.asyncAfter(deadline: .now() + 1) {
            Self.bufferResumeCheckScheduled = false
            var remaining: [Pending] = []
            for var entry in Self.bufferWaiting {
                if entry.loadingRequest.isCancelled {
                    continue
                }
                // ローダーが解放された要求は再生側が既に
                // 捨てている。止めたまま残さない
                guard entry.loader != nil else {
                    entry.loadingRequest.finishLoading(
                        with: NSError(
                            domain: "YTLiteStream",
                            code: URLError.cancelled.rawValue,
                            userInfo: nil))
                    continue
                }
                let playhead = entry.playheadBox?.value ?? 0
                // 上限より5秒手前まで戻ったら再開し、
                // 止める・再開するの小刻みな繰り返しを避ける
                let limit = entry.bufferLimitSeconds ?? 0
                if let delivered = Self.deliveredSeconds(entry),
                   delivered > playhead + limit - 5,
                   !Self.isNearEnd(entry) {
                    // 位置が進んでいる間は詰まりではない。
                    // 詰まり判定の起点を今の位置へ移す
                    if playhead > entry.waitingPlayhead + 0.5 {
                        entry.waitingPlayhead = playhead
                        entry.waitingSince = Date()
                        remaining.append(entry)
                        continue
                    }
                    // 再生意図があるのに位置が3秒進まない
                    // 待機は、換算のずれによる詰まりとみなす。
                    // 平均10秒分（1〜8MB）だけ上限を超えて
                    // 取得し、再生が再開できるようにする。
                    // 一時停止中は緩めない。回数に上限を置くと
                    // 上限到達後に取得待ちのまま永久に止まる
                    // ため上限は置かず、3秒進まない待機の
                    // たびに一定量だけ緩める形で取得速度を抑える
                    guard entry.playheadBox?.wantsToPlay == true,
                          let since = entry.waitingSince,
                          Date().timeIntervalSince(since) >= 3
                    else {
                        remaining.append(entry)
                        continue
                    }
                    let bytesPerSecond: Double
                    if let total = entry.totalLength, total > 0,
                       let duration = entry.mediaDurationSeconds,
                       duration > 0 {
                        bytesPerSecond = Double(total) / duration
                    } else {
                        bytesPerSecond = 200_000
                    }
                    let grace = min(
                        max(Int64(bytesPerSecond * 10), 1_000_000),
                        8_000_000)
                    entry.graceUntilOffset =
                        entry.deliveredEndOffset + grace
                    entry.waitingSince = nil
                    Self.restartFetch(entry)
                    continue
                }
                entry.waitingSince = nil
                Self.restartFetch(entry)
            }
            Self.bufferWaiting = remaining
            if !remaining.isEmpty {
                Self.scheduleBufferResumeCheck()
            }
        }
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
        mimeType: String?, isPlaylist: Bool,
        hlsSelection: HLSVariantSelection? = nil,
        excludeHDRVariants: Bool = false) {
        var payload = data
        if isPlaylist, let text = String(data: data, encoding: .utf8) {
            var playlistText = text
            if text.contains("#EXT-X-STREAM-INF") {
                if let hlsSelection {
                    guard let filtered = filteredSelectionMaster(
                        text, selection: hlsSelection),
                          !filtered.isEmpty
                    else {
                        loadingRequest.finishLoading(
                            with: NSError(
                                domain: "YTLiteStream", code: -2,
                                userInfo: [NSLocalizedDescriptionKey:
                                            "No matching variant"]))
                        return
                    }
                    playlistText = filtered
                } else if excludeHDRVariants,
                          let filtered = filteredSDRMaster(text),
                          !filtered.isEmpty {
                    playlistText = filtered
                }
            }
            // HLS プレイリスト内の URL もプロキシ経由に書き換える。
            // manifest／rr* 以外のgooglevideoホスト
            // （redirector等）が残ると、UA・pot無しの直接取得に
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
        if let info = loadingRequest.contentInformationRequest {
            if let mimeType,
               let uti = UTType(mimeType: mimeType)?.identifier {
                info.contentType = uti
            } else if isPlaylist {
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
                if isPlaylist || dataRequest.requestsAllDataToEndOfResource {
                    dataRequest.respond(
                        with: payload.subdata(in: offset..<payload.count))
                } else {
                    let end = min(offset + dataRequest.requestedLength,
                                  payload.count)
                    if offset < end {
                        dataRequest.respond(
                            with: payload.subdata(in: offset..<end))
                    }
                }
            }
        }
        loadingRequest.finishLoading()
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
    /// VP9はHDR/SDR指定も合わせ、avc1はSDRだけを残す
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
            case .avc1:
                return codecs.contains("avc1") && !isHDR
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

    private static func startPrefetch(
        url: URL, isPlaylist: Bool, prefetchSegments: Bool,
        userAgent: String, gvsPoToken: String?) {
        let cacheKey = url.absoluteString
        pruneResponseCache()
        guard responseCache[cacheKey] == nil,
              prefetchByKey[cacheKey] == nil,
              prefetches.count < maxPrefetchTasks else { return }
        var request = AppNetwork.request(
            url: appendingPoToken(url, token: gvsPoToken))
        request.networkServiceType = .responsiveAV
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)
        prefetches[task.taskIdentifier] = Prefetch(
            cacheKey: cacheKey, url: url, isPlaylist: isPlaylist,
            prefetchSegments: prefetchSegments, userAgent: userAgent,
            gvsPoToken: gvsPoToken, task: task)
        prefetchByKey[cacheKey] = task.taskIdentifier
        task.resume()
    }

    /// マスター取得完了時: variantプレイリストを並行先読みする。
    /// 初期ビットレート上限（1.5Mbps）内で最も高いvariantと
    /// 音声レンディションだけ初回セグメントまで先読みする
    /// （全variantのセグメントを取ると帯域の無駄が大きいため）。
    private static func prefetchVariants(
        masterText: String, baseURL: URL,
        userAgent: String, gvsPoToken: String?,
        hlsSelection: HLSVariantSelection? = nil) {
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
            // その初回セグメントまで先読みする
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
            startPrefetch(
                url: first.url, isPlaylist: true,
                prefetchSegments: first.url == chosen?.url,
                userAgent: userAgent, gvsPoToken: gvsPoToken)
        }
        if let firstAudio = audioURLs.first {
            startPrefetch(
                url: firstAudio, isPlaylist: true,
                prefetchSegments: true,
                userAgent: userAgent, gvsPoToken: gvsPoToken)
        }
        for variant in ordered.dropFirst().prefix(7) {
            startPrefetch(
                url: variant.url, isPlaylist: true,
                prefetchSegments: variant.url == chosen?.url,
                userAgent: userAgent, gvsPoToken: gvsPoToken)
        }
        for audioURL in audioURLs.dropFirst().prefix(1) {
            startPrefetch(
                url: audioURL, isPlaylist: true,
                prefetchSegments: false,
                userAgent: userAgent, gvsPoToken: gvsPoToken)
        }
    }

    /// variantプレイリスト取得完了時: 初回セグメント（と初期化
    /// セグメント）を先読みする。VODのみ（ライブはセグメントが
    /// 進むため古いものを掴まない）。
    /// ただしHLSセグメントはリダイレクトでhttpsから直接
    /// 取らせる形に変えたため、先読みしたセグメントデータを
    /// 渡す経路が無く、先読み自体が帯域の無駄になる。
    /// プレイリスト先読み（マスター→variant）は従来通り効く
    private static func prefetchFirstSegments(
        playlistText: String, baseURL: URL,
        userAgent: String, gvsPoToken: String?) {
        // セグメントはリダイレクト取得のため先読みしない
        _ = (playlistText, baseURL, userAgent, gvsPoToken)
    }

    private static func attributeURI(_ line: String) -> String? {
        guard let start = line.range(of: "URI=\""),
              let end = line.range(of: "\"",
                                   range: start.upperBound..<line.endIndex)
        else { return nil }
        return String(line[start.upperBound..<end.lowerBound])
    }

    /// プレイリスト取得完了後の次段先読み（通常取得・先読み共通）
    private static func chainPrefetch(
        playlistText: String, baseURL: URL, prefetchSegments: Bool,
        userAgent: String, gvsPoToken: String?, keepingKey: String?,
        hlsSelection: HLSVariantSelection? = nil,
        excludeHDRVariants: Bool = false) {
        if playlistText.contains("#EXT-X-STREAM-INF") {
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
                             userAgent: userAgent, gvsPoToken: gvsPoToken,
                             hlsSelection: hlsSelection)
        } else if prefetchSegments {
            prefetchFirstSegments(playlistText: playlistText,
                                  baseURL: baseURL,
                                  userAgent: userAgent,
                                  gvsPoToken: gvsPoToken)
        }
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
        // 先読み制限で止めている要求も捨てる
        Self.bufferWaiting.removeAll {
            $0.loadingRequest === loadingRequest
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

    // MARK: URLSessionDataDelegate（逐次方式）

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
        if http.statusCode == 416,
           entry.loadingRequest.dataRequest != nil {
            // 要求範囲が終端より先。データ無しで完了させる
            // （区切って取る続き判定で終端を踏んだ場合も含む）
            Self.pending[dataTask.taskIdentifier] = nil
            entry.loadingRequest.finishLoading()
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 403,
           entry.loadingRequest.dataRequest != nil,
           entry.url.pathExtension != "m3u8",
           entry.fetchChunkLimit > Self.minFetchChunkBytes {
            // 範囲が大きすぎて弾かれた可能性。区切りを
            // 半分にして渡し済み位置から取り直す
            // （全体長が分からず時間換算できなかった
            // 取得や、上限が想定より小さい場合の受け皿。
            // 本当に弾かれている場合は下限まで下げて
            // 数回で通常の失敗に落ちる）
            Self.pending[dataTask.taskIdentifier] = nil
            entry.fetchChunkLimit = max(
                Self.minFetchChunkBytes, entry.fetchChunkLimit / 2)
            Self.restartFetch(entry)
            completionHandler(.cancel)
            return
        }
        if http.statusCode >= 400 {
            Self.pending[dataTask.taskIdentifier] = nil
            entry.loadingRequest.finishLoading(
                with: NSError(domain: "YTLiteStream", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
            completionHandler(.cancel)
            return
        }
        // 先読み制限で止めた取得の再開で範囲指定が無視され
        // 200（全体）が返ったら、渡し済み位置とずれたデータを
        // 渡して壊すより失敗にして次の候補へ落とす
        if entry.infoSent, http.statusCode == 200, entry.url.pathExtension != "m3u8" {
            Self.pending[dataTask.taskIdentifier] = nil
            entry.loadingRequest.finishLoading(
                with: NSError(domain: "YTLiteStream", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Range ignored"]))
            completionHandler(.cancel)
            return
        }
        let isPlaylist = entry.url.pathExtension == "m3u8"
            || (http.mimeType?.contains("mpegurl") ?? false)
        if isPlaylist { entry.playlistData = Data() }
        entry.mimeType = http.mimeType
        // 先読み制限の換算用に全体長を控える。範囲要求への
        // 206応答ではContent-Rangeの総量、無ければ
        // 開始位置+残量。200応答（範囲無視）は応答長が全体
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last,
           let length = Int64(total), length > 0 {
            entry.totalLength = length
        } else if http.expectedContentLength > 0, !isPlaylist,
                  !entry.isChunkTruncated {
            // 区切って取っている場合は応答長が今回分だけ
            // なので、全体長として推定しない
            // （Content-Rangeがあれば上の分岐で取れている）
            entry.totalLength = http.statusCode == 206
                ? entry.deliveredEndOffset + http.expectedContentLength
                : http.expectedContentLength
        }
        // 次の範囲要求を開始前に制限へ掛けられるよう、
        // 全体長をローダー側にも覚えさせる
        if let total = entry.totalLength, !isPlaylist {
            entry.loader?.knownTotalLength = total
        }
        // 先読み制限で止めた取得の再開時は、既に渡した
        // contentInformationを二重に渡さない
        if !entry.infoSent,
           let info = entry.loadingRequest.contentInformationRequest {
            if let mime = http.mimeType,
               let uti = UTType(mimeType: mime)?.identifier {
                info.contentType = uti
            }
            info.isByteRangeAccessSupported = true
            if let total = entry.totalLength {
                info.contentLength = total
            } else if http.expectedContentLength > 0, !isPlaylist,
                      !entry.isChunkTruncated {
                // 区切って取っている場合は応答長が今回分だけ
                // なので、全体長として渡さない（渡すと区切り
                // 位置で終端とみなされ、続きを渡しても
                // 再生が止まる）。全体長不明のままにする
                info.contentLength = http.expectedContentLength
            }
        }
        entry.infoSent = true
        Self.pending[dataTask.taskIdentifier] = entry
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        if var prefetch = Self.prefetches[dataTask.taskIdentifier] {
            prefetch.data.append(data)
            // 想定より大きいものは先読みを諦める（メモリ保護）。
            // 待機者は完了処理で通常取得へ落ちる
            let cap = prefetch.isPlaylist ? 2_000_000 : 8_000_000
            // 1件ずつは上限内でも、並行分を合わせると膨らむため
            // 合計でも頭打ちにする（超えた分はこの先読みを諦める）
            let inFlightBytes = Self.prefetches.values.reduce(0) {
                $0 + $1.data.count
            } + data.count
            if prefetch.data.count > cap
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
        if entry.playlistData != nil {
            entry.playlistData?.append(data)
            Self.pending[dataTask.taskIdentifier] = entry
        } else if let dataRequest = entry.loadingRequest.dataRequest {
            // 要求範囲を超えて渡さない。超えた分まで渡し済み
            // として数えると、再開位置が実際に受け取られた
            // 位置とずれてデータが欠け、再生が止まる
            var payload = data
            if let end = entry.requestedEndOffset {
                let remaining = end - dataRequest.currentOffset
                if remaining <= 0 {
                    payload = Data()
                } else if Int64(payload.count) > remaining {
                    payload = Data(payload.prefix(Int(remaining)))
                }
            }
            if !payload.isEmpty {
                dataRequest.respond(with: payload)
                entry.loader?.addDeliveredBytes(payload.count)
            }
            // 再開位置は実際に受け取られた位置に合わせる
            entry.deliveredEndOffset = dataRequest.currentOffset
            Self.pending[dataTask.taskIdentifier] = entry
            Self.pauseIfBeyondBufferLimit(
                taskID: dataTask.taskIdentifier)
        } else {
            entry.deliveredEndOffset += Int64(data.count)
            Self.pending[dataTask.taskIdentifier] = entry
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let prefetch = Self.prefetches.removeValue(
            forKey: task.taskIdentifier) {
            Self.prefetchByKey[prefetch.cacheKey] = nil
            guard error == nil, !prefetch.failed,
                  !prefetch.data.isEmpty else {
                // 先読み失敗: 相乗りしていた要求は通常取得へ
                for waiter in prefetch.waiters {
                    Self.startFetch(
                        loadingRequest: waiter.loadingRequest,
                        url: waiter.url, cacheKey: waiter.cacheKey,
                        userAgent: waiter.userAgent,
                        gvsPoToken: waiter.gvsPoToken,
                        loader: waiter.loader)
                }
                return
            }
            let text = prefetch.isPlaylist
                ? String(data: prefetch.data, encoding: .utf8) : nil
            let isMaster = text?.contains("#EXT-X-STREAM-INF") ?? false
            let isVOD = text?.contains("#EXT-X-ENDLIST") ?? false
            // ライブのvariantはすぐ古くなるので短命、VODと
            // セグメントは先読み解決の再利用期限（10分）に合わせる
            let ttl: TimeInterval = isMaster ? 120
                : (prefetch.isPlaylist && !isVOD ? 15 : 600)
            if prefetch.waiters.isEmpty {
                // 合計上限より大きい1件は抱えない。格納後に
                // 期限切れ・古い分から掃除して上限内に収める
                if prefetch.data.count
                    <= Self.maxCachedPrefetchBytes {
                    Self.responseCache[prefetch.cacheKey] =
                        CachedResponse(
                            data: prefetch.data,
                            mimeType: prefetch.mimeType,
                            isPlaylist: prefetch.isPlaylist,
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
                                   isPlaylist: prefetch.isPlaylist,
                                   hlsSelection:
                                       waiter.loader?.hlsSelection,
                                   excludeHDRVariants:
                                       waiter.loader?
                                           .excludeHDRVariants
                                           ?? false)
                    } else {
                        Self.startFetch(
                            loadingRequest: waiter.loadingRequest,
                            url: waiter.url, cacheKey: waiter.cacheKey,
                            userAgent: waiter.userAgent,
                            gvsPoToken: waiter.gvsPoToken,
                            loader: waiter.loader)
                    }
                }
            }
            if let text {
                Self.chainPrefetch(
                    playlistText: text, baseURL: prefetch.url,
                    prefetchSegments: prefetch.prefetchSegments
                        || !prefetch.waiters.isEmpty,
                    userAgent: prefetch.userAgent,
                    gvsPoToken: prefetch.gvsPoToken,
                    keepingKey: prefetch.cacheKey,
                    hlsSelection: prefetch.waiters
                        .compactMap { $0.loader?.hlsSelection }.first,
                    excludeHDRVariants: prefetch.waiters
                        .contains {
                            $0.loader?.excludeHDRVariants == true
                        })
            }
            return
        }
        guard let entry = Self.pending.removeValue(forKey: task.taskIdentifier) else { return }
        if let error {
            entry.loader?.onStatus?(Lf("通信エラー %@", "\(error.localizedDescription)"))
            entry.loadingRequest.finishLoading(with: error)
            return
        }
        if let playlist = entry.playlistData {
            let text = String(data: playlist, encoding: .utf8)
            Self.serve(entry.loadingRequest, data: playlist,
                       mimeType: entry.mimeType, isPlaylist: true,
                       hlsSelection: entry.loader?.hlsSelection,
                       excludeHDRVariants:
                           entry.loader?.excludeHDRVariants
                           ?? false)
            // 次段（variant／初回セグメント）の先読みを始める。
            // AVPlayerがvariantを要求した時点でそのvariantが
            // 選ばれたことが分かるため、通常取得のvariantでも
            // 初回セグメント先読みの対象にする
            if let text {
                Self.chainPrefetch(
                    playlistText: text,
                    baseURL: URL(string: entry.cacheKey) ?? entry.url,
                    prefetchSegments: true,
                    userAgent: entry.userAgent,
                    gvsPoToken: entry.gvsPoToken,
                    keepingKey: nil,
                    hlsSelection: entry.loader?.hlsSelection,
                    excludeHDRVariants:
                        entry.loader?.excludeHDRVariants ?? false)
            }
            return
        }
        // 区切って取った分が終わっても要求範囲が残っていれば
        // 続きを取る（先読み制限に掛かる場合は待機へ回す）。
        // ここで完了させると、末尾まで要求されたメディアが
        // 最初の区切り分だけで終わり、再生が止まる
        let target = entry.requestedEndOffset ?? entry.totalLength
        let needsMore = target.map {
            entry.deliveredEndOffset < $0
        } ?? (entry.isChunkTruncated
              && (entry.fetchEndOffset.map {
                  entry.deliveredEndOffset >= $0
              } ?? false))
        if needsMore, !entry.loadingRequest.isCancelled {
            if Self.shouldWaitForBuffer(entry) {
                var waiting = entry
                waiting.waitingSince = Date()
                waiting.waitingPlayhead =
                    waiting.playheadBox?.value ?? 0
                Self.bufferWaiting.append(waiting)
                Self.scheduleBufferResumeCheck()
            } else {
                Self.restartFetch(entry)
            }
            return
        }
        entry.loadingRequest.finishLoading()
    }
}

/// 縦画面の歯車メニュー（画面端まで広がるボトムパネル）。
/// iOS 26の部分シートは浮遊形で端が空くため使わない。
/// 暗幕タップ／つまみの下ドラッグで閉じる。
struct PlayerSettingsBottomPanel: View {
    @ObservedObject var controller: PlayerController
    var danmakuEnabled: Binding<Bool>? = nil
    var onClose: () -> Void
    @State private var dragOffset: CGFloat = 0
    @State private var appeared = false

    // 暗幕はフェードのみ、パネルだけ下からスライドする。
    // fullScreenCoverの既定遷移だと暗幕ごと伸びて見えるため、
    // 表示側で遷移アニメーションを切ってここで動かす
    private func closeAnimated() {
        withAnimation(.easeIn(duration: 0.22)) { appeared = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            onClose()
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color.black.opacity(appeared ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { closeAnimated() }
                VStack(spacing: 0) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.5))
                        .frame(width: 36, height: 5)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            // グローバル座標で測る：ローカル座標だと
                            // パネル自体が指に付いて下がる分だけ
                            // 移動量が減ってパネルが戻り、戻った分
                            // 移動量が増えてまた下がる、を繰り返して
                            // ガクガク振動していた
                            DragGesture(coordinateSpace: .global)
                                .onChanged { value in
                                    dragOffset = max(
                                        value.translation.height, 0)
                                }
                                .onEnded { value in
                                    if value.translation.height > 80 {
                                        closeAnimated()
                                    } else {
                                        withAnimation(.spring(
                                            response: 0.3,
                                            dampingFraction: 0.85)) {
                                            dragOffset = 0
                                        }
                                    }
                                }
                        )
                    PlayerSettingsSheet(controller: controller,
                                        danmakuEnabled: danmakuEnabled,
                                        onClose: closeAnimated)
                }
                .frame(height: min(geo.size.height * 0.68, 600))
                .frame(maxWidth: .infinity)
                // 内容はホームインジケーターを避け、背景は下端まで
                .padding(.bottom, geo.safeAreaInsets.bottom)
                .background(YTColor.background)
                .clipShape(UnevenRoundedRectangle(
                    topLeadingRadius: 16, topTrailingRadius: 16))
                .offset(y: appeared
                        ? dragOffset
                        : min(geo.size.height * 0.68, 600)
                            + geo.safeAreaInsets.bottom)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .onAppear {
            withAnimation(.spring(response: 0.38,
                                  dampingFraction: 0.9)) {
                appeared = true
            }
        }
    }
}

/// プレーヤー設定シート（公式のボトムシート方式）
struct PlayerSettingsSheet: View {
    @ObservedObject var controller: PlayerController
    var danmakuEnabled: Binding<Bool>? = nil
    /// シートではなくパネルとして埋め込む時の閉じ方（nilならdismiss）
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ytLiquidGlass) private var liquidGlass

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    @State private var page: Page = .main
    /// 統計プレビュー（実解像度）。ABRで解像度が変わっても
    /// controllerの@Publishedは変化しないため、表示中だけ
    /// 1秒ごとに取り直す（統計ページと同じ間隔）
    @State private var statsPreview = ""
    /// 自動再生（動画終了後に次の動画へ）。設定に保存され、
    /// 終了判定側（VideoView）がその都度読み直す
    @State private var autoplayNext = Settings.autoplayNext
    /// 再生エラー文のコピー完了表示
    @State private var errorCopied = false

    private enum Page { case main, quality, speed, captions, chapters, stats }
    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .main: mainList
                case .quality: qualityList
                case .speed: speedList
                case .captions: captionList
                case .chapters: chapterList
                case .stats: statsList
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if page != .main {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { page = .main }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }
                    .ytToolbarGlass(liquidGlass)
                }
                if page == .main {
                    // 「設定」行の右端に再読み込み。位置を保持して
                    // バッファを捨て、再生し直す。押したら閉じて
                    // 再生画面へ戻る
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            controller.reloadCurrentPlayback()
                            close()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(!controller.canReload)
                        .accessibilityLabel(LK("再読み込み"))
                    }
                    .ytToolbarGlass(liquidGlass)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var title: String {
        switch page {
        case .main: return L("設定")
        case .quality: return L("画質")
        case .speed: return L("再生速度")
        case .captions: return L("字幕")
        case .chapters: return L("チャプター")
        case .stats: return L("現在の統計情報")
        }
    }

    // 公式方式: アイコン＋項目名＋現在値＋› のリスト
    private var mainList: some View {
        List {
            if let error = controller.errorMessage {
                // 再生エラー文（プレーヤー上には出さずここに置く）。
                // 診断用にコピーできる
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.body)
                            .foregroundColor(.primary)
                            .frame(width: 24)
                        Text(verbatim: L("再生エラー"))
                            .foregroundColor(.primary)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = error
                            errorCopied = true
                            Task {
                                try? await Task.sleep(
                                    nanoseconds: 2_000_000_000)
                                errorCopied = false
                            }
                        } label: {
                            Image(systemName: errorCopied
                                  ? "checkmark" : "doc.on.doc")
                                .foregroundColor(.secondary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(LK("コピー"))
                    }
                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
            }
            menuRow(icon: "slider.horizontal.3", label: L("画質"),
                    value: qualityValue) { page = .quality }
            menuRow(icon: "gauge.with.dots.needle.50percent", label: L("再生速度"),
                    value: speedLabel(controller.rate)) { page = .speed }
            if !controller.captionTracks.isEmpty {
                menuRow(icon: "captions.bubble", label: L("字幕"),
                        value: captionValue) { page = .captions }
            }
            if !controller.chapters.isEmpty {
                menuRow(icon: "list.bullet", label: L("チャプター"),
                        value: "") { page = .chapters }
            }
            menuRow(icon: "chart.bar", label: L("現在の統計情報"),
                    value: statsPreview.isEmpty
                        ? controller.currentResolutionLabel : statsPreview) {
                page = .stats
            }
            Toggle(isOn: $autoplayNext) {
                Label {
                    Text(verbatim: L("自動再生"))
                } icon: {
                    Image(systemName: "play.circle")
                        .foregroundColor(.primary)
                }
            }
            .onChange(of: autoplayNext) { _, on in
                Settings.autoplayNext = on
            }
            if let danmakuEnabled {
                Toggle(isOn: danmakuEnabled) {
                    Label {
                        Text(verbatim: L("弾幕コメント"))
                    } icon: {
                        Image(systemName: "text.bubble")
                            .foregroundColor(.primary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .task {
            while !Task.isCancelled {
                controller.refreshHDRActiveHeightWithActualTrack()
                statsPreview = controller.currentResolutionLabel
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var qualityValue: String {
        let base: String
        if let height = controller.selectedQualityHeight {
            base = controller.qualities.first { $0.height == height }?.label
                ?? "\(height)p"
        } else {
            base = L("自動")
        }
        return controller.hdrActiveHeight != nil
            ? base + "・HDR" : base
    }

    private var captionValue: String {
        controller.captionTracks.first { $0.id == controller.selectedCaptionID }?.label
            ?? L("オフ")
    }

    private func menuRow(icon: String, label: String, value: String,
                         action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { action() }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundColor(.primary)
                    .frame(width: 24)
                Text(label).foregroundColor(.primary)
                Spacer()
                if !value.isEmpty {
                    Text(value).foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// HDRトグル（画質ページ内のみ、常時表示。
    /// HDR非対応時は押せない）
    private var hdrToggle: some View {
        Toggle(isOn: Binding(
            get: { controller.hdrEnabled },
            set: { controller.setHDR(enabled: $0) })) {
            Label {
                Text("HDR")
            } icon: {
                Image(systemName: "sun.max")
                    .foregroundColor(.primary)
            }
        }
        .disabled(!controller.hdrAvailable)
    }

    private var qualityList: some View {
        // HDRトグルはListの先頭行ではなく、画質ページ上部に
        // 固定して置く。縦画面のボトムパネルではList先頭行が
        // 見えない実機報告があったため、スクロール位置や
        // ナビゲーションバー下への潜り込みに左右されない形にする
        VStack(spacing: 0) {
            hdrToggle
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            Divider()
            List {
                row(label: L("自動"), selected: controller.selectedQualityHeight == nil) {
                    controller.setQuality(height: nil)
                    close()
                }
                ForEach(controller.qualities) { quality in
                    // 例: 「1080p60・7.5Mbps・HDR」　右端「56 MB/分」
                    row(label: quality.listLabel(
                            hdr: controller.hdrQualityLabelEnabled),
                        detail: quality.dataPerMinuteLabel(
                            hdr: controller.hdrQualityLabelEnabled),
                        selected: controller.selectedQualityHeight == quality.height) {
                        controller.setQuality(height: quality.height)
                        close()
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var speedList: some View {
        List {
            ForEach(speeds, id: \.self) { speed in
                row(label: speedLabel(speed),
                    selected: controller.rate == speed) {
                    controller.setRate(speed)
                    close()
                }
            }
        }
        .listStyle(.plain)
    }

    private var captionList: some View {
        List {
            row(label: L("オフ"), selected: controller.selectedCaptionID == nil) {
                controller.selectCaption(nil)
                close()
            }
            ForEach(controller.captionTracks) { track in
                row(label: track.label,
                    selected: controller.selectedCaptionID == track.id) {
                    controller.selectCaption(track)
                    close()
                }
            }
        }
        .listStyle(.plain)
    }

    @State private var stats: [PlayerController.PlaybackStat] = []
    @State private var statsCopied = false

    /// 現在の統計情報。表示中だけ1秒ごとに更新する。
    /// 全項目一括コピーはページ上部に固定し、押した時点の
    /// 最新値を「項目名: 値」の1行ずつでコピーする
    /// （診断用にそのまま貼れる形）
    private var statsList: some View {
        VStack(spacing: 0) {
            Button {
                let rows = controller.playbackStats()
                stats = rows
                UIPasteboard.general.string = rows
                    .map { "\($0.label): \($0.value)" }
                    .joined(separator: "\n")
                statsCopied = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    statsCopied = false
                }
            } label: {
                Label {
                    Text(verbatim: statsCopied
                         ? L("コピーしました") : L("全項目をコピー"))
                } icon: {
                    Image(systemName: statsCopied
                          ? "checkmark" : "doc.on.doc")
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .disabled(stats.isEmpty)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            List {
                if stats.isEmpty {
                    Text(verbatim: L("取得中…")).foregroundColor(.secondary)
                }
                ForEach(stats) { stat in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(stat.label)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(stat.value)
                            .foregroundColor(.primary)
                            .font(.body.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
            .listStyle(.plain)
        }
        .task {
            while !Task.isCancelled {
                stats = controller.playbackStats()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var chapterList: some View {
        List {
            ForEach(controller.chapters) { chapter in
                Button {
                    controller.seek(to: chapter.start, exact: true)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        Text(Format.timeLabel(chapter.start))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                        Text(chapter.title)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.plain)
    }

    private func row(label: String, detail: String? = nil,
                     selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                if let detail {
                    Text(detail)
                        .foregroundColor(.secondary)
                        .font(.body.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.primary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func speedLabel(_ speed: Float) -> String {
        speed == 1.0 ? L("標準") : String(format: L("%g倍"), speed)
    }
}


/// 公式埋め込みプレーヤー（youtube-nocookie）。ストリーム解決が
/// bot判定等で全滅した時のみ使うフォールバック。
struct EmbedPlayerView: UIViewRepresentable {
    let videoID: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // ログイン状態を残さずアカウントと結び付けない
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        load(view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if context.coordinator.videoID != videoID {
            context.coordinator.videoID = videoID
            load(view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(videoID: videoID) }

    final class Coordinator {
        var videoID: String
        init(videoID: String) { self.videoID = videoID }
    }

    private func load(_ view: WKWebView) {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0;background:#000}iframe{width:100%;height:100%;border:0}</style>
        </head><body>
        <iframe src="https://www.youtube-nocookie.com/embed/\(videoID)?autoplay=1&playsinline=1&rel=0"
          allow="autoplay; encrypted-media; picture-in-picture" allowfullscreen></iframe>
        </body></html>
        """
        view.loadHTMLString(html, baseURL: URL(string: "https://www.youtube-nocookie.com/"))
    }
}
