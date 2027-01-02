import SwiftUI
import Combine
import AVFoundation
import AVKit
import UIKit
import WebKit

/// 購読なしでセッション参照だけ渡すためのキー。
/// タップで開くだけの画面がEnvironmentObjectで購読すると、
/// セッションのあらゆる変化で一覧全体が再評価される
private struct PlaybackSessionRefKey: EnvironmentKey {
    static let defaultValue: PlaybackSession? = nil
}
extension EnvironmentValues {
    var playbackSessionRef: PlaybackSession? {
        get { self[PlaybackSessionRefKey.self] }
        set { self[PlaybackSessionRefKey.self] = newValue }
    }
}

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
    @Published var currentVideo: VideoItem? {
        didSet {
            // 別動画へ移ったら前の動画の埋め込みを残さない。
            // 残すと戻った時に承認なしでミニ側が自動再生する
            if embedVideoID != nil,
               embedVideoID != currentVideo?.id {
                embedVideoID = nil
            }
        }
    }
    /// 現在の再生がMusicの曲か（音声のみ再生）。
    /// YTLite側ミニプレーヤーは映像の代わりにアートワークを
    /// 表示し、タップでMusicへ切り替わって再生画面が開く
    @Published var isMusicTrack = false {
        didSet {
            if isMusicTrack {
                // Musicは音声のみでPiP対象外。動画側の
                // コントローラを残すとシステムが勝手に
                // PiPを始める余地になるため破棄する
                destroyPiPControllers()
                // 同じIDの曲でも埋め込みは引き継がない
                embedVideoID = nil
                // Music開始はopen()/close()を通らないため、
                // ここでセッション後始末を揃える。手動横全画面中に
                // ウィジェット／ショートカットでMusicを始めると
                // isFullscreenと横向きマスクが残り、ミニ消去
                // フェード中だと残ったcloseTaskが新曲を消していた
                let wasFullscreen = isFullscreen || fullscreenExiting
                cancelCloseTask()
                // 曲送りのたびに同値代入で再評価通知を出さない
                if miniClosing { miniClosing = false }
                minimizeTask?.cancel()
                minimizeTask = nil
                if isMinimizing { isMinimizing = false }
                if miniRevealed { miniRevealed = false }
                if miniLayerWarmed { miniLayerWarmed = false }
                if !oldValue || wasFullscreen
                    || transition.isExpandingFromMini
                    || transition.lowerContentDeferred
                    || transition.dragActive
                    || transition.isFadeTransition {
                    cancelExpandDeferral()
                }
                resetFullscreenState()
                if wasFullscreen, miniBaseOffset != .zero {
                    miniBaseOffset = .zero
                }
                if presentedVideo != nil {
                    presentedVideo = nil
                }
                if pageDragProgress != 0 { pageDragProgress = 0 }
                if openProgress != 1 { openProgress = 1 }
                if openSourceFrame != nil { openSourceFrame = nil }
                // Music以前の動画履歴・関連を持ち込まない
                // （「前へ」でMusic以前の動画へ戻れないように）
                if !oldValue {
                    videoHistory = []
                    videoHistoryIndex = -1
                    upNext = []
                }
            } else if oldValue {
                // Music終了（キュー削除で閉じた場合等）も履歴を
                // 残さない。次に開く動画から履歴を始める
                videoHistory = []
                videoHistoryIndex = -1
                upNext = []
            }
        }
    }
    /// 公式埋め込み再生中の動画ID（ミニプレーヤーでも表示する）
    @Published var embedVideoID: String? = nil {
        didSet {
            // 埋め込み終了（通常再生復活・別動画・Music・閉じる等で
            // nilに戻る）では共有WKWebViewを止めて捨て、承認／
            // 辞退の記録も消す。残すと画面外で音だけ鳴り続けたり、
            // 後で同じ動画・同じエラーになった時に確認なしで
            // 埋め込みが自動再生したりする
            if embedVideoID == nil {
                SharedEmbedPlayer.shared.release()
                embedApprovedKey = nil
                embedDeclinedKey = nil
            }
        }
    }
    /// 公式埋め込み確認の回答（動画ID＋エラー文がキー）。
    /// PlayerView側の@Stateに置くと最小化で動画ページごと
    /// 破棄されて承認が消え、拡大のたび確認ダイアログから
    /// やり直し（＝最初から再生）になっていたため、
    /// セッション側で保持する
    @Published var embedApprovedKey: String? = nil
    @Published var embedDeclinedKey: String? = nil
    private var embedCancellables: Set<AnyCancellable> = []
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
    /// セッション内の動画履歴（前へ／次へ用。履歴オフ設定とは
    /// 無関係で、ミニプレーヤーを閉じたら消える）。
    /// ブラウザ方式：前へで戻った先から次へを押すと元の動画へ
    /// 進み、別の動画を開くと進み先は切り捨てられる
    @Published private(set) var videoHistory: [VideoItem] = []
    @Published private(set) var videoHistoryIndex = -1
    /// 前へ戻れるか
    var canGoPreviousVideo: Bool { videoHistoryIndex > 0 }
    /// 次へ進めるか（進み先があればそれ、無ければ関連の先頭）
    var canGoNextVideo: Bool {
        videoHistoryIndex + 1 < videoHistory.count
            || upNext.contains { $0.id != currentVideo?.id }
    }
    /// 動画ページ詳細の保持分（ミニから戻った時に10分以内なら
    /// 詳細取得を省いて復元する。チャットトークンも含む）
    var detailSnapshot: VideoDetailSnapshot?
    /// 動画ページのUI状態（概要欄・パネル開閉・スクロール位置）。
    /// 最小化でページが破棄されても、戻った時に復元する。
    /// 通知は不要（生成時に読むだけ）なので@Publishedにしない
    var pageUIState: VideoPageUIState?
    /// コメント表示状態（スクロール位置・追加取得分・
    /// チップ選択）と入力下書き。最小化で動画ページが
    /// 破棄されても、同じ動画へ戻った時に復元する。
    /// 通知は不要（保持箱は購読されない）ため
    /// @Publishedにしない。動画が変わったら初期化する
    let commentsRetained = CommentsRetainedState()
    let commentDraftBox = InputDraftBox()
    let commentReplyBox = ReplyTargetBox()
    let chatDraftBox = InputDraftBox()
    private var commentsRetainedVideoID: String?

    /// 動画ページ表示時に呼ぶ。別動画なら前の動画の
    /// コメント状態・下書きを持ち込まない
    func prepareCommentsRetained(videoID: String) {
        guard commentsRetainedVideoID != videoID else { return }
        commentsRetainedVideoID = videoID
        commentsRetained.reset()
        commentDraftBox.text = ""
        commentReplyBox.target = nil
        chatDraftBox.text = ""
    }

    /// 再生終了時にコメント状態・下書きを捨てる
    func clearCommentsRetained() {
        commentsRetainedVideoID = nil
        commentsRetained.reset()
        commentDraftBox.text = ""
        commentReplyBox.target = nil
        chatDraftBox.text = ""
    }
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
    /// 実体はtransition側の素の値。@Publishedに置くと計測の
    /// たびにセッション購読者全体へ通知が飛ぶ。読む側は
    /// 遷移開始・タップ判定の時点で現在値を読むだけなので
    /// 通知は不要（書き込み側の同値ガードはRootView）
    var miniRestingFrame: CGRect {
        get { transition.miniRestingFrame }
        set { transition.miniRestingFrame = newValue }
    }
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
    /// 縮小の後半（300ms）でミニ側映像レイヤーを先に戻すフラグ。
    /// 着地と同時に挿入すると初回フレーム待ちで黒く点滅する
    /// ことがあったため、表示前に温めておく
    @Published private(set) var miniLayerWarmed = false
    /// ミニプレーヤーの消去フェード中か。閉じる時にいきなり
    /// 消えず、薄れてから取り除く（RootViewがopacityに使う）
    @Published private(set) var miniClosing = false
    private var minimizeTask: Task<Void, Never>? = nil
    private var closeTask: Task<Void, Never>? = nil
    /// closeTaskの世代。キャンセルが間に合わなくても、
    /// 古いタスクが新しい再生を消さないための照合用
    private var closeGeneration = 0
    /// 縦ドラッグの実体はセッション側に持つ。ジェスチャー層の
    /// ビュー同一性が変わると@State/@GestureState側の終了補完が
    /// 届かず、進行度が中間のまま半透明で固まることがあったため。
    /// onChangedが途絶えたらウォッチドッグが終了処理を補完する
    @Published private(set) var verticalDragActive = false
    /// ウォッチドッグ／強制後始末でドラッグを終わらせた信号。
    /// PlayerView側の方向固定・自動非表示抑制を戻すために使う
    @Published private(set) var verticalDragRecoveryCounter = 0
    private var verticalDragGeneration = 0
    private var verticalDragLastUpdate = Date.distantPast
    private var verticalDragEndHandler: (() -> Void)? = nil
    private var verticalDragWatchdogTask: Task<Void, Never>? = nil
    /// ミニからの拡大で遅らせた復帰（下部コンテンツ・描画倍率・
    /// 弾幕）を段階的に戻すタスク。最小化や別の動画を開いたら止める
    private var expandTask: Task<Void, Never>? = nil
    /// 拡大遷移の世代。古い確定タイマーが新しい遷移や
    /// ドラッグ中の進行度を上書きしないための照合用
    private var expandGeneration = 0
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
    /// これまでに作ったPiPコントローラ全部（弱参照）。
    /// システム自動開始（canStartPictureInPicture
    /// AutomaticallyFromInline）は常時falseにし、開始は
    /// 明示的なstartPictureInPictureだけにする。動画ページと
    /// ミニプレーヤーは両方のレイヤーが同時に階層に残り、
    /// レイヤー差し替えのたびに新しいコントローラを作って
    /// 古い方を上書きするため、生きている全部へfalseを
    /// 保証できるよう保持する
    private var allPiPControllers:
        [WeakPiPController] = []

    private final class WeakPiPController {
        weak var controller: AVPictureInPictureController?
        init(_ controller: AVPictureInPictureController) {
            self.controller = controller
        }
    }
    /// PiPから戻る時に動画ページを開き直すか
    private var restorePresentedOnPiPStop = false
    /// 明示開始（startPiP）の印。システム側が勝手に始めた
    /// PiPと区別し、二重防御で止める対象から外すため。
    /// 開始時刻＋コントローラ照合（10秒以内）で判定し、
    /// willStartで消費する
    private var explicitPiPStartAt: Date?
    private weak var explicitPiPController:
        AVPictureInPictureController?
    /// 二重防御で止めたコントローラ。willStart時点の
    /// stopが効かない場合にdidStartで止め直すため、
    /// 終了（didStop）まで保持する
    private var blockedPiPController:
        AVPictureInPictureController?
    /// 自動PiP／BG再生設定変更の監視。OFFで
    /// コントローラ破棄、ONで再生成するため
    private var piPSettingObserver: NSObjectProtocol?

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
        piPSettingObserver = NotificationCenter.default.addObserver(
            forName: .ytPiPSettingChanged, object: nil,
            queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPiPControllerAvailability()
            }
        }
        // 通常再生が復活したら埋め込みをクリアする。
        // 再読み込みでplaybackStartedが一度落ちてから
        // 立ち上がるため、再生途中の失敗で埋め込みを
        // 承認した直後（既にtrue）に誤って消えることはない
        player.$playbackStarted
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self, !self.isMusicTrack,
                      self.embedVideoID != nil,
                      self.embedVideoID
                        == self.player.currentVideoID else { return }
                self.embedVideoID = nil
            }
            .store(in: &embedCancellables)
        setupNowPlaying()
    }

    // MARK: - Now Playing（ダイナミックアイランド等）／リモート操作

    /// Now Playing表示とリモート操作を登録する。
    /// Music・通常動画の両方が対象（ショートは対象外で、
    /// 表示中はnowPlayingSuppressedで消す）。
    /// LCゲストでシステム表示に出るかは実機未確認
    private func setupNowPlaying() {
        // Musicウィジェットのボタン（AudioPlaybackIntentとして
        // 本体プロセスで実行される）の実行先。Musicの曲が
        // 無い時は操作しない（通常動画再生中にウィジェットの
        // 次曲でMusicキューを進めないため）
        MusicWidgetActionHandler.handler = { [weak self] action in
            guard let self else { return }
            // プレイリスト再生は曲が無い状態から始める操作
            // なので、Music再生中ガードの外で処理する。
            // 実行はショートカットと同じ経路（MusicView消費）
            if case .playPlaylist(let id, let shuffle) = action {
                MusicShortcutCenter.shared.enqueue(
                    .playPlaylist(id: id, shuffle: shuffle,
                                  opensMusic: false))
                return
            }
            guard self.isMusicTrack,
                  self.currentVideo != nil else { return }
            switch action {
            case .togglePlayPause:
                self.player.togglePlayPause()
                self.refreshNowPlaying(force: true)
            case .nextTrack:
                if let handler = self.musicNextHandler {
                    handler()
                } else {
                    // MusicView未生成時はコマンドとして預け、
                    // 生成時に消費させる
                    MusicShortcutCenter.shared
                        .enqueue(.nextTrack)
                }
            case .previousTrack:
                if let handler = self.musicPreviousHandler {
                    handler()
                } else {
                    MusicShortcutCenter.shared
                        .enqueue(.previousTrack)
                }
            case .playPlaylist:
                break // 上で処理済み
            }
        }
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
            } else {
                self.goNextVideo(presentsPage:
                    self.presentedVideo != nil
                        && UIApplication.shared.applicationState
                            == .active)
            }
        }
        center.onPrevious = { [weak self] in
            guard let self, self.currentVideo != nil else { return }
            if self.isMusicTrack {
                self.musicPreviousHandler?()
            } else if self.canGoPreviousVideo {
                self.goPreviousVideo(presentsPage:
                    self.presentedVideo != nil
                        && UIApplication.shared.applicationState
                            == .active)
            } else {
                // 前の動画が無ければ頭出し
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
            $videoHistoryIndex.map { _ in () }
                .eraseToAnyPublisher(),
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
                : canGoNextVideo,
            canPrevious: true,
            canSeek: !video.isLive && duration > 0,
            force: force)
    }

    /// ミニからの拡大で遅らせた復帰を取り消して通常状態へ戻す
    private func cancelExpandDeferral() {
        expandGeneration += 1
        expandTask?.cancel()
        expandTask = nil
        transition.isExpandingFromMini = false
        transition.lowerContentDeferred = false
        transition.dragActive = false
        transition.isFadeTransition = false
        clearVerticalDragSession()
    }

    /// 縦ドラッグの更新を記録し、途絶監視を始める。
    /// 終了処理はPlayerView側の意味付け（最小化／全画面／
    /// キャンセル復帰）をそのまま使うため、クロージャで預かる
    func noteVerticalDragChanged(endHandler: @escaping () -> Void) {
        verticalDragLastUpdate = Date()
        verticalDragEndHandler = endHandler
        guard !verticalDragActive else { return }
        verticalDragActive = true
        verticalDragGeneration += 1
        let generation = verticalDragGeneration
        verticalDragWatchdogTask?.cancel()
        verticalDragWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled,
                      self.verticalDragActive,
                      self.verticalDragGeneration == generation
                else { return }
                // 指を止めたまま保持している場合も含め、
                // 1.2秒更新が無ければ終了を取りこぼしたとみなす。
                // その後に指を動かせば新しいドラッグとして
                // 受け直す（最小化中はジェスチャー側で弾く）
                if Date().timeIntervalSince(
                    self.verticalDragLastUpdate) >= 1.2 {
                    self.recoverVerticalDrag()
                    return
                }
            }
        }
    }

    /// 通常終了／キャンセル補完が終了処理を実行してよいか。
    /// ウォッチドッグが先に終わらせていたら二重実行しない
    func claimVerticalDragEnd() -> Bool {
        guard verticalDragActive else { return false }
        verticalDragActive = false
        verticalDragGeneration += 1
        verticalDragWatchdogTask?.cancel()
        verticalDragWatchdogTask = nil
        verticalDragEndHandler = nil
        return true
    }

    /// 開く／最小化／閉じる等でドラッグ自体が無効になった時の
    /// 後始末。PlayerView側の状態も戻せるよう信号を出す
    private func clearVerticalDragSession() {
        verticalDragWatchdogTask?.cancel()
        verticalDragWatchdogTask = nil
        verticalDragEndHandler = nil
        verticalDragGeneration += 1
        if verticalDragActive {
            verticalDragActive = false
            verticalDragRecoveryCounter += 1
        }
    }

    /// onChanged途絶時の終了補完。預かった終了処理を実行し、
    /// それでも進行度が中間に残っていたらセッション側で
    /// 確定させる（半透明のまま固まらないための最後の保険）
    private func recoverVerticalDrag() {
        guard verticalDragActive else { return }
        let handler = verticalDragEndHandler
        verticalDragActive = false
        verticalDragGeneration += 1
        verticalDragWatchdogTask = nil
        verticalDragEndHandler = nil
        verticalDragRecoveryCounter += 1
        handler?()
        transition.dragActive = false
        guard !isMinimizing else { return }
        if presentedVideo != nil, pageDragProgress != 0 {
            withAnimation(.easeInOut(duration: 0.25)) {
                pageDragProgress = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                [weak self] in
                guard let self, self.presentedVideo != nil,
                      !self.transition.dragActive,
                      self.pageDragProgress == 0 else { return }
                self.endFadeTransition()
            }
        } else if presentedVideo == nil,
                  pageDragProgress != 0, pageDragProgress != 1 {
            pageDragProgress = 1
            endFadeTransition()
        }
    }

    /// 遷移アニメーションOFFのフェード遷移を始める。
    /// ミニ側の中身（映像レイヤー＋下敷き）を先に戻し、
    /// 進行度で不透明度だけを変えられるようにする
    /// （位置・大きさは補間しない）
    func beginFadeTransition() {
        transition.isFadeTransition = true
        miniLayerWarmed = true
        miniRevealed = true
    }

    /// フェード遷移を終える。動画ページ表示中はミニ側の
    /// 中身も外して、透明なまま合成が走らないようにする
    func endFadeTransition() {
        transition.isFadeTransition = false
        if presentedVideo != nil {
            miniLayerWarmed = false
            miniRevealed = false
        }
    }

    /// fromMini=true はミニプレーヤーのタップ拡大（進行度補間）。
    /// それ以外はカードのサムネイル位置から拡大する（公式方式）。
    /// 以前は開く時もミニプレーヤー起点の遷移が流用され、
    /// 右下から画面が現れていた。
    /// 前の動画へ戻る（セッション内履歴）
    func goPreviousVideo(presentsPage: Bool = true) {
        guard canGoPreviousVideo else { return }
        videoHistoryIndex -= 1
        let video = videoHistory[videoHistoryIndex]
        if presentsPage {
            open(video, recordsHistory: false)
        } else {
            switchVideoWithoutPresenting(video,
                                         recordsHistory: false)
        }
    }

    /// 次の動画へ進む。前へで戻った先では元の動画へ進み、
    /// 進み先が無ければ関連一覧の先頭へ（公式方式）
    func goNextVideo(presentsPage: Bool = true) {
        if videoHistoryIndex + 1 < videoHistory.count {
            videoHistoryIndex += 1
            let video = videoHistory[videoHistoryIndex]
            if presentsPage {
                open(video, recordsHistory: false)
            } else {
                switchVideoWithoutPresenting(video,
                                             recordsHistory: false)
            }
        } else if let next = upNext.first(
            where: { $0.id != currentVideo?.id }) {
            if presentsPage {
                open(next)
            } else {
                switchVideoWithoutPresenting(next)
            }
        }
    }

    /// 動画ページを開かずに再生対象だけ切り替える。
    /// ミニ表示中／バックグラウンド中のリモート操作用で、
    /// presentedVideoは変えない（既にページが開いている
    /// 場合だけ中身を新しい動画へ合わせる）
    private func switchVideoWithoutPresenting(
        _ video: VideoItem, recordsHistory: Bool = true) {
        cancelCloseTask()
        let wasMiniClosing = miniClosing
        miniClosing = false
        player.sponsorBlockEnabled = true
        let wasMusicTrack = isMusicTrack
        isMusicTrack = false
        if recordsHistory,
           currentVideo?.id != video.id || wasMusicTrack {
            if videoHistory.isEmpty, let current = currentVideo,
               !wasMusicTrack, current.id != video.id {
                videoHistory = [current]
                videoHistoryIndex = 0
            }
            recordVideoHistory(video)
        }
        LocalWatchHistory.record(video)
        if currentVideo?.id != video.id {
            currentVideo = video
            upNext = []
            player.load(videoID: video.id)
        } else if player.currentVideoID == nil || wasMusicTrack
                    || player.currentAudioOnly {
            player.load(videoID: video.id)
        } else if wasMiniClosing {
            if player.errorMessage != nil {
                player.load(videoID: video.id)
            } else {
                player.play()
            }
        }
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        miniLayerWarmed = false
        cancelExpandDeferral()
        if presentedVideo != nil {
            // ページ自体は開いたまま中身だけ合わせる。
            // 自前スタックはopen()と同じく閉じる
            openCounter += 1
            pageDragProgress = 0
            openProgress = 1
            openSourceFrame = nil
            presentedVideo = video
        }
    }

    /// 拡大遷移の確定タイマー。ドラッグ中は進行度を
    /// 上書きせず、ドラッグが終わるまで先送りする
    private func scheduleExpandProgressSettle(
        generation: Int, videoID: String, delay: Double) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.presentedVideo?.id == videoID,
                  !self.isMinimizing,
                  self.expandGeneration == generation else { return }
            if self.transition.dragActive
                || self.verticalDragActive {
                self.scheduleExpandProgressSettle(
                    generation: generation, videoID: videoID,
                    delay: 0.4)
                return
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.pageDragProgress = 0
                self.openProgress = 1
            }
        }
    }

    /// closeTaskを取り消し、世代を進めて古いタスクの
    /// 後始末が新しい再生へ効かないようにする
    private func cancelCloseTask() {
        closeGeneration += 1
        closeTask?.cancel()
        closeTask = nil
    }

    /// 全画面状態と向きマスクを通常状態へ戻す。
    /// close()・minimize()・Music開始で共通に使う
    private func resetFullscreenState() {
        guard isFullscreen || fullscreenExiting else { return }
        fullscreenExitTask?.cancel()
        fullscreenExitTask = nil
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
        // 設定パネル・その他の動画欄等のオーバーレイも閉じる
        fullscreenTransitionCounter += 1
        OrientationController.setMask([.portrait, .landscape])
    }

    /// 履歴へ積む。進み先がある状態で別の動画を開いたら
    /// 進み先は切り捨てる（ブラウザ方式）
    private func recordVideoHistory(_ video: VideoItem) {
        if videoHistoryIndex >= 0,
           videoHistory[videoHistoryIndex].id == video.id {
            if videoHistory.count > videoHistoryIndex + 1 {
                videoHistory.removeSubrange(
                    (videoHistoryIndex + 1)...)
            }
            return
        }
        if videoHistoryIndex + 1 < videoHistory.count {
            videoHistory.removeSubrange(
                max(videoHistoryIndex + 1, 0)...)
        }
        videoHistory.append(video)
        videoHistoryIndex = videoHistory.count - 1
        // 長時間の視聴で際限なく溜めない
        let overflow = videoHistory.count - 50
        if overflow > 0 {
            videoHistory.removeFirst(overflow)
            videoHistoryIndex -= overflow
        }
    }

    func open(_ video: VideoItem, fromMini: Bool = false,
              recordsHistory: Bool = true) {
        // 遷移に使わない開き方（ミニ起点・既表示）でも、
        // タップ時の記録を残して後から古い位置で拡大しない
        if fromMini || presentedVideo != nil {
            _ = ThumbnailFrameStore.shared.consume(for: video.id)
        }
        cancelCloseTask()
        // 消去フェード中に開き直した場合、close()側で
        // 一時停止したままになるため、同じ動画なら再生へ戻す
        let wasMiniClosing = miniClosing
        miniClosing = false
        // Music再生で切ったSponsorBlockを通常動画では戻す
        player.sponsorBlockEnabled = true
        // Musicの曲を通常動画として開く場合は音声のみ再生を
        // やめて映像付きで読み直す（同じIDでも候補が違う）
        let wasMusicTrack = isMusicTrack
        isMusicTrack = false
        // セッション内履歴へ積む（前へ／次へ用）。
        // 同じ動画の開き直し（ミニ拡大等）では積まない
        if recordsHistory,
           currentVideo?.id != video.id || wasMusicTrack {
            if videoHistory.isEmpty, let current = currentVideo,
               !wasMusicTrack, current.id != video.id {
                videoHistory = [current]
                videoHistoryIndex = 0
            }
            recordVideoHistory(video)
        }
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
        } else if wasMiniClosing {
            // エラーで止まっていた場合は再生でなく読み直す
            // （従来はstop済みで開き直しが再読み込みだった）
            if player.errorMessage != nil {
                player.load(videoID: video.id)
            } else {
                player.play()
            }
        }
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        miniLayerWarmed = false
        cancelExpandDeferral()
        let expandGenerationAtOpen = expandGeneration
        // OFF時はミニタップ以外（サムネイルタップ、最小化
        // フェード中のミニタップ）でも拡大アニメーションに
        // ならないよう、動画ページが閉じている開き方と
        // ミニ起点の開き直しは全てフェードにする
        if !Settings.miniTransitionAnimationEnabled,
           !wasPresented || fromMini {
            // 遷移アニメーションOFF：位置・大きさは補間せず、
            // Musicプレーヤーの進捗と同じく進行度で
            // 不透明度だけを変えるフェードで拡大する
            // （下部コンテンツ・弾幕の遅延復帰もしない）
            openSourceFrame = nil
            openProgress = 1
            beginFadeTransition()
            pageDragProgress = 1
            // animation=nilだけではRootViewの
            // .animation(value: presentedVideo?.id)による
            // 暗黙アニメーションが残り、挿入時のレイアウトが
            // springで補間されてプレーヤーが一瞬上に動いて
            // から下がっていた。フェードは進行度で駆動する
            // ため、挿入自体のアニメーションは完全に止める
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                presentedVideo = video
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentedVideo?.id == video.id,
                      !self.isMinimizing,
                      self.expandGeneration
                        == expandGenerationAtOpen,
                      !self.transition.dragActive,
                      !self.verticalDragActive else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    self.pageDragProgress = 0
                }
            }
            expandTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled,
                      self.presentedVideo?.id == video.id,
                      !self.isMinimizing,
                      self.expandGeneration
                        == expandGenerationAtOpen,
                      self.pageDragProgress == 0 else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.endFadeTransition()
                }
            }
        } else if fromMini, !wasPresented {
            // ミニプレーヤーの実位置・実サイズに重なった姿（進行度1）で
            // 挿入してから0へ進め、枠と映像一体で拡大する。
            // matched geometryは映像部分だけが動いて枠とずれるため使わない
            openSourceFrame = nil
            openProgress = 1
            pageDragProgress = 1
            // 拡大中は描画倍率1倍のままにし、弾幕と下部コンテンツの
            // 復帰を遅らせる。進行度は開始時点で0（最終値）になるため、
            // 進行度判定だけでは開始と同時に全部戻ってしまう
            transition.isExpandingFromMini = true
            transition.lowerContentDeferred = true
            // 挿入時のopacity遷移を無効化（進行度補間だけで見せる。
            // フェードが混ざると動画ページが一瞬浮いて見える）
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                presentedVideo = video
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentedVideo?.id == video.id,
                      self.expandGeneration
                        == expandGenerationAtOpen,
                      !self.transition.dragActive,
                      !self.verticalDragActive else { return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                    self.pageDragProgress = 0
                }
            }
            // 遅らせた復帰を段階的に戻す。下部コンテンツは後半で
            // フェードインさせ、描画倍率と弾幕は拡大がほぼ終わって
            // から戻す（途中で戻すと遷移の重さがそのまま残る）
            expandTask = Task { [weak self] in
                // 一覧の復帰は着地直後（0.55秒）から。
                // 着地の最後の動きと重ねると重くなるため
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard let self, !Task.isCancelled,
                      self.presentedVideo?.id == video.id,
                      !self.isMinimizing,
                      self.expandGeneration
                        == expandGenerationAtOpen else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    self.transition.lowerContentDeferred = false
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled,
                      self.presentedVideo?.id == video.id,
                      !self.isMinimizing,
                      self.expandGeneration
                        == expandGenerationAtOpen else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    self.transition.isExpandingFromMini = false
                }
            }
            // 拡大アニメーションが途中で止まると下部一覧だけ
            // 透明のまま残るため、完了後に進行度を確定させる
            for delay in [0.8, 1.4] {
                scheduleExpandProgressSettle(
                    generation: expandGenerationAtOpen,
                    videoID: video.id, delay: delay)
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
                guard let self, self.presentedVideo?.id == video.id,
                      self.expandGeneration
                        == expandGenerationAtOpen,
                      !self.transition.dragActive,
                      !self.verticalDragActive else { return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                    self.openProgress = 1
                }
            }
            // サムネイル拡大が途中で止まると下部一覧が
            // 出ないまま残るため、完了後に確定させる
            scheduleExpandProgressSettle(
                generation: expandGenerationAtOpen,
                videoID: video.id, delay: 0.8)
        } else {
            pageDragProgress = 0
            openSourceFrame = nil
            openProgress = 1
            withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                presentedVideo = video
            }
        }
    }

    /// ダウンロード済みファイルを開く
    func openLocal(video: VideoItem, fileURL: URL) {
        cancelCloseTask()
        miniClosing = false
        openCounter += 1
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        miniLayerWarmed = false
        cancelExpandDeferral()
        pageDragProgress = 0
        isMusicTrack = false
        // Music再生で切ったSponsorBlockを通常動画では戻す
        // （HDRトグルの有効条件にも使っているため）
        player.sponsorBlockEnabled = true
        // 同じ動画のダウンロード再生でも埋め込みは残さない
        embedVideoID = nil
        currentVideo = video
        // ローカル再生は関連一覧を持たないため、前へ／次へは
        // ここから始める（前の動画の関連を誤って開かない）
        upNext = []
        videoHistory = [video]
        videoHistoryIndex = 0
        // ダウンロード一覧の明示タップなので通常openと
        // 同じく再生開始する
        player.loadFile(url: fileURL, videoID: video.id,
                        autoplay: true)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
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
    func minimize(initialVelocity: Double = 2.5) {
        guard presentedVideo != nil, !isMinimizing else { return }
        // 横全画面（公式埋め込みの縮小ボタン等）から最小化しても
        // 横向き固定のままミニにならないよう、close()と揃えて戻す
        resetFullscreenState()
        if !Settings.miniTransitionAnimationEnabled {
            // 遷移アニメーションOFF：着地までの位置・大きさの
            // 補間はせず、Musicプレーヤーの進捗と同じく
            // 進行度で不透明度だけを変えるフェードで最小化する。
            // miniRevealedを立てて下敷きサムネイルで映像
            // レイヤーの初回フレーム待ちを繋ぐ
            cancelCloseTask()
            miniClosing = false
            cancelExpandDeferral()
            minimizeTask?.cancel()
            isMinimizing = true
            openSourceFrame = nil
            openProgress = 1
            miniBaseOffset = .zero
            beginFadeTransition()
            withAnimation(.easeInOut(duration: 0.25)) {
                pageDragProgress = 1
            }
            minimizeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled,
                      self.isMinimizing else { return }
                self.isMinimizing = false
                // フェード完了時点で動画ページは透明なので、
                // 除去遷移を重ねずアニメーションなしで外す。
                // animation=nilだけではRootViewの暗黙
                // アニメーションが残って位置が補間されるため
                // 完全に止める（拡大側と同じ理由）
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.presentedVideo = nil
                    self.endFadeTransition()
                }
            }
            return
        }
        cancelCloseTask()
        miniClosing = false
        cancelExpandDeferral()
        isMinimizing = true
        miniRevealed = false
        miniLayerWarmed = false
        openSourceFrame = nil
        openProgress = 1
        // 初速度2.5のspringで動き始めのもたつきを無くす
        // （初速度ゼロのspringは加速から入るため引っかかりに
        // 感じる。response 0.5・減衰率1.0相当へ換算した
        // interpolatingSpringで、着地位置より下へは出ない）
        withAnimation(.interpolatingSpring(
            mass: 1, stiffness: 157.9, damping: 25.1,
            initialVelocity: initialVelocity)) {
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
            // 遷移0.5秒に合わせて500msで重ねる（タッチ解除は
            // +80msの0.58秒。700msのままだと着地後も触れなかった）
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled, self.isMinimizing else { return }
            self.miniLayerWarmed = true
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, self.isMinimizing else { return }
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
        resetFullscreenState()
        minimizeTask?.cancel()
        isMinimizing = false
        miniRevealed = false
        miniLayerWarmed = false
        cancelExpandDeferral()
        // ミニプレーヤー表示中はフェードアウトしてから取り除く。
        // currentVideoを即nilにすると階層から外れて
        // アニメーションの余地が無く、いきなり消えて見えていた。
        // ドラッグ消去時は既に薄れている所から更に薄れる
        if showsMiniPlayer, !miniClosing {
            // フェード中は一時停止だけにする。先にstop()すると
            // アイテムが外れて最終フレームが消え、薄れる間
            // ミニプレーヤーが真っ黒になっていた。音は即止め、
            // 後始末（stop）はフェード完了後のfinishCloseで行う
            player.pause()
            withAnimation(.easeOut(duration: 0.25)) {
                miniClosing = true
            }
            cancelCloseTask()
            let generation = closeGeneration
            closeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 260_000_000)
                guard let self, !Task.isCancelled,
                      self.closeGeneration == generation,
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
        cancelCloseTask()
        cancelExpandDeferral()
        presentedVideo = nil
        currentVideo = nil
        isMusicTrack = false
        // セッション内履歴は閉じたら消す
        videoHistory = []
        videoHistoryIndex = -1
        embedVideoID = nil
        clearCommentsRetained()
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
        if UIDevice.current.orientation.isLandscape {
            // 横向きのまま解除したら横向きの動画ページへ戻る
            OrientationController.setMask([.portrait, .landscape])
        } else {
            OrientationController.apply(mask: [.portrait, .landscape],
                                        request: .portrait)
        }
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
                if index >= 8,
                   !interfaceIsLandscape || suppressAutoFullscreen {
                    break
                }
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
        } else {
            // アプリ全体で縦・横どちらも許可する
            mask = [.portrait, .landscape]
        }
        OrientationController.setMask(mask)
    }

    /// インターフェースの実回転を検知して自動で全画面へ／解除する
    /// （公式方式）。動画ページで端末を横にしたら横全画面、
    /// 縦に戻したら解除。ミニプレーヤーや他タブでは何もしない
    private func handleInterfaceOrientationChange() {
        if interfaceIsLandscape {
            // 全画面解除の回転中に横へ回し直した場合も再入する
            // （enterFullscreenは解除中再入に対応済み）
            guard presentedVideo != nil,
                  !isFullscreen || fullscreenExiting,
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
            // 解除中に端末を横へ回し直したが、インターフェースが
            // まだ横向きのままで回転イベントが来ない場合も再入する
            // （手動解除の抑止中は入らない）
            if fullscreenExiting, !suppressAutoFullscreen,
               presentedVideo != nil {
                enterFullscreen(auto: true)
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
        // 解除中は触らない（解除タスクをキャンセルすると
        // 解除が完了しなくなる）
        guard isFullscreen, !fullscreenExiting else { return }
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
        guard isFullscreen, !fullscreenExiting else { return }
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

    /// PiPコントローラを持ってよい状態か。手動PiP
    /// ボタンは無いので、自動PiP ON・BG再生ON・
    /// Musicでない時だけコントローラを持つ。OFFでも
    /// コントローラがあると、canStartAuto=falseでも
    /// システムがPiP窓を出す実機例があったため
    /// （2026-12-26診断 blocked=true didStartStopped=true）
    private var piPAllowed: Bool {
        Settings.autoPiP && Settings.backgroundPlayback
            && !isMusicTrack
    }

    /// PiPコントローラを全部破棄する。delegateを切り、
    /// システム自動開始も切ってから参照を手放す。
    /// レイヤー自体は保持し、設定ONに戻したら
    /// refreshPiPControllerAvailabilityで作り直す
    private func destroyPiPControllers() {
        allPiPControllers.removeAll { $0.controller == nil }
        var controllers = allPiPControllers
            .compactMap(\.controller)
        if let pipController,
           !controllers.contains(where: {
               $0 === pipController
           }) {
            controllers.append(pipController)
        }
        for controller in controllers {
            controller
                .canStartPictureInPictureAutomaticallyFromInline
                = false
            controller.delegate = nil
            if controller.isPictureInPictureActive {
                controller.stopPictureInPicture()
            }
        }
        pipController = nil
        allPiPControllers = []
        explicitPiPStartAt = nil
        explicitPiPController = nil
        blockedPiPController = nil
        restorePresentedOnPiPStop = false
    }

    /// 保持中のレイヤーからコントローラを作る
    /// （許可状態で未生成の時だけ）。生成直後に
    /// システム自動開始を切り、開始は明示開始だけにする
    private func ensurePiPController() {
        guard piPAllowed, pipController == nil,
              let layer = pipPlayerLayer,
              AVPictureInPictureController
                .isPictureInPictureSupported()
        else { return }
        let controller =
            AVPictureInPictureController(playerLayer: layer)
        controller?
            .canStartPictureInPictureAutomaticallyFromInline
            = false
        controller?.delegate = self
        pipController = controller
        if let controller {
            allPiPControllers.append(
                WeakPiPController(controller))
        }
    }

    /// 設定変更・非アクティブ化時の反映。許可状態なら
    /// コントローラを用意してシステム自動開始を切り、
    /// 不許可ならコントローラ自体を破棄する
    func refreshPiPControllerAvailability() {
        if piPAllowed {
            ensurePiPController()
            allPiPControllers.removeAll {
                $0.controller == nil
            }
            for entry in allPiPControllers {
                entry.controller?
                    .canStartPictureInPictureAutomaticallyFromInline
                    = false
            }
            pipController?
                .canStartPictureInPictureAutomaticallyFromInline
                = false
        } else {
            destroyPiPControllers()
        }
        // 映像トラック無効化の診断行と同じ枠のため、
        // 既存行があれば残して併記する
        let line = "autoPiP: setting=\(Settings.autoPiP) "
            + "allowed=\(piPAllowed) "
            + "systemAuto=false "
            + "controllers=\(allPiPControllers.count)"
        if let existing = Diag.body(Diag.background),
           existing.contains("backgroundVideoTrack:") {
            let head = existing
                .components(separatedBy: " / autoPiP:").first
                ?? existing
            Diag.record(Diag.background,
                        head + " / " + line)
        } else {
            Diag.record(Diag.background, line)
        }
    }

    /// 旧名。RootViewの非アクティブ／BG移行時呼び出し用。
    /// 実体は許可状態に応じた生成／破棄＋自動開始オフ
    func disableSystemAutoPiP() {
        refreshPiPControllerAvailability()
    }

    /// 表示中のプレーヤーレイヤーを登録（明示開始の起点）。
    /// レイヤーは設定ONへ戻した時の再生成用に保持するが、
    /// 不許可状態ではコントローラを作らない。レイヤーが
    /// 差し替わったら古いコントローラは破棄して作り直す
    /// （古い方が残るとシステム開始の起点になり得る）
    func registerPiPLayer(_ layer: AVPlayerLayer) {
        let sameLayer = pipPlayerLayer === layer
        pipPlayerLayer = layer
        guard piPAllowed else {
            destroyPiPControllers()
            return
        }
        if sameLayer, pipController != nil {
            refreshPiPControllerAvailability()
            return
        }
        destroyPiPControllers()
        ensurePiPController()
        refreshPiPControllerAvailability()
    }

    /// PiP開始はこの明示開始だけ（システム自動開始は
    /// 常時false）。自動開始の可否は呼び出し側
    /// startPiPIfPlaying の設定ガードで決める。
    /// 開始前に印を付け、willStartの二重防御で
    /// システム側の開始と区別する
    func startPiP() {
        guard piPAllowed, let pipController,
              !pipController.isPictureInPictureActive,
              player.currentVideoID != nil else { return }
        restorePresentedOnPiPStop = presentedVideo != nil
        // 明示開始が古いブロック印より優先する
        if blockedPiPController === pipController {
            blockedPiPController = nil
        }
        explicitPiPStartAt = Date()
        explicitPiPController = pipController
        // willStartが来ないまま印が残り、次のシステム開始を
        // 明示開始と誤認しないよう期限で消す
        let startedAt = explicitPiPStartAt
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 10) { [weak self] in
            guard let self,
                  self.explicitPiPStartAt == startedAt else { return }
            self.explicitPiPStartAt = nil
            self.explicitPiPController = nil
        }
        pipController.startPictureInPicture()
    }

    /// アプリへ戻ったらPiPを畳んで元の画面へ戻す。
    /// アイコンから戻っただけではPiP窓が浮いたままになるため、
    /// 前面復帰のタイミングで明示的に止める
    func stopPiPOnForeground() {
        guard let pipController,
              pipController.isPictureInPictureActive else { return }
        if restorePresentedOnPiPStop, let video = currentVideo {
            cancelExpandDeferral()
            pageDragProgress = 0
            presentedVideo = video
        }
        pipController.stopPictureInPicture()
    }

    /// アプリがバックグラウンドへ移る時、再生中なら
    /// 明示的にPiP開始する（自動PiPの唯一の開始経路）
    func startPiPIfPlaying() {
        // 設定OFF・BG再生OFF・停止中は開始しない
        guard Settings.autoPiP, Settings.backgroundPlayback,
              player.isPlaying else { return }
        // 設定ONへ切り替えた直後等、レイヤー登録が
        // 無くても保持中レイヤーから作って開始する
        ensurePiPController()
        startPiP()
    }

    /// PiP無しのバックグラウンド音声継続に入る前に、
    /// 映像トラックだけ先に無効化する。映像描画が止まる
    /// 切り替えで音声まで一瞬止まるのを避けるため、
    /// バックグラウンド化を待たず非アクティブ化で呼ぶ。
    /// 自動PiP ON・PiP中・Music・音声のみ再生は触らない
    func disableVideoTracksForBackgroundIfNeeded() {
        guard Settings.backgroundPlayback, !Settings.autoPiP,
              !isMusicTrack, !player.currentAudioOnly,
              player.currentVideoID != nil,
              pipController?.isPictureInPictureActive != true
        else { return }
        player.setVideoTracksDisabledForBackground(true)
    }

    /// 前面復帰で映像トラックを再有効化する。
    /// 無効化していなければ何もしない
    func restoreVideoTracksAfterForeground() {
        if player.videoTracksDisabledForBackground {
            player.setVideoTracksDisabledForBackground(false)
        }
        // ライブを放置して戻ると古い再生位置が期限切れで
        // 再生できなくなるため、エラー・終了時は読み直す
        if let video = currentVideo, video.isLive,
           player.errorMessage != nil || player.ended {
            player.load(videoID: video.id)
        }
    }

    // MARK: AVPictureInPictureControllerDelegate

    /// PiP開始直前。開始時の設定等を診断へ残し、
    /// 二重防御として、明示開始でないのに自動PiP OFF／
    /// BG再生OFF／Musicの場合は即止める。システム自動開始は
    /// 常時falseのはずだが、実機で設定OFF・canStartAuto=false
    /// でもPiP窓が出たため（2026-12-26診断）。
    /// 窓が出る前に止められるよう、メインスレッドで来たら
    /// その場で処理する
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handlePiPWillStart(pictureInPictureController)
            }
        } else {
            Task { @MainActor in
                handlePiPWillStart(pictureInPictureController)
            }
        }
    }

    private func handlePiPWillStart(
        _ controller: AVPictureInPictureController) {
        allPiPControllers.removeAll { $0.controller == nil }
        // 明示開始の印と照合して消費する
        let explicit = controller === explicitPiPController
            && explicitPiPStartAt.map {
                Date().timeIntervalSince($0) < 10
            } == true
        if controller === explicitPiPController {
            explicitPiPStartAt = nil
            explicitPiPController = nil
        }
        if explicit, blockedPiPController === controller {
            blockedPiPController = nil
        }
        let blocked = !explicit
            && (!Settings.autoPiP
                || !Settings.backgroundPlayback
                || isMusicTrack)
        // BG再生行（backgroundVideoTrack／autoPiP）と
        // 上書きし合わないよう、開始記録は専用キーへ
        Diag.record(
            Diag.pip,
            "pipStart: autoPiP=\(Settings.autoPiP) "
                + "bgPlayback=\(Settings.backgroundPlayback) "
                + "music=\(isMusicTrack) "
                + "canStartAuto="
                + "\(controller.canStartPictureInPictureAutomaticallyFromInline) "
                + "current=\(controller === pipController) "
                + "controllers=\(allPiPControllers.count) "
                + "background="
                + "\(UIApplication.shared.applicationState == .background) "
                + "explicit=\(explicit) blocked=\(blocked)")
        if blocked {
            // 終了時に動画ページを開き直さない。
            // willStartのstopが効かない場合に備え保持し、
            // didStartでも止め直す
            restorePresentedOnPiPStop = false
            blockedPiPController = controller
            controller.stopPictureInPicture()
            // willStart時点のstopで開始自体が取り消されると
            // didStopが来ず印が残り、次の正規PiPまで止めて
            // しまうため、期限で消す（開始してしまった場合は
            // didStartで止め直し済みで、復帰抑止は
            // restorePresentedOnPiPStop=falseが担う）
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 3) { [weak self] in
                guard let self,
                      self.blockedPiPController === controller
                else { return }
                self.blockedPiPController = nil
            }
        }
    }

    /// PiP開始完了。二重防御で止めたはずのコントローラが
    /// 開始してしまったら、ここでも止め直す
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handlePiPDidStart(pictureInPictureController)
            }
        } else {
            Task { @MainActor in
                handlePiPDidStart(pictureInPictureController)
            }
        }
    }

    private func handlePiPDidStart(
        _ controller: AVPictureInPictureController) {
        guard controller === blockedPiPController else { return }
        if let existing = Diag.body(Diag.pip) {
            Diag.record(Diag.pip,
                        existing + " didStartStopped=true")
        }
        controller.stopPictureInPicture()
    }

    /// PiP開始失敗。明示開始の印と保持を消す
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            if pictureInPictureController
                === explicitPiPController {
                explicitPiPStartAt = nil
                explicitPiPController = nil
            }
            if pictureInPictureController
                === blockedPiPController {
                blockedPiPController = nil
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            // 二重防御で止めたPiPでは動画ページを開き直さない
            if pictureInPictureController
                !== blockedPiPController,
               restorePresentedOnPiPStop, let video = currentVideo {
                cancelExpandDeferral()
                pageDragProgress = 0
                presentedVideo = video
            }
            completionHandler(true)
        }
    }

    /// PiPをバックグラウンドで閉じて音声だけ継続する形でも、
    /// 映像描画の停止で音が一瞬止まらないよう映像を止める。
    /// アプリへ戻る形（前面）では触らない。自動PiP設定に
    /// 関わらず、PiPが終わった後の音声継続が対象
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            if pictureInPictureController
                === blockedPiPController {
                blockedPiPController = nil
            }
            guard UIApplication.shared.applicationState
                    == .background,
                  Settings.backgroundPlayback,
                  !isMusicTrack, !player.currentAudioOnly,
                  player.currentVideoID != nil else { return }
            player.setVideoTracksDisabledForBackground(true)
        }
    }
}

/// AVPlayerLayer を載せるだけのビュー。レイヤーを外に渡せる（PiP用）。
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var zoomed: Bool = false
    /// 遷移・ミニ中は描画倍率を落とす（取得画質は変えない）
    var reducedRenderScale: Bool = false
    var onLayerReady: ((AVPlayerLayer) -> Void)? = nil

    final class Coordinator {
        weak var reportedLayer: AVPlayerLayer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// レイヤーが差し替わった時だけ外へ渡す。updateUIViewの
    /// たびに渡すと、受け側の@State更新で再評価が循環する
    private func reportLayer(_ layer: AVPlayerLayer,
                             coordinator: Coordinator) {
        guard coordinator.reportedLayer !== layer else { return }
        coordinator.reportedLayer = layer
        // make/updateUIView中（view更新中）に受け側の@Stateや
        // セッションの@Publishedを変えると再評価が循環するため、
        // 通知は次のメインループへ遅らせる。その間にビューが
        // 外れていたら（dismantleで印が消える）通知しない
        let callback = onLayerReady
        DispatchQueue.main.async {
            guard coordinator.reportedLayer === layer else { return }
            callback?(layer)
        }
    }

    static func dismantleUIView(_ uiView: PlayerUIView,
                                coordinator: Coordinator) {
        if coordinator.reportedLayer === uiView.playerLayer {
            coordinator.reportedLayer = nil
        }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        reportLayer(view.playerLayer,
                    coordinator: context.coordinator)
        view.playerLayer.videoGravity = zoomed ? .resizeAspectFill : .resizeAspect
        // 背景は透明にし、下に敷いた黒／サムネイルを見せる。
        // レイヤー自体が黒いと、差し替え直後の初回フレーム待ちが
        // 黒点滅になる（下のサムネイルで繋ぐ）
        view.backgroundColor = .clear
        view.playerLayer.backgroundColor = UIColor.clear.cgColor
        return view
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        reportLayer(uiView.playerLayer,
                    coordinator: context.coordinator)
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
        let scale: CGFloat = reducedRenderScale ? 1 : 3
        if uiView.playerLayer.contentsScale != scale {
            uiView.playerLayer.contentsScale = scale
        }
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}


/// 公式埋め込みのWKWebViewを動画ページ側とミニ側で共有する。
/// 別々にEmbedPlayerViewを作ると最小化／拡大のたびWKWebViewが
/// 作り直されて最初から再生されていたため、同一実体を
/// 付け替えて再生位置を引き継ぐ。終了時は
/// PlaybackSession.embedVideoIDがnilになる所でreleaseする
private final class SharedEmbedPlayer {
    static let shared = SharedEmbedPlayer()
    private var webView: WKWebView? = nil
    private var videoID: String? = nil

    func view(for videoID: String) -> WKWebView {
        if let webView {
            if self.videoID != videoID {
                self.videoID = videoID
                load(webView, videoID: videoID)
            }
            return webView
        }
        let config = WKWebViewConfiguration()
        // ログイン状態を残さずアカウントと結び付けない
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        webView = view
        self.videoID = videoID
        load(view, videoID: videoID)
        return view
    }

    /// 埋め込み終了時に止めて捨てる（保持したままだと
    /// 画面外で音だけ鳴り続ける）
    func release() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        videoID = nil
    }

    /// ホスト（ページ側／ミニ側）から外れた時の後始末。
    /// 最小化／拡大では同じ更新の中で付け替え先のホストが
    /// 同一WKWebViewを受け取るため、即時ではなく次の
    /// メインループで「どこにも付いていない」場合だけ捨てる
    /// （再読み込みでエラーが消えた時など、付け替え先が
    /// 無いまま外れた場合に音を残さないため）
    func releaseIfDetached(_ view: WKWebView) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.webView === view,
                  view.superview == nil else { return }
            self.release()
        }
    }

    private func load(_ view: WKWebView, videoID: String) {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0;background:#000}iframe{width:100%;height:100%;border:0}</style>
        </head><body>
        <iframe src="https://www.youtube-nocookie.com/embed/\(videoID)?autoplay=1&playsinline=1&rel=0"
          allow="autoplay; encrypted-media; picture-in-picture" allowfullscreen></iframe>
        </body></html>
        """
        view.loadHTMLString(
            html,
            baseURL: URL(string: "https://www.youtube-nocookie.com/"))
    }
}

/// SharedEmbedPlayerの同一WKWebViewを載せるだけのビュー
private struct SharedEmbedPlayerView: UIViewRepresentable {
    let videoID: String

    func makeUIView(context: Context) -> WKWebView {
        SharedEmbedPlayer.shared.view(for: videoID)
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        // 動画が替わっていたら同一WKWebViewへ読み直す
        _ = SharedEmbedPlayer.shared.view(for: videoID)
    }

    static func dismantleUIView(_ uiView: WKWebView,
                                coordinator: ()) {
        SharedEmbedPlayer.shared.releaseIfDetached(uiView)
    }
}

/// サムネイル下敷きを、行き先レイヤーの初回フレームが
/// 準備できるまで保持する。固定時間で外すと、停止中など
/// フレーム未着の時にサムネイルが黒へ溶けて点滅していた。
/// 準備できても最低0.35秒は置き、最大2秒で諦める。
/// キャンセル時はfalseを返す
@MainActor
private func waitForThumbnailFrameReady(
    layer: () -> AVPlayerLayer?) async -> Bool {
    let start = Date()
    while true {
        if Task.isCancelled { return false }
        let elapsed = Date().timeIntervalSince(start)
        if elapsed >= 2 { return true }
        if elapsed >= 0.35,
           layer()?.isReadyForDisplay == true {
            return true
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}

/// 動画レイヤー上のジェスチャー（コントロールボタンより下に置く）。
/// ボタン類のタップを奪わないよう、オーバーレイの背景は hit test を通す前提。
struct PlayerGestureLayer: View {
    @EnvironmentObject private var session: PlaybackSession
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
    /// タップ列の開始時点のコントロール表示状態。
    /// やや遅いダブルタップでは2回目のシングルタップ判定も
    /// 通って表示が反転するため、ダブルタップ確定時に
    /// この状態へ戻す
    @State private var controlsBeforeTapSequence: Bool? = nil
    @State private var tapSequenceStart: Date? = nil
    /// 横優勢と判定して無視中のタッチか（離すまで縦プルに
    /// 移らない。斜めスクロールで途中で縦成分が勝っても
    /// 追従が始まらないようにする）
    @State private var verticalDragIgnored = false
    /// 縦ドラッグが始まったか。一度縦方向と判定したら、途中で
    /// 横成分が勝っても追従を止めない（指のぶれでプルが
    /// 引っかかったり、止まってから跳んだりするのを防ぐ）
    @State private var verticalDragActive = false
    @State private var pendingHideTask: Task<Void, Never>? = nil
    /// ジェスチャーがシステム都合でキャンセルされると
    /// onEndedが呼ばれないことがある。GestureStateは
    /// 終了・キャンセルのどちらでも自動で戻るため、
    /// その変化で取りこぼした終了処理を補う
    /// （半透明のまま固まるのを防ぐ）
    @GestureState private var verticalTouchActive = false
    @GestureState private var boostTouchActive = false
    /// キャンセル時に終了判定へ渡す最後のドラッグ量
    @State private var lastVerticalDown: CGFloat = 0
    @State private var lastVerticalPredicted: CGFloat = 0

    /// 縦ドラッグ終了処理を一度だけ実行する。
    /// 通常終了とキャンセル補完のどちらが先に来ても、
    /// verticalDragActiveを先に落とすことで二重実行しない
    private func finishVerticalDrag(down: CGFloat,
                                    predicted: CGFloat) {
        guard verticalDragActive else { return }
        verticalDragActive = false
        // セッション側ウォッチドッグが先に終了処理を
        // 実行していたら、ここでは二重実行しない
        guard session.claimVerticalDragEnd() else { return }
        onVerticalDragEnded?(down, predicted)
    }

    /// 長押し倍速の後始末。キャンセルで終了を取りこぼしても
    /// 倍速が残って以後のプルを弾き続けないようにする
    private func finishBoost() {
        boostTask?.cancel()
        boostTask = nil
        if isBoosting {
            isBoosting = false
            controller.setBoosting(false)
        }
    }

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
            // lastTapDate判定で表示状態を変えない。±10秒の累積表示中も
            // 継続タップで表示状態を変えず、最初のダブルタップで
            // 開いた／閉じた状態を維持する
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
                    if seekIndicator != nil {
                        // ±10秒を継続中。表示状態は切り替えず、
                        // 表示中なら自動非表示だけ先送りする
                        pendingHideTask?.cancel()
                        pendingHideTask = nil
                        if controlsVisible {
                            onShowControls()
                        }
                        return
                    }
                    if UserDefaults.standard.bool(
                        forKey: Settings.tapDelayKey) {
                        pendingHideTask?.cancel()
                        let show = !controlsVisible
                        pendingHideTask = Task {
                            try? await Task.sleep(
                                nanoseconds: 250_000_000)
                            guard !Task.isCancelled else { return }
                            if show { onShowControls() }
                            else { onHideControls() }
                        }
                        return
                    }
                    // ダブルタップ列の途中（2回目のシングル判定）
                    // では開始時点の状態を上書きしない
                    if tapSequenceStart.map({
                        now.timeIntervalSince($0) > 0.4
                    }) ?? true {
                        controlsBeforeTapSequence = controlsVisible
                        tapSequenceStart = now
                    }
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
                        pendingHideTask?.cancel()
                        pendingHideTask = nil
                        // 最初のダブルタップは開閉も通し、
                        // 結果的に最初の状態へ戻す。継続は
                        // スキップだけ（seekIndicator判定）
                        if seekIndicator == nil,
                           !UserDefaults.standard.bool(
                               forKey: Settings.tapDelayKey) {
                            // 1回目（と遅い場合は2回目）のシングル
                            // タップで切り替わった分を、タップ列の
                            // 開始時点の状態へ戻す
                            if let before =
                                controlsBeforeTapSequence,
                               tapSequenceStart.map({
                                   Date().timeIntervalSince($0)
                                       < 0.6
                               }) ?? false {
                                if before {
                                    onShowControls()
                                } else {
                                    onHideControls()
                                }
                            } else if controlsVisible {
                                onHideControls()
                            } else {
                                onShowControls()
                            }
                            controlsBeforeTapSequence = nil
                            tapSequenceStart = nil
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
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($boostTouchActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        guard tapsEnabled else { return }
                        // 倍速中は移動で解除しない。離すまで倍速のまま
                        guard !isBoosting else { return }
                        // 一時停止中は「2x」表示もプル塞ぎもしない
                        guard controller.isPlaybackActive else {
                            boostTask?.cancel()
                            boostTask = nil
                            return
                        }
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
                                  controller.isPlaybackActive,
                                  !verticalDragActive else { return }
                            isBoosting = true
                            controller.setBoosting(true)
                        }
                    }
                    .onEnded { _ in
                        finishBoost()
                    }
            )
            // 縦ドラッグで指追従遷移（上=全画面 / 下=最小化・全画面解除、公式方式）
            .simultaneousGesture(
                // 判定距離が長いと、指を動かし始めてからプレーヤーが
                // 動き出すまで間が空き、その分だけ一気に跳んで
                // 引っかかったように感じるため短くする
                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .updating($verticalTouchActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        // 長押し倍速中はプルを受け付けない。倍速は
                        // 移動で解除されないため、同じタッチの途中で
                        // プルが始まって跳ぶこともない。
                        // 最小化が始まった後の継続ドラッグも受けない
                        // （進行度を書き戻して半透明で固まるため）
                        guard !isBoosting,
                              !session.isMinimizing,
                              !verticalDragIgnored else { return }
                        if !verticalDragActive {
                            guard abs(downAmount(value.translation))
                                    > abs(sideAmount(value.translation))
                            else {
                                // 最初の判定で横優勢なら、この
                                // タッチでは縦プルに移らない
                                verticalDragIgnored = true
                                return
                            }
                            verticalDragActive = true
                            // プルが先に始まったら倍速判定は取り消す
                            boostTask?.cancel()
                            boostTask = nil
                        }
                        lastVerticalDown =
                            downAmount(value.translation)
                        lastVerticalPredicted = downAmount(
                            value.predictedEndTranslation)
                        // 終了処理ごとセッションへ預け、ビューが
                        // 作り直されてもウォッチドッグで補完できる
                        // ようにする
                        let down = lastVerticalDown
                        let endHandler = onVerticalDragEnded
                        // ウォッチドッグ補完では予測量を使わない。
                        // 保持中に古い勢いで最小化／全画面化しない
                        // よう、実量だけで判定させる
                        session.noteVerticalDragChanged {
                            endHandler?(down, down)
                        }
                        onVerticalDragChanged?(lastVerticalDown)
                    }
                    .onEnded { value in
                        verticalDragIgnored = false
                        // 縦ドラッグとして始まっていないもの（横移動等）で
                        // 終了処理を走らせない
                        finishVerticalDrag(
                            down: downAmount(value.translation),
                            predicted: downAmount(
                                value.predictedEndTranslation))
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
            // キャンセルでonEndedを取りこぼした場合の補完。
            // 通常終了では先に後始末済みのため何もしない
            .onChange(of: verticalTouchActive) { _, active in
                guard !active else { return }
                verticalDragIgnored = false
                finishVerticalDrag(down: lastVerticalDown,
                                   predicted: lastVerticalPredicted)
            }
            // 再生が止まったら倍速表示・ロックも終わらせる
            .onChange(of: controller.isPlaybackActive) { _, active in
                if !active { finishBoost() }
            }
            .onChange(of: boostTouchActive) { _, active in
                guard !active else { return }
                finishBoost()
            }
            // ビュー同一性が変わって作り直される場合も、
            // 旧ビューが消える時点で終了処理を確定させる
            .onDisappear {
                verticalDragIgnored = false
                finishVerticalDrag(down: lastVerticalDown,
                                   predicted: lastVerticalPredicted)
                finishBoost()
            }
    }
}


/// 公式方式シークバー：通常はつまみ無しの細い赤バー、
/// ドラッグ中だけ白丸と太いバーになる。ドラッグ中は白丸だけが
/// 動き、赤バーは開始位置に残る（確定で赤バーが移動）。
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
    /// ライブで長さ不明でも赤いバーを出す
    var isLive: Bool = false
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
    /// スライド中に今いるチャプター番号。節目を跨いだ時だけ
    /// 軽く振動させるため、前回の番号を覚えておく
    @State private var scrubChapterIndex: Int? = nil
    @State private var chapterFeedback = UISelectionFeedbackGenerator()
    /// タッチ中か。キャンセルでonEndedが来なくても
    /// GestureStateは自動で戻るため、その変化で
    /// スクラブ終了（シーク確定含む）を補う
    @GestureState private var scrubTouchActive = false

    /// スクラブ終了。確定を先に伝えてから状態を解く
    /// （赤バーが開始位置からシーク先へ直接移る）
    private func finishScrub() {
        let wasActive = dragActive
        if wasActive, duration > 0 {
            onSeek(scrubValue)
        }
        dragActive = false
        dragIgnored = false
        dragStartOffset = 0
        dragBaseTime = nil
        scrubChapterIndex = nil
        isScrubbing = false
    }

    /// 指定位置のチャプター番号（最初のチャプターより前は-1）
    private func chapterIndex(at time: Double) -> Int {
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
        return lo - 1
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            // 赤バーはドラッグ開始位置に残し、白丸だけが
            // スライド先（scrubValue）へ動く。元いた場所が
            // 分かるようにするため。確定後はcurrentTimeが
            // シーク先へ更新され、赤バーも移動する
            let barTime = isScrubbing
                ? (dragBaseTime ?? currentTime) : currentTime
            let barFraction = duration > 0
                ? min(max(barTime / duration, 0), 1)
                : (isLive ? 1 : 0)
            let knobFraction = duration > 0
                ? min(max(scrubValue / duration, 0), 1) : 0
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
                    .frame(width: width * min(max(bufferedFraction, barFraction), 1),
                           height: isScrubbing ? 5 : 3)
                barShape
                    .fill(YTColor.red)
                    .frame(width: width * barFraction,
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
                        .offset(x: min(max(width * knobFraction - 7, 0),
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
                    .updating($scrubTouchActive) { _, state, _ in
                        state = true
                    }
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
                            scrubChapterIndex = chapterIndex(
                                at: scrubValue)
                            chapterFeedback.prepare()
                        }
                        isScrubbing = true
                        let delta = Double((value.translation.width
                                            - dragStartOffset) / width)
                            * duration
                        scrubValue = min(max((dragBaseTime ?? 0) + delta, 0),
                                         duration)
                        // チャプターの節目を跨いだ時だけ軽く振動
                        if !chapters.isEmpty {
                            let index = chapterIndex(at: scrubValue)
                            if let previous = scrubChapterIndex,
                               index != previous {
                                chapterFeedback.selectionChanged()
                                chapterFeedback.prepare()
                            }
                            scrubChapterIndex = index
                        }
                    }
                    .onEnded { _ in
                        finishScrub()
                    }
            )
            .animation(.easeOut(duration: 0.15), value: isScrubbing)
            // キャンセルでonEndedが来ない場合の補完。
            // 通常終了ではfinishScrub済みのため何もしない
            // （dragActiveが落ちている）。確定は落とさない
            .onChange(of: scrubTouchActive) { _, active in
                guard !active, dragActive || dragIgnored
                        || isScrubbing else { return }
                finishScrub()
            }
            // ジェスチャーがキャンセルされてonEndedが来ない
            // 場合にスクラブ状態が残らないよう、消える時に戻す
            .onDisappear {
                dragActive = false
                dragIgnored = false
                dragBaseTime = nil
                scrubChapterIndex = nil
                isScrubbing = false
            }
        }
        // 枠沿いでも指判定は上に18pt取る（バー自体は下端）。
        // 以前は24ptで、その分だけ時間・矢印の列が上に浮いていた
        .frame(height: flushBottom ? 18 : 28)
        // VoiceOver: 上下スワイプで10秒ずつシークできるように
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("再生位置"))
        .accessibilityValue(duration > 0
            ? Format.timeLabel(isScrubbing ? scrubValue
                               : currentTime)
                + " / " + Format.timeLabel(duration)
            : L("ライブ"))
        .accessibilityAdjustableAction { direction in
            guard duration > 0 else { return }
            let base = isScrubbing ? scrubValue : currentTime
            let delta: Double = direction == .increment ? 10 : -10
            let target = min(max(base + delta, 0), duration)
            scrubValue = target
            onScrubStart()
            onSeek(target)
        }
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
    var isLive: Bool = false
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
                    isLive: isLive,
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
        if isLive, let behind = clock.liveBehind {
            // ライブは端からの遅れを表示する
            Text(behind < 1
                 ? L("ライブ")
                 : "-" + Format.timeLabel(behind))
        } else {
            Text(Format.timeLabel(isScrubbing ? scrubState.value
                                  : clock.currentTime)
                 + (isLive ? ""
                    : " / " + Format.timeLabel(controller.duration)))
        }
    }
}

/// 現在のチャプター名（位置更新でこのビューだけ再描画）
struct CurrentChapterLabelView: View {
    @ObservedObject var controller: PlayerController
    @ObservedObject var clock: PlaybackClock
    @ObservedObject var scrubState: ScrubState
    var isScrubbing: Bool

    var body: some View {
        // 位置更新で再評価されるよう明示的に読む。
        // スライド中は指先位置のチャプター名へ即時追従する
        let _ = clock.currentTime
        let chapter = isScrubbing
            ? controller.chapter(at: scrubState.value)
            : controller.currentChapter
        if let chapter {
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
    var isLive: Bool = false
    var showsBuffer: Bool = true

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // 地色・バッファ色はプレーヤーのシークバーと同色
                // （以前は不透明グレーで、差し替え時に色が変わって
                // 見えていた）
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                if showsBuffer {
                    Rectangle()
                        .fill(Color.white.opacity(0.6))
                        .frame(width: geo.size.width * buffered)
                }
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
        guard isCurrent else { return 0 }
        // ライブで長さ不明でも赤い線を全幅出す
        guard controller.duration > 0 else {
            return isLive ? 1 : 0
        }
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
        .ytFrostedCapsule()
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
    /// 押下表示。GestureStateは終了・キャンセルのどちらでも
    /// 自動で戻るため、キャンセルで押し込み表示が残らない
    @GestureState private var pressed = false
    @State private var actionFired = false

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
                    .updating($pressed) { _, state, _ in
                        state = true
                    }
                    .onChanged { _ in
                        guard !actionFired else { return }
                        actionFired = true
                        action()
                    }
                    .onEnded { _ in
                        actionFired = false
                    }
            )
            // キャンセルでonEndedが来なくても次回押せるように
            .onChange(of: pressed) { _, isPressed in
                if !isPressed { actionFired = false }
            }
            .onDisappear { actionFired = false }
            // VoiceOver: ボタンとして読み上げ・実行できるように
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L(isEnded ? "もう一度見る"
                                  : isPlaying ? "一時停止" : "再生"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// 字幕オーバーレイ。CaptionStateだけを購読し、字幕行の
/// 切替でPlayerView全体が再評価されないようにする。
/// 位置は下固定で、コントロール表示中はフェードで消す
/// （上に逃がすと表示切替のたびに跳ねて煩わしいため）
struct CaptionOverlayView: View {
    @ObservedObject var captionState: CaptionState
    var isFullscreenMode: Bool
    var showControls: Bool

    var body: some View {
        if let caption = captionState.text {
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
                    .padding(.bottom,
                             isFullscreenMode ? 16 : 12)
            }
            .opacity(showControls ? 0 : 1)
            .animation(.easeInOut(duration: showControls
                                  ? (isFullscreenMode ? 0.15 : 0.12)
                                  : 0.08),
                       value: showControls)
            .allowsHitTesting(false)
        }
    }
}

/// インライン／横全画面共通の単一プレーヤー＋コントロール
/// （公式寄せ：中央再生、右上設定、下部シーク＋全画面）。
/// 枠の大きさ・位置は親（VideoView）が決め、全画面時は同じ
/// ビュー／AVPlayerLayerのまま枠を画面いっぱいへ広げる。
/// コントロール配置と縦ドラッグの意味だけモードで切り替えるため、
/// 回転でレイヤーが張り替わらず映像が途切れない
/// 指追従遷移の外枠変換。進行度とミニ位置だけを購読し、
/// 角丸・縁取り・拡大率・位置を付ける。プレーヤー本体が
/// 進行度を購読しないための切り分けで、ドラッグ中は
/// このモディファイアだけが毎フレーム再評価される
private struct MiniTransitionTransformModifier: ViewModifier {
    @ObservedObject var drag: PageDragProgressState
    @ObservedObject var flags: PageTransitionFlagsState
    @ObservedObject var miniOffset: MiniOffsetState
    var fullscreenPull: CGFloat
    var isScrubbing: Bool
    var isFullscreenMode: Bool
    var miniRestingFrame: CGRect
    var safeTop: CGFloat
    var safeBottom: CGFloat
    var showMiniButtons: Bool
    var showMiniPlayButton: Bool = true
    var isPlaying: Bool
    /// プレーヤー枠の実幅。横画面インラインは画面幅より
    /// 狭いため、画面幅基準だと着地幅がミニ幅240とずれる
    var frameWidth: CGFloat = 0

    /// ミニプレーヤーの寸法（幅240の16:9）
    private var miniSize: CGSize {
        CGSize(width: 240, height: 240 * 9.0 / 16.0)
    }
    /// 遷移進行度（スプリングの行き過ぎで1を超えても
    /// 着地位置より下＝タブバーへ侵入しないよう丸める）
    private var progress: CGFloat {
        // フェード遷移（遷移アニメーションOFF）では進行度を
        // 不透明度だけに使い、位置・大きさは補間しない
        flags.isFadeTransition
            ? 0 : min(max(drag.value, 0), 1)
    }
    private var scale: CGFloat {
        // 進行度1でちょうどミニプレーヤー幅になる倍率まで縮小する。
        // 上プル（全画面）では下端固定で拡大する（公式方式：
        // 下は変えずに上と左右に大きくなる）。倍率はRootViewの
        // 全画面オーバーレイ開始倍率と揃え、切り替えで跳ばない
        if progress > 0 {
            let baseW = frameWidth > 0
                ? frameWidth : UIScreen.main.bounds.width
            let target = miniSize.width / baseW
            return CGFloat(1.0) - progress * (1.0 - target)
        }
        return 1.0 + fullscreenPull * 0.27
    }
    /// 進行度1でプレーヤーがミニプレーヤーの位置（右下・タブバー上）に
    /// 正確に重なるオフセット。途中で隠れたり、着地で跳んだりしない
    private var offsetX: CGFloat {
        let screenW = UIScreen.main.bounds.width
        // 実測した定位置を優先（計算値だとタブバー高さ分ずれる）
        let restingCenterX = miniRestingFrame.width > 0
            ? miniRestingFrame.midX
            : screenW - 10 - miniSize.width / 2
        let miniCenterX = restingCenterX + miniOffset.value.width
        return progress * (miniCenterX - screenW / 2)
    }
    private var offsetY: CGFloat {
        let screen = UIScreen.main.bounds
        // scaleEffect(anchor:.top)なので上端基準。定位置は
        // RootViewの実測フレームを使う（計算値の58pt固定だと
        // 自前タブバー分だけ着地が下へずれ、タブバーに侵入して
        // 差し替えで上へ戻っていた）
        let restingTop = miniRestingFrame.height > 0
            ? miniRestingFrame.minY
            : screen.height - safeBottom - 58 - miniSize.height
        let miniTop = restingTop + miniOffset.value.height
        // 上プル拡大は下端固定のscaleEffectで上端が上がるため、
        // オフセットでは動かさない（下端が定位置からずれない）
        return progress * (miniTop - safeTop)
    }

    func body(content: Content) -> some View {
        content
            // clipShapeは必ずscale/offsetより前に付ける：後ろに付けると
            // クリップ範囲が移動前のレイアウト枠（画面上部の16:9）に
            // 固定され、下がったプレーヤーが枠の外で切り取られて、
            // フェード中のコンテンツに隠れたように見えていた
            // 角丸はミニプレーヤーの12に一致させる（着地で枠が跳ばない）。
            // クリップは縮小前の座標系なので、倍率で割って見た目の
            // 角丸が進行度×12になるようにする（割らないと着地時点で
            // 見た目約7ptからミニの12ptへ急に丸くなっていた）
            // 縦画面のシーク中は、枠下端に固定したバーのつまみ下半分
            // （4.5pt）が枠からはみ出すため、クリップ範囲だけを
            // 広げてつまみ全体を見せる（バー自体は動かさない）
            .clipShape(RoundedRectangle(
                cornerRadius: progress * 12 / max(scale, 0.01))
                .inset(by: isScrubbing && !isFullscreenMode ? -4.5 : 0))
            // ミニプレーヤーの白い縁取りも進行度で育てて繋げる
            // （差し替えの瞬間に縁取りが急に現れないようにする。
            // 線幅は縮小前の座標系なので倍率で割る）
            .overlay {
                RoundedRectangle(
                    cornerRadius: progress * 12 / max(scale, 0.01))
                    .stroke(Color.white.opacity(0.18 * Double(progress)),
                            lineWidth: 1 / max(scale, 0.01))
                    .allowsHitTesting(false)
            }
            .overlay {
                // 最小化遷移の後半からミニプレーヤーのボタン
                // （再生／閉じる）を先に出す。差し替え完了まで待つと、
                // 着地してからボタンが遅れて現れて切り替わりが
                // 遅く感じられるため。プレーヤー自体が縮小中なので、
                // ボタンは逆倍率で等倍に戻し、差し替え先の
                // ミニプレーヤーと大きさ・位置を一致させる。
                // ミニプレーヤーを重ねて表示した後（miniRevealed）は
                // こちらを消す。残すとミニ側ボタンと二重に重なって
                // 背景が濃くなり、動画ページ除去で戻る分だけ
                // 灰色が一瞬変わって見えていた
                if showMiniButtons, !flags.isFadeTransition {
                    let appear = min(max(
                        (drag.value - 0.45) / 0.3, 0), 1)
                    // 背景は着地先のミニ側ボタンと全く同じガラス円に
                    // する。以前は遷移中だけ半透明黒円（負荷対策）
                    // だったが、差し替えの瞬間に背景の灰色が変わって
                    // 見えていた。ガラスになるのは遷移後半の短時間
                    // だけで、着地後は従来通りミニ側のガラスが残る
                    HStack {
                        if showMiniPlayButton {
                            Image(systemName: isPlaying
                                  ? "pause.fill" : "play.fill")
                                .font(.footnote)
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .ytFrostedCircle()
                                .scaleEffect(1 / scale,
                                             anchor: .topLeading)
                        }
                        Spacer()
                        Image(systemName: "xmark")
                            .font(.footnote.bold())
                            .foregroundColor(.white)
                            .frame(width: 30, height: 30)
                            .ytFrostedCircle()
                            .scaleEffect(1 / scale, anchor: .topTrailing)
                    }
                    .padding(6 / scale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .top)
                    .opacity(Double(appear))
                    .allowsHitTesting(false)
                }
            }
            // 縁の影は付けない（凌指示）。影生成の負荷も無くなる
            // 最小化は上端基準で縮小、上プル拡大は下端基準
            // （下は変えずに上と左右が大きくなる、公式方式）
            .scaleEffect(scale,
                         anchor: progress > 0 ? .top : .bottom)
            .offset(x: offsetX, y: offsetY)
    }
}

/// プル中のインラインオーバーレイのフェード。進行度だけを購読し、
/// 本体（コントロール群）の再評価なしに不透明度と判定だけを変える。
/// シークバーは下プルでは残すため、そちらは判定だけに使う
private struct InlinePullFadeModifier: ViewModifier {
    @ObservedObject var drag: PageDragProgressState
    var fullscreenPull: CGFloat
    var fadesContent: Bool = true

    private var pullOpacity: Double {
        // 進行度を指の移動量（pt）に戻して上下プルで揃える。
        // 上プルの判定距離10ptは含めない：含めるとプルしていない
        // 時でも移動量10pt扱いになり、不透明度が0.75に張り付いて
        // ボタンの判定まで無効になっていた
        let upPullPoints = fullscreenPull > 0
            ? -log(max(1 - fullscreenPull, 0.001)) * 95 : 0
        let pullPoints = max(drag.value * 460, upPullPoints)
        return Double(max(0, 1 - pullPoints / 40))
    }

    func body(content: Content) -> some View {
        content
            .opacity(fadesContent ? pullOpacity : 1)
            .allowsHitTesting(pullOpacity >= 1)
    }
}

/// 横全画面ライブチャット欄の表示内容。欄は設定パネルと
/// 同じプレーヤー内層へ置き、動画ページ側は開閉状態と
/// チャット取得に必要な値だけを渡す
struct FullscreenLiveChatPanel {
    let initialContinuation: String
    let topContinuation: String?
    let allContinuation: String?
    let startsWithTop: Bool?
    let initialSendParams: String?
    let viewerCountText: String?
    let isReplay: Bool
    let width: CGFloat
    let onHide: () -> Void
    let externalDraft: Binding<String>
}

struct PlayerView: View {
    @ObservedObject var controller: PlayerController
    /// ミニプレーヤー遷移の状態。進行度そのものは購読しない
    /// （毎フレーム変わるため、購読するとドラッグのたびに
    /// コントロールまで再評価される）。進行度は外枠の変換
    /// モディファイアだけが購読し、本体は変化がまれな
    /// フラグ側だけを購読する
    let transition: PageTransitionState
    @ObservedObject private var transitionFlags: PageTransitionFlagsState
    /// 全画面プル・その他の動画欄の指追従量（セッション全体ではなく
    /// これだけを購読し、ドラッグ中の再評価をプレーヤーに閉じる）
    @ObservedObject var fullscreenTransition: FullscreenTransitionState
    var onMinimize: ((Double) -> Void)? = nil
    var danmakuEnabled: Binding<Bool>? = nil
    /// インターフェース自体が横向きか（全画面コントロールの
    /// セーフエリア回避に使う）
    var interfaceLandscape: Bool = false
    /// 横全画面のライブチャット吹き出しを出すか。歯車と同じ
    /// コントロール層に置くため、表示可否と開閉だけ外から渡す
    /// （外側オーバーレイだと設定パネル・その他の動画欄を
    /// 貫通して上に描画・タップできてしまう）
    var showsFullscreenChatButton: Bool = false
    var onFullscreenChatTap: (() -> Void)? = nil
    /// 横全画面のライブチャット欄。設定パネルと同じ
    /// プレーヤー内層に置く（動画ページ外側のオーバーレイだと
    /// 設定パネルやその他の動画欄との前後関係がずれる）
    var fullscreenChatPanel: FullscreenLiveChatPanel? = nil
    /// 従来の右端位置を保つための画面右端からの余白
    var fullscreenChatTrailingInset: CGFloat = 0

    init(controller: PlayerController,
         transition: PageTransitionState,
         fullscreenTransition: FullscreenTransitionState,
         onMinimize: ((Double) -> Void)? = nil,
         danmakuEnabled: Binding<Bool>? = nil,
         interfaceLandscape: Bool = false,
         showsFullscreenChatButton: Bool = false,
         onFullscreenChatTap: (() -> Void)? = nil,
         fullscreenChatPanel: FullscreenLiveChatPanel? = nil,
         fullscreenChatTrailingInset: CGFloat = 0) {
        _controller = ObservedObject(wrappedValue: controller)
        self.transition = transition
        _transitionFlags = ObservedObject(
            wrappedValue: transition.flags)
        _fullscreenTransition = ObservedObject(
            wrappedValue: fullscreenTransition)
        self.onMinimize = onMinimize
        self.danmakuEnabled = danmakuEnabled
        self.interfaceLandscape = interfaceLandscape
        self.showsFullscreenChatButton = showsFullscreenChatButton
        self.onFullscreenChatTap = onFullscreenChatTap
        self.fullscreenChatPanel = fullscreenChatPanel
        self.fullscreenChatTrailingInset =
            fullscreenChatTrailingInset
    }

    // 再生開始時はコントロールを出さない（公式方式。タップで表示）
    @State private var showControls = false
    @State private var controlsHideTask: Task<Void, Never>? = nil
    /// 縦ドラッグ（最小化・全画面・その他の動画）中か。
    /// ドラッグ中にコントロールが自動で消えると
    /// ジェスチャー層の下パディングが変わり、ドラッグが
    /// キャンセルされて半透明で固まることがあるため、
    /// 自動非表示はドラッグ終了まで止める
    @State private var verticalDragInProgress = false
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
    /// プレーヤー枠の実幅（最小化遷移の倍率計算用）
    @State private var playerFrameWidth: CGFloat = 0
    @State private var seekIndicator: String? = nil
    @State private var seekIndicatorRight = true
    @State private var isBoosting = false
    @State private var zoomed = false
    @State private var playerLayer: AVPlayerLayer?
    /// ページ側サムネイル下敷き。フェード遷移終了で即外さず、
    /// レイヤーの初回フレーム準備まで保持してから溶かす
    @State private var pageThumbnailUnderlayVisible = false
    @State private var pageThumbnailUnderlayOpacity: Double = 1
    private var pageThumbnailUnderlayTaskID: String {
        "\(session.currentVideo?.id ?? "")-"
            + "\(transitionFlags.isFadeTransition)-"
            + "\(controller.playbackStarted)-"
            + "\(transitionFlags.openProgress < 1)"
    }
    /// 上プルで出す「その他の動画」欄（横全画面、公式方式）
    @State private var showUpNext = false
    /// 前へ／次へボタンの三角アニメーション開始信号
    /// （Musicのスキップと同じ方式）
    @State private var previousSkipTrigger = 0
    @State private var nextSkipTrigger = 0
    /// 欄のドラッグが始まったか（縦判定を一度で固定し、
    /// 指のぶれで追従が止まらないようにする）
    @State private var upNextDragActive = false
    /// 「その他の動画」欄の取得を試した動画ID（同じ開閉で
    /// ドラッグのたびに取得し直さないため。閉じたら戻す）
    @State private var upNextFetchAttemptedID: String? = nil
    /// 取得失敗後の再試行時刻と失敗回数。失敗したまま
    /// 「読み込み中…」で止まらないよう、開いたままでも
    /// 時間を置いて再試行する（上限付き）
    @State private var upNextFetchRetryAfter: Date? = nil
    @State private var upNextFetchFailureCount = 0
    /// 横優勢と判定して無視中のタッチか（斜めスクロールで
    /// 途中で縦成分が勝っても閉じ追従を始めない）
    @State private var upNextDragIgnored = false
    /// カード列がこのタッチで横スクロールしたか。
    /// 横スクロール中に縦へ切り替えても欄を動かさない
    /// ための方向ロック（ドラッグ判定だけでは、横
    /// スクロール中は判定が届かず縦に切り替えた時点で
    /// 初めて縦優勢と判定されてしまうことがある）
    @State private var upNextListScrolledHorizontally = false
    @State private var upNextListOffsetX: CGFloat = 0
    @State private var upNextListTouchStartOffsetX:
        CGFloat? = nil
    @GestureState private var upNextTouchActive = false
    /// 横全画面プルの方向固定（公式方式）：一度のタッチで
    /// 画面回転（下プル解除）かその他の動画表示（上プル）の
    /// どちらかしかできない。指を戻せば元の位置までは戻せるが、
    /// 原点を越えて反対側の動作には移らない
    @State private var fullscreenDragDirection: CGFloat = 0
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
    /// 公式埋め込み確認の回答はセッション側で保持する
    /// （最小化でこのビューが破棄されても承認を失わないため）
    @EnvironmentObject private var session: PlaybackSession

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
        // メンバー限定・配信予定は埋め込みでも再生できないため出さない
        if controller.isUpcoming { return false }
        if let error = controller.errorMessage,
           error.contains("メンバー") || error.contains("members")
            || error.contains("プレミア")
            || error.contains("LIVE_STREAM_OFFLINE")
            || error.contains("オフライン")
            || error.lowercased().contains("offline") {
            return false
        }
        guard let key = embedConfirmationKey else { return false }
        return session.embedApprovedKey != key
            && session.embedDeclinedKey != key
    }

    /// 公式埋め込みを実際に表示してよいか（「再生」選択後だけ）
    private var showsEmbedPlayer: Bool {
        guard let key = embedConfirmationKey else { return false }
        return session.embedApprovedKey == key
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
            // 通常の最小化の進行度では敷かない：再生中のレイヤーは
            // フレームを持ち続けるため不要で、敷くと16:9でない
            // 動画の黒帯部分にサムネイルが入り、差し替え後に
            // 下敷きが外れた瞬間に上下の黒帯が一瞬目立っていた。
            // 回転ではレイヤーを張り替えないため、遷移用の
            // 静止画・サムネイルの繋ぎは不要。
            // ただしフェード遷移ではページ側に新しいレイヤーが
            // 作られ、停止中は初回フレームがすぐ出ないため、
            // フェード中だけ下敷きで黒点滅を繋ぐ
            if pageThumbnailUnderlayVisible
                || !controller.playbackStarted
                || transitionFlags.openProgress < 1
                || transitionFlags.isFadeTransition,
               let thumb = session.currentThumbnailURL {
                thumbnailUnderlay(thumb)
            }
            PlayerLayerView(player: controller.player, zoomed: zoomed,
                            reducedRenderScale: transitionFlags.dragActive
                                || transitionFlags.isExpandingFromMini
                                || session.isMinimizing) { layer in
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
                    && !transitionFlags.dragActive,
                onShowControls: { setControls(true) },
                onHideControls: { setControls(false) },
                onVerticalDragChanged: { rawHeight in
                    guard !session.isMinimizing else { return }
                    if !verticalDragInProgress {
                        verticalDragInProgress = true
                        controlsHideTask?.cancel()
                        controlsHideTask = nil
                    }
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
                        // （遷移アニメーションOFFでは縮小せず、
                        // 進行度で不透明度だけが変わる）
                        fullscreenPull = 0
                        if !transition.dragActive {
                            transition.dragActive = true
                        }
                        if !Settings.miniTransitionAnimationEnabled,
                           !transition.isFadeTransition {
                            session.beginFadeTransition()
                        }
                        transition.pageDragProgress = min(height / 460, 1)
                    } else {
                        // 上プル: 全画面へ。本家は下端を変えずに
                        // 上と左右へサイズが大きくなる（下端固定で拡大）。
                        // 全画面側も開始位置・大きさを合わせて繋ぐため、
                        // 切り替え瞬間に一回小さく見えない
                        if transition.dragActive {
                            transition.dragActive = false
                        }
                        if transition.pageDragProgress != 0 {
                            transition.pageDragProgress = 0
                        }
                        // 線形＋上限で硬く止まる形だと拡大が硬く感じるため、
                        // 判定距離10pt分を引いて0から始め、引くほど
                        // 緩やかになる指数カーブ（ゴムバンド）にする。
                        // 上限1には漸近するだけで硬い停止が無い
                        let pullDistance = max(-height - 10, 0)
                        fullscreenPull = 1 - exp(-pullDistance / 95)
                    }
                },
                onVerticalDragEnded: { rawHeight, rawPredicted in
                    verticalDragInProgress = false
                    // ドラッグ中止めていた自動非表示を再開する
                    scheduleControlsHide()
                    if isFullscreenMode {
                        fullscreenDragEnded(rawHeight, rawPredicted)
                        return
                    }
                    if transition.dragActive {
                        transition.dragActive = false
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
                            // 指の勢いを引き継ぐ。予測量と実量の差から
                            // 速度を推定し、残り距離で正規化する
                            // （遅いドラッグでも止まって見えないよう
                            // 下限1.5、弾き過ぎ防止に上限6）
                            let velocity = (predicted - height)
                                / 460 / 0.25
                            let remaining = max(
                                1 - transition.pageDragProgress, 0.1)
                            onMinimize?(min(max(
                                velocity / remaining, 1.5), 6))
                        } else if Settings
                            .miniTransitionAnimationEnabled {
                            withAnimation(.spring(response: 0.38,
                                                  dampingFraction: 0.86)) {
                                transition.pageDragProgress = 0
                            }
                        } else {
                            // 遷移アニメーションOFF：キャンセル時は
                            // 位置を動かさずフェードで戻す
                            withAnimation(.easeInOut(duration: 0.25)) {
                                transition.pageDragProgress = 0
                            }
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 0.3) {
                                guard session.presentedVideo != nil,
                                      !transition.dragActive,
                                      transition.pageDragProgress == 0
                                else { return }
                                session.endFadeTransition()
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
                        let velocity = predicted / 460 / 0.25
                        onMinimize?(min(max(velocity, 1.5), 6))
                    } else if predicted < -300 {
                        session.enterFullscreen(fromPull: fullscreenPull)
                        withTransaction(Transaction(
                            animation: nil)) {
                            fullscreenPull = 0
                        }
                    } else if Settings
                        .miniTransitionAnimationEnabled {
                        // 原点まで戻して離した（キャンセル）。
                        // 拡大・縮小のどちらも元の位置へ戻す
                        withAnimation(.spring(response: 0.38,
                                              dampingFraction: 0.86)) {
                            transition.pageDragProgress = 0
                            fullscreenPull = 0
                        }
                    } else {
                        // 遷移アニメーションOFFのキャンセルは
                        // フェードで戻す
                        withAnimation(.easeInOut(duration: 0.25)) {
                            transition.pageDragProgress = 0
                            fullscreenPull = 0
                        }
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.3) {
                            guard session.presentedVideo != nil,
                                  !transition.dragActive,
                                  transition.pageDragProgress == 0
                            else { return }
                            session.endFadeTransition()
                        }
                    }
                }
            )
            // コントロール表示中は下部の時間・矢印列＋枠沿いシークバー帯を
            // ジェスチャー層から外し、ボタン等が確実に押せるようにする
            .padding(.bottom, showControls
                     ? (isFullscreenMode ? 56 : 54) : 0)

            if session.danmakuOn, !transitionFlags.dragActive,
               !transitionFlags.isExpandingFromMini,
               !session.isMinimizing {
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
                            .ytFrostedRounded(14,
                                fallback: Color.black.opacity(0.7))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(10)
                .allowsHitTesting(false)
            }

            // 字幕（CaptionStateだけを購読する子ビュー。
            // 字幕切替でプレーヤー全体を再評価しない）
            CaptionOverlayView(
                captionState: controller.captionState,
                isFullscreenMode: isFullscreenMode,
                showControls: showControls)

            // プレミア待機画面（全画面でも出す）。
            // 背景のサムネイルが明るくても読めるよう暗幕を敷く
            if controller.isUpcoming {
                Color.black.opacity(0.45)
                    .allowsHitTesting(false)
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
                .allowsHitTesting(false)
            }

            // メンバー限定で再生できない時の注意文。
            // 埋め込み確認は出さないため、理由だけここに出す
            if let error = controller.errorMessage,
               error.contains("メンバー")
                || error.lowercased().contains("members") {
                Color.black.opacity(0.45)
                    .allowsHitTesting(false)
                VStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.largeTitle)
                    Text(verbatim: L("メンバー限定動画です"))
                        .font(.subheadline.bold())
                    Text(verbatim: L("メンバー登録していないため再生できません"))
                        .font(.footnote)
                }
                .foregroundColor(.white)
                .padding()
                .allowsHitTesting(false)
            }

            // オフラインモードで再生できない時の注意文。
            // メン限時と同じ形で、理由だけここに出す
            if let error = controller.errorMessage,
               error.contains("オフラインモード")
                || error.lowercased().contains("offline mode") {
                Color.black.opacity(0.45)
                    .allowsHitTesting(false)
                VStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                        .font(.largeTitle)
                    Text(verbatim: L("オフラインモードです"))
                        .font(.subheadline.bold())
                    Text(verbatim: L("オフラインモードのため再生できません"))
                        .font(.footnote)
                }
                .foregroundColor(.white)
                .padding()
                .allowsHitTesting(false)
            }

            // オフラインで再生できない時の注意文
            if let error = controller.errorMessage,
               !error.contains("オフラインモード"),
               !error.lowercased().contains("offline mode"),
               error.contains("オフライン")
                || error.lowercased().contains("offline") {
                Color.black.opacity(0.45)
                    .allowsHitTesting(false)
                VStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                        .font(.largeTitle)
                    Text(verbatim: L("オフラインです"))
                        .font(.subheadline.bold())
                    Text(verbatim: L("インターネット接続を確認してください"))
                        .font(.footnote)
                }
                .foregroundColor(.white)
                .padding()
                .allowsHitTesting(false)
            }

            if showsEmbedPlayer, let videoID = controller.currentVideoID {
                // ストリーム解決に全滅した時の最終フォールバック。
                // 公式埋め込みへ勝手に切り替えず、確認ダイアログで
                // 「再生」を選んだ場合だけ表示する（エラー文は
                // プレーヤー上に被せず、歯車メニュー内に表示する）
                SharedEmbedPlayerView(videoID: videoID)
                    .onAppear {
                        // 通常再生の復活でクリアされた後に同じ
                        // エラーで再表示された場合も、最小化先の
                        // ミニプレーヤーへ引き継げるよう揃える
                        if session.embedVideoID != videoID {
                            session.embedVideoID = videoID
                        }
                    }
                // 埋め込みが全面を覆いドラッグ・コントロールが
                // 届かないため、縮小ボタンだけ上に重ねる。
                // 全画面中はエラー状態で通常コントロールが出ず
                // 全画面解除の手段が無くなる（回転ロック中は
                // 回しても戻れない）ため、通常全画面の左上
                // chevronと同じく全画面解除に切り替える
                VStack {
                    HStack {
                        Button {
                            if isFullscreenMode {
                                session.exitFullscreen()
                            } else {
                                onMinimize?(2.5)
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.footnote.bold())
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .ytFrostedCircle()
                        }
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.leading, 8)
                .padding(.top, 8)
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
                            .updating($upNextTouchActive) {
                                _, state, _ in
                                state = true
                            }
                            .onChanged { value in
                                let down = value.translation.height
                                // カード列を横スクロールした
                                // タッチでは縦に切り替えても
                                // 欄を動かさない
                                if upNextListScrolledHorizontally {
                                    if upNextDragActive {
                                        upNextDragActive = false
                                        resetFullscreenDragLock()
                                        withAnimation(.spring(
                                            response: 0.38,
                                            dampingFraction: 0.86)) {
                                            fullscreenTransition
                                                .upNextReveal =
                                                upNextPanelHeight
                                        }
                                    }
                                    upNextDragIgnored = true
                                    return
                                }
                                if !upNextDragActive {
                                    guard !upNextDragIgnored else {
                                        return
                                    }
                                    guard abs(down)
                                            > abs(value.translation.width)
                                    else {
                                        // 最初の判定で横優勢なら
                                        // このタッチでは閉じ追従に
                                        // 移らない（斜めスクロール対策）
                                        upNextDragIgnored = true
                                        return
                                    }
                                    upNextDragActive = true
                                }
                                let locked = lockedFullscreenDrag(down)
                                fullscreenTransition.upNextReveal = min(
                                    max(upNextPanelHeight - max(locked, 0), 0),
                                    upNextPanelHeight)
                            }
                            .onEnded { value in
                                upNextDragIgnored = false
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
                // キャンセルでonEndedが来ない場合の補完。
                // 通常終了では後始末済みのため何もしない
                .onChange(of: upNextTouchActive) { _, active in
                    guard !active else { return }
                    upNextDragIgnored = false
                    guard upNextDragActive else { return }
                    upNextDragActive = false
                    resetFullscreenDragLock()
                    withAnimation(.spring(response: 0.38,
                                          dampingFraction: 0.86)) {
                        fullscreenTransition.upNextReveal =
                            showUpNext ? upNextPanelHeight : 0
                    }
                }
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

            // 横全画面のライブチャット欄。設定パネルと同じ
            // プレーヤー内層に置き、幅・右端位置・背景は
            // 動画ページ外側にあった時と揃える
            if isFullscreenMode, let panel = fullscreenChatPanel {
                HStack(spacing: 0) {
                    Spacer()
                    LiveChatView(
                        initialContinuation:
                            panel.initialContinuation,
                        topContinuation: panel.topContinuation,
                        allContinuation: panel.allContinuation,
                        startsWithTop: panel.startsWithTop,
                        initialSendParams:
                            panel.initialSendParams,
                        viewerCountText: panel.viewerCountText,
                        isReplay: panel.isReplay,
                        player: controller,
                        onHide: panel.onHide,
                        externalDraft: panel.externalDraft)
                        .frame(width: panel.width)
                        .frame(maxHeight: .infinity)
                        .background(Color.black)
                }
                .padding(.trailing, fullscreenChatTrailingInset)
                .ignoresSafeArea()
                // HStackは画面全幅のため.move(edge:)だと移動量が
                // 画面幅分になる。欄の幅＋右余白分だけずらし、
                // 従来の右からスライドする見た目を保つ
                .transition(.offset(
                    x: panel.width + fullscreenChatTrailingInset)
                    .combined(with: .opacity))
            }

            // 横全画面の設定はシートではなく右側パネル
            // （横向きのまま表示される。公式の全画面設定に寄せた形。
            // インラインでは下のfullScreenCoverボトムパネルを使う）
            // パネル外は透明のタップ層だけ置き、暗幕は敷かない。
            // transitionは条件分岐で挿入されるビュー自体に付ける
            // 必要があるため、タップ層とパネルは別々のifで置く
            // （まとめたZStackの子に付けても拾われず、全体が
            // 既定のフェードになっていた）
            if isFullscreenMode, showSettings {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            showSettings = false
                        }
                    }
            }
            if isFullscreenMode, showSettings {
                HStack(spacing: 0) {
                    Spacer()
                    PlayerSettingsSheet(controller: controller,
                                        danmakuEnabled: $session.danmakuOn,
                                        showsCloseButton: true) {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            showSettings = false
                        }
                    }
                    .frame(width: 340)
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
                // HStackは画面全幅のため.move(edge:)だと移動量が
                // 画面幅分になり、パネルが見えるのは後半だけになる。
                // パネル幅（340＋右セーフエリア）分だけずらす
                .transition(.offset(
                    x: 340 + (interfaceLandscape
                              ? windowSafeInsets.right : 0)))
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
        // 枠の実幅を測る（変換モディファイアより前で測らないと
        // 縮小後の幅を拾ってしまう）
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { playerFrameWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in
                        playerFrameWidth = width
                    }
            }
        }
        // 指追従遷移の変換（角丸・縁取り・拡大率・位置と、最小化
        // 後半のミニボタン）は進行度を購読する外枠モディファイアに
        // 任せる。本体が進行度を購読すると、ドラッグのたびに
        // コントロールまで再評価されるため
        // 倍速ピル・波紋は変換モディファイアの内側に置き、
        // 最小化遷移の縮小・移動に追従させる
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
        .modifier(MiniTransitionTransformModifier(
            drag: transition.drag,
            flags: transition.flags,
            miniOffset: transition.miniOffset,
            fullscreenPull: fullscreenPull,
            isScrubbing: isScrubbing,
            isFullscreenMode: isFullscreenMode,
            miniRestingFrame: session.miniRestingFrame,
            safeTop: windowSafeInsets.top,
            safeBottom: windowSafeInsets.bottom,
            showMiniButtons: !isFullscreenMode
                && session.isMinimizing && !session.miniRevealed,
            // 公式埋め込みはミニ側ボタンで操作できないため出さない
            showMiniPlayButton: session.embedVideoID == nil,
            isPlaying: controller.isPlaybackActive,
            frameWidth: playerFrameWidth))
        // 上プル拡大は指に素早く付いてくるよう補間はごく短くする。
        // responseが長いと拡大が指から遅れて硬く感じる
        .animation(.interactiveSpring(response: 0.07,
                                      dampingFraction: 0.95),
                   value: fullscreenPull)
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
                                // 先にembedVideoIDを消す（残すと
                                // 最小化先のミニで辞退した埋め込みが
                                // 自動再生する）。didSetで回答記録も
                                // 消えるため、辞退の記録は後に書く
                                session.embedVideoID = nil
                                session.embedDeclinedKey = key
                            } label: {
                                Text(verbatim: L("キャンセル"))
                            }
                            Button {
                                session.embedApprovedKey = key
                                session.embedVideoID =
                                    controller.currentVideoID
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
            // 設定パネルも回転で残さない（縦のボトムパネルと
            // 横の右パネルで表示先が切り替わり、開いたまま
            // 形だけ変わってしまうため）
            showSettings = false
            // 回転でシークドラッグがキャンセルされても
            // スクラブ状態を残さない
            isScrubbing = false
        }
        // 横→縦の遷移完了（インライン配置へ復帰）でシークバーを
        // フェードインさせる。映像レイヤーは共通のため、
        // 静止画などの繋ぎは不要
        .onChange(of: showUpNext) { _, shown in
            if shown {
                fetchUpNextIfNeeded()
            } else {
                upNextFetchAttemptedID = nil
                upNextFetchRetryAfter = nil
                upNextFetchFailureCount = 0
            }
        }
        // 設定パネルを閉じたらコントロール自動非表示を
        // 再スケジュールする（開いている間にタイマーが
        // 尽きると、閉じた後も表示・字幕抑制が残っていた）
        .onChange(of: showSettings) { _, shown in
            if !shown { scheduleControlsHide() }
        }
        // 長押し倍速が終わったら自動非表示を再開する
        .onChange(of: isBoosting) { _, boosting in
            if !boosting { scheduleControlsHide() }
        }
        .onDisappear {
            controlsHideTask?.cancel()
            controlsHideTask = nil
        }
        .onChange(of: session.isFullscreen) { _, fullscreen in
            if !fullscreen {
                showUpNext = false
                showSettings = false
                fullscreenTransition.upNextReveal = 0
                if seekBarOpacity < 1 {
                    withAnimation(.easeOut(duration: 0.3)) {
                        seekBarOpacity = 1
                    }
                }
            }
        }
        // セッション側ウォッチドッグがドラッグを終わらせた時、
        // こちら側の方向固定と自動非表示抑制も戻す
        .onChange(of: session.verticalDragRecoveryCounter) { _, _ in
            verticalDragInProgress = false
            resetPortraitDragLock()
            resetFullscreenDragLock()
            scheduleControlsHide()
        }
        // 下敷きはフェード終了・再生開始のたびに張り替え、
        // フレーム準備まで保持してから溶かす
        .task(id: pageThumbnailUnderlayTaskID) {
            pageThumbnailUnderlayVisible = true
            pageThumbnailUnderlayOpacity = 1
            guard !transitionFlags.isFadeTransition,
                  controller.playbackStarted,
                  transitionFlags.openProgress >= 1 else { return }
            let completed = await waitForThumbnailFrameReady {
                playerLayer
            }
            guard completed, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                pageThumbnailUnderlayOpacity = 0
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            pageThumbnailUnderlayVisible = false
            pageThumbnailUnderlayOpacity = 1
        }
        // その他の動画カード「…」→「再生リストに保存」
        .sheet(item: $upNextSaveTarget) { target in
            SaveToPlaylistSheet(video: target)
                .ytSheetContentWidth()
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
        // transition(.opacity)は付けない。挿入・除去が
        // アニメーション文脈に乗ると意図しないフェードに
        // なり点滅を増幅するため。消す時は不透明度を
        // 明示的にアニメーションさせる
        .opacity(transitionFlags.isFadeTransition
                 || !controller.playbackStarted
                 || transitionFlags.openProgress < 1
                 ? 1 : pageThumbnailUnderlayOpacity)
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

    /// ウィンドウのセーフエリア。回転で値が変わるため都度読む
    /// （静的キャッシュだと初回アクセス時の縦向きの値＝上約59pt・
    /// 左右0が固定され、横全画面の設定パネルがその分下へ下がり、
    /// ダイナミックアイランド側の左右回避も効かなかった。
    /// 横向きの左右反転でも左右が入れ替わる）
    private var windowSafeInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
    }

    /// 表示中コントロールは再生中なら2秒で自動非表示（公式方式）
    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard showControls else { return }
        controlsHideTask = Task {
            // 自動非表示は2秒（3秒だとタッチしてから閉じるまで遅く感じる）
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, showControls else { return }
            // 設定パネル・シーク・縦ドラッグ・長押し倍速の間は
            // 非表示にしない。ただしタイマーを死なせず先送りし、
            // 終わった後に自動で消えるようにする（設定パネルを
            // 2秒以上開くと以後消えなくなっていた）
            if isScrubbing || showSettings
                || verticalDragInProgress || isBoosting {
                scheduleControlsHide()
                return
            }
            guard controller.isPlaying else { return }
            withAnimation(.easeInOut(duration: 0.08)) {
                showControls = false
            }
        }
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
        // 上プル中は進行度0で倍率1+プル量×0.27（外枠変換と同式）
        fullscreenPull > 0 ? 1 / (1.0 + fullscreenPull * 0.27) : 1
    }

    /// シークバー以外のオーバーレイ不透明度（表示/非表示分）。
    /// プル中のフェードはInlinePullFadeModifierが重ねる
    private var inlineControlsOpacity: Double {
        showControls ? 1 : 0
    }

    /// 中央の前へ／再生・一時停止／次へ（公式方式）。
    /// 前へ・次へはMusicのスキップ三角を流用し、使えない時は
    /// 薄くして無効化する（消すと中央がずれるため）。
    /// 判定は56pt四方に絞り、周囲のダブルタップ±10秒を
    /// 拾いすぎないようにする
    private func centerControls(size: CGFloat, spacing: CGFloat,
                                skipScale: CGFloat) -> some View {
        HStack(spacing: spacing) {
            skipVideoButton(direction: -1,
                            enabled: session.canGoPreviousVideo,
                            trigger: previousSkipTrigger,
                            scale: skipScale) {
                previousSkipTrigger += 1
                session.goPreviousVideo()
                scheduleControlsHide()
            }
            CenterPlayButton(isPlaying: controller.isPlaybackActive,
                             isEnded: controller.ended, size: size) {
                controller.togglePlayPause()
                scheduleControlsHide()
            }
            skipVideoButton(direction: 1,
                            enabled: session.canGoNextVideo,
                            trigger: nextSkipTrigger,
                            scale: skipScale) {
                nextSkipTrigger += 1
                session.goNextVideo()
                scheduleControlsHide()
            }
        }
    }

    private func skipVideoButton(direction: CGFloat,
                                 enabled: Bool, trigger: Int,
                                 scale: CGFloat,
                                 action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            SkipTrianglesView(direction: direction,
                              trigger: trigger)
                .shadow(color: .black.opacity(0.4), radius: 6)
                .scaleEffect(scale)
                .frame(width: 56, height: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
        .accessibilityLabel(
            L(direction < 0 ? "前の動画" : "次の動画"))
    }

    private var inlineControlsOverlay: some View {
        ZStack {
          // シークバー以外はプル中フェードを外枠モディファイアに任せる
          // （本体が進行度を購読しないため）
          ZStack {
            // 背景はタップを通す（下のジェスチャーレイヤーが受ける）
            Color.black.opacity(0.3)
                .opacity(inlineControlsOpacity)
                .allowsHitTesting(false)

            // 中央: 前へ／再生・一時停止／次へ（公式方式。
            // ±10秒はダブルタップ）。終了後は関連動画カードは
            // 出さず、中央ボタンが「もう一度見る」の記号になる
            centerControls(size: 48, spacing: 24, skipScale: 0.8)
                .opacity(inlineControlsOpacity)
                .allowsHitTesting(showControls)
                .accessibilityHidden(!showControls)

            // spacing 0：下端のシークバーが枠から浮かないように
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    if let onMinimize {
                        Button { onMinimize(2.5) } label: {
                            Image(systemName: "chevron.down")
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                                .ytFrostedCircleOnly()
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
                                        clock: controller.clock,
                                        scrubState: scrubState,
                                        isScrubbing: isScrubbing)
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
                        .ytFrostedCapsule()
                    Spacer()
                    Button {
                        session.enterFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .foregroundColor(.white)
                            .font(.footnote)
                            .frame(width: 44, height: 36)
                            .ytFrostedCircleOnly(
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
            .allowsHitTesting(showControls)
          }
          .modifier(InlinePullFadeModifier(
              drag: transition.drag,
              fullscreenPull: fullscreenPull))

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
                                    flushBottom: true,
                                    isLive: session.currentVideo?.isLive ?? false) { target in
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
                         || (session.currentVideo?.isLive ?? false)
                     ? seekBarOpacity * seekBarPullOpacity : 0)
            // 非表示中も細い進行線は見えているため、掴めばシークできる。
            // プル中の判定停止だけ外枠モディファイアに任せる
            .modifier(InlinePullFadeModifier(
                drag: transition.drag,
                fullscreenPull: fullscreenPull,
                fadesContent: false))
        }
    }

    /// 横全画面の縦ドラッグ追従：下プルで垂直に下がり離すと
    /// 回転して縦に戻る、上プルで「その他の動画」欄が出る。
    /// 方向固定で一度のタッチではどちらかだけ（公式方式）
    private func fullscreenDragChanged(_ rawDown: CGFloat) {
        // 設定／ライブチャットパネル表示中は、パネル外の
        // プルでその他の動画欄を開いたり解除したりしない
        guard !showSettings, fullscreenChatPanel == nil else {
            fullscreenTransition.upNextReveal = 0
            session.updateFullscreenDrag(downAmount: 0)
            return
        }
        let down = lockedFullscreenDrag(rawDown)
        if showUpNext {
            // 欄表示中：下プルで閉じる方向にだけ追従
            fullscreenTransition.upNextReveal = min(
                max(upNextPanelHeight - max(down, 0), 0),
                upNextPanelHeight)
            session.updateFullscreenDrag(downAmount: 0)
        } else if down < 0 {
            // 上プル：「その他の動画」欄が指追従で出る
            fetchUpNextIfNeeded()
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
        guard !showSettings, fullscreenChatPanel == nil else {
            resetFullscreenDragLock()
            session.updateFullscreenDrag(downAmount: 0)
            return
        }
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
    private var liveViewerCount: String? {
        guard let text = session.currentVideo?.viewCountText,
              !text.isEmpty else { return nil }
        let cleaned = text
            .replacingOccurrences(of: "視聴中", with: "")
            .replacingOccurrences(of: "人が", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    private var fullscreenControlsOverlay: some View {
            ZStack {
                    Color.black.opacity(0.3)
                        .opacity(fullscreenControlsOpacity)
                        .allowsHitTesting(false)
                    centerControls(size: 56, spacing: 56,
                                   skipScale: 0.95)
                        .opacity(fullscreenControlsOpacity)
                        .allowsHitTesting(
                            showControls
                                && fullscreenOverlayPullOpacity >= 1)
                        .accessibilityHidden(!showControls)
                    // ライブ人数（右下・すりガラス、シークバーと
                    // 同じ高さ）。オーバーレイ表示中は消える
                    if session.currentVideo?.isLive == true,
                       let count = liveViewerCount {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(YTColor.red)
                                .frame(width: 8, height: 8)
                            Image(systemName: "person")
                            Text(count)
                        }
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .ytFrostedCapsule()
                        .opacity(1 - fullscreenControlsOpacity)
                        .allowsHitTesting(false)
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .bottomTrailing)
                        .padding(.trailing, interfaceLandscape
                                 ? 16 : 56)
                        .padding(.bottom, 20)
                    }
                    VStack {
                        // 間隔2pt＋歯車枠内の円の余白4ptで、
                        // 吹き出し円と歯車円の見た目の間隔は6pt。
                        // 吹き出し円40ptは歯車円40ptと同寸で、
                        // 上端12pt・中心32ptに揃う
                        HStack(spacing: 2) {
                            Button { session.exitFullscreen() } label: {
                                Image(systemName: "chevron.down")
                                    .foregroundColor(.white)
                                    .font(.title3)
                                    .frame(width: 48, height: 48)
                                    .ytFrostedCircleOnly(size: 40)
                                    .contentShape(Rectangle())
                            }
                            Spacer()
                            if showsFullscreenChatButton {
                                Button {
                                    onFullscreenChatTap?()
                                } label: {
                                    Image(systemName: "text.bubble")
                                        .foregroundColor(.white)
                                        .font(.title3)
                                        .frame(width: 40, height: 40)
                                        .ytFrostedCircle()
                                        .contentShape(Circle())
                                }
                                .accessibilityLabel(L("ライブチャット"))
                            }
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showSettings = true
                                }
                            } label: {
                                Image(systemName: "gearshape")
                                    .foregroundColor(.white)
                                    .font(.title3)
                                    .frame(width: 48, height: 48)
                                    .ytFrostedCircleOnly(size: 40)
                                    .contentShape(Rectangle())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .opacity(fullscreenControlsOpacity)
                        .allowsHitTesting(showControls
                                          && fullscreenOverlayPullOpacity >= 1)
                        Spacer()
                        if !controller.chapters.isEmpty {
                            CurrentChapterLabelView(
                                controller: controller,
                                clock: controller.clock,
                                scrubState: scrubState,
                                isScrubbing: isScrubbing)
                                .opacity((showControls || isScrubbing)
                                         ? fullscreenOverlayPullOpacity : 0)
                                .allowsHitTesting(false)
                        }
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
                                .ytFrostedCapsule()
                                .opacity(fullscreenControlsOpacity)
                                .allowsHitTesting(false)
                            ObservedSeekBarView(controller: controller,
                                                clock: controller.clock,
                                                scrubState: scrubState,
                                                isScrubbing: $isScrubbing,
                                                isLive: session.currentVideo?.isLive ?? false) { target in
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
                                     && (controller.duration > 0
                                         || (session.currentVideo?.isLive ?? false))
                                     ? fullscreenOverlayPullOpacity : 0)
                            // 非表示中も下端帯を掴めばシーク開始できる
                            // （掴んだ時点でコントロールを表示する）
                            .allowsHitTesting(fullscreenOverlayPullOpacity >= 1)
                            Button { session.exitFullscreen() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .foregroundColor(.white)
                                    .frame(width: 48, height: 48)
                                    .ytFrostedCircleOnly(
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
                    // セーフエリアは足さず画面端寄りに置く
                    // （膜の全画面オーバーレイと同じ）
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
            .padding(.leading, 24 + (interfaceLandscape
                                     ? windowSafeInsets.left : 0))
            .padding(.trailing, 12 + (interfaceLandscape
                                       ? windowSafeInsets.right : 0))
            .padding(.top, 10)

            if session.upNext.isEmpty {
                Text(verbatim: L("関連動画を読み込み中…"))
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.7))
                    .padding(.leading, 24 + (interfaceLandscape
                                              ? windowSafeInsets.left : 0))
                    .padding(.trailing, 24)
                    .padding(.bottom, 16)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    // 全カード（1024pxサムネイル含む）を一度に
                    // 構築せず、表示範囲に入った分だけ作る
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(session.upNext) { next in
                            upNextCard(next, width: cardWidth)
                        }
                    }
                    .padding(.leading, 24 + (interfaceLandscape
                                              ? windowSafeInsets.left : 0))
                    .padding(.trailing, 24 + (interfaceLandscape
                                               ? windowSafeInsets.right : 0))
                    .padding(.bottom, 16)
                }
                // ScrollViewが縦に伸びると下詰めが効かない
                // ため、カードの高さ分に固定する
                .frame(height: cardWidth * 9.0 / 16.0 + 86)
                // 横スクロールしたタッチでは、途中で縦に
                // 切り替えても欄の閉じ追従を始めない
                .onScrollGeometryChange(for: CGFloat.self) {
                    $0.contentOffset.x
                } action: { _, offsetX in
                    upNextListOffsetX = offsetX
                    if let start =
                        upNextListTouchStartOffsetX,
                       abs(offsetX - start) > 4 {
                        upNextListScrolledHorizontally = true
                    }
                }
                .onScrollPhaseChange { _, phase in
                    switch phase {
                    case .tracking:
                        // 減速中に触れて止めた場合は
                        // 横スクロール扱いを続ける
                        if !upNextListScrolledHorizontally {
                            upNextListTouchStartOffsetX =
                                upNextListOffsetX
                        }
                    case .idle:
                        upNextListScrolledHorizontally = false
                        upNextListTouchStartOffsetX = nil
                    default:
                        break
                    }
                }
            }
        }
        // 下詰めにして上を空ける（映像が見える）
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .bottomLeading)
        // 文字サイズ拡大でカード下部が欄から切れないよう
        // Dynamic Typeの上限を付ける（通常時は不変）
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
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
                .overlay(alignment: .topLeading) {
                    if next.isMembersOnly {
                        MembersOnlyBadge(padding: 8)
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
                        AvatarStackView(
                            urls: (next.collaborators ?? [])
                                .compactMap(\.avatarURL),
                            fallbackURL: next.channelAvatarURL,
                            size: 36,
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

    /// 「その他の動画」欄が空のまま開かれたら関連動画を
    /// 取得し直す。動画ページ側の詳細取得が省かれた／
    /// 間に合わなかった場合に「読み込み中…」で止まるため。
    /// キャッシュ分で空なら強制再取得を1回だけ試す
    private func fetchUpNextIfNeeded() {
        guard session.upNext.isEmpty,
              !session.isMusicTrack,
              let video = session.currentVideo else { return }
        if upNextFetchAttemptedID == video.id {
            // 取得中／失敗直後は重ねない。失敗後は時刻を
            // 過ぎていれば開いたままでも再試行できる
            guard let retryAfter = upNextFetchRetryAfter,
                  Date() >= retryAfter,
                  upNextFetchFailureCount < 3 else { return }
        } else {
            upNextFetchAttemptedID = video.id
            upNextFetchFailureCount = 0
        }
        upNextFetchRetryAfter = nil
        Task { @MainActor in
            let api = InnerTubeData()
            var page = try? await api.watch(videoID: video.id)
            if page?.upNext.isEmpty != false {
                page = try? await api.watch(videoID: video.id,
                                             forceRefresh: true)
            }
            if session.currentVideo?.id == video.id,
               session.upNext.isEmpty,
               let upNext = page?.upNext, !upNext.isEmpty {
                session.upNext = upNext
                upNextFetchFailureCount = 0
                upNextFetchRetryAfter = nil
                return
            }
            // 失敗時は試行済み印を残したまま「読み込み中…」で
            // 止まらないよう、時間を置いて再試行する
            guard session.currentVideo?.id == video.id,
                  session.upNext.isEmpty,
                  upNextFetchAttemptedID == video.id else { return }
            upNextFetchFailureCount += 1
            guard upNextFetchFailureCount < 3 else { return }
            upNextFetchRetryAfter =
                Date().addingTimeInterval(3)
            try? await Task.sleep(nanoseconds: 3_100_000_000)
            guard !Task.isCancelled,
                  showUpNext
                    || fullscreenTransition.upNextReveal > 0
            else { return }
            fetchUpNextIfNeeded()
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
                .ytFrostedCircleOnly()
                .contentShape(Rectangle())
        }
    }
}

/// フローティングミニプレーヤー（公式現行方式：左上再生/一時停止、右上閉じる、下端赤プログレス）
struct MiniPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var controller: PlayerController
    /// スナップ済み位置はtransition.miniBaseOffset（遷移の着地／起点と共有）。
    /// 購読するのは位置だけ（進行度の毎フレーム変化で、透明な
    /// ミニ側まで再評価されないようにする）
    private let transition: PageTransitionState
    /// フェード遷移の開始・終了で下敷き表示を切り替えるため、
    /// 変化がまれなフラグ側だけを購読する
    @ObservedObject private var transitionFlags: PageTransitionFlagsState
    @ObservedObject private var miniOffset: MiniOffsetState
    @State private var dragOffset: CGSize = .zero
    /// ドラッグ中か。キャンセルでonEndedが来なくても
    /// GestureStateは自動で戻るため、その変化で
    /// dragOffsetの残りを戻す
    @GestureState private var miniTouchActive = false
    /// 差し替え直後だけサムネイルを映像の下に敷く
    /// （レイヤーの初回フレーム待ちで黒く点滅しないため。
    /// 16:9でない動画の黒帯に残らないよう短時間で消す）
    @State private var showThumbnailUnderlay = false
    @State private var thumbnailUnderlayOpacity: Double = 1
    /// ミニ側映像レイヤー。下敷きを初回フレーム準備まで
    /// 保持するために参照する
    @State private var miniPlayerLayer: AVPlayerLayer?
    /// フェード遷移中は、ミニ側ビューがminiRevealedの変化後に
    /// 生成されても下敷きが出るよう、現在の状態から直接判定する
    private var fadeThumbnailUnderlayActive: Bool {
        session.miniRevealed && transitionFlags.isFadeTransition
    }
    /// 下敷きの保持タスクを、表示状態の組み合わせごとに
    /// 張り替えるためのID
    private var thumbnailUnderlayTaskID: String {
        "\(session.currentVideo?.id ?? "")-"
            + "\(session.miniRevealed)-"
            + "\(transitionFlags.isFadeTransition)-"
            + "\(controller.playbackStarted)"
    }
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
        self.transition = session.transition
        _transitionFlags = ObservedObject(
            wrappedValue: session.transition.flags)
        _miniOffset = ObservedObject(
            wrappedValue: session.transition.miniOffset)
        self.onMusicTap = onMusicTap
    }

    var body: some View {
        // 動画ページ表示中（透明）の間は中身を作らない。
        // session/controllerの変化で再評価されても空の枠だけ
        // なので安い。着地直前の復帰（miniLayerWarmed→
        // miniRevealed）で従来通り中身が戻るため、映像
        // レイヤーの温め・下敷き・差し替えのタイミングは不変。
        // 枠寸法は定位置計測（RootViewのGeometryReader）が
        // ずれないよう通常時と同じ240×135に固定する
        if session.presentedVideo != nil,
           !session.miniLayerWarmed,
           !session.miniRevealed {
            Color.clear
                .frame(width: 240, height: 240 * 9.0 / 16.0)
        } else if let video = session.currentVideo {
            // 公式埋め込み表示中か。埋め込みはミニ側ボタンで
            // 操作できず進捗も取れないため、再生ボタンと
            // 進捗線は出さない（効かない表示を残さない）
            let isEmbedActive = session.embedVideoID == video.id
                && session.presentedVideo == nil
                && controller.errorMessage != nil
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
                                || fadeThumbnailUnderlayActive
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
                                            usesCachedImageOnly: true,
                                            fadesIn: false,
                                            cropsBlackBars: false)
                                    .frame(width: underlay.width,
                                           height: underlay.height)
                                    .clipped()
                                    // transition(.opacity)は付けない
                                    // （点滅増幅のため）。消す時は
                                    // 不透明度を明示的に溶かす
                                    .opacity(fadeThumbnailUnderlayActive
                                             || !controller.playbackStarted
                                             ? 1
                                             : thumbnailUnderlayOpacity)
                            }
                            // 動画ページ表示中はミニ側の映像レイヤーを
                            // 階層から外す（透明でも2枚重なると遷移中の
                            // 合成が重くなるため）。縮小時はminiRevealedで
                            // 着地直前に戻し、下敷きサムネイルで初回
                            // フレーム待ちの黒点滅を繋ぐ
                            // 埋め込みは自動再生のため、動画ページ側と
                            // 同時に出すと音声が二重になる。ページ表示中
                            // （最小化遷移の着地直前含む）はミニ側に出さず、
                            // 通常再生の再読み込み中（エラー解消後）も出さない
                            if isEmbedActive {
                                SharedEmbedPlayerView(videoID: video.id)
                                    .allowsHitTesting(false)
                            } else if session.presentedVideo == nil
                                || session.miniRevealed
                                || session.miniLayerWarmed {
                                PlayerLayerView(
                                    player: controller.player,
                                    reducedRenderScale: true) { layer in
                                    miniPlayerLayer = layer
                                    session.registerPiPLayer(layer)
                                }
                            }
                        }
                    }
                    // 高さは遷移側の着地サイズ（幅240の16:9）と
                    // 寸法固定で一致させる。aspectRatio任せだと
                    // 子（下敷き等）の寸法で高さが揺れる余地がある
                    .frame(width: 240, height: 240 * 9.0 / 16.0)

                    HStack {
                        if !isEmbedActive {
                            Button {
                                controller.togglePlayPause()
                            } label: {
                                Image(systemName:
                                    controller.isPlaybackActive
                                      ? "pause.fill" : "play.fill")
                                    .font(.footnote)
                                    .foregroundColor(.white)
                                    .frame(width: 30, height: 30)
                                    .ytFrostedCircle()
                            }
                            .accessibilityLabel(L(
                                controller.isPlaybackActive
                                    ? "一時停止" : "再生"))
                        }
                        Spacer()
                        Button { session.close() } label: {
                            Image(systemName: "xmark")
                                .font(.footnote.bold())
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .ytFrostedCircle()
                        }
                        .accessibilityLabel(L("閉じる"))
                    }
                    .padding(6)
                    // ドラッグ中はボタン無効（枠が指に追従し、離した時も
                    // ボタンが指の下に残って誤発火するため）
                    .allowsHitTesting(dragOffset == .zero)

                    if controller.isBuffering, !isEmbedActive {
                        ProgressView().tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                // 赤プログレスラインは映像の下端内側に重ねる。
                // 映像の下（外側）に置くと、最小化遷移で映像下端に
                // 付いてきたシークバーと位置がずれ、差し替えの
                // 瞬間にガクっと少し下へ跳んで見えていた
                .overlay(alignment: .bottom) {
                    if !isEmbedActive {
                        MiniProgressLineView(
                            controller: controller,
                            clock: controller.clock,
                            isLive: video.isLive)
                            .frame(height: 2.5)
                    }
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
            // 枠全体を当たり判定にし、下のフィードへ
            // タップ／ドラッグが貫通しないようにする
            // （映像レイヤーや透明部で抜けることがあった）
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.001))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .offset(CGSize(width: miniOffset.value.width + dragOffset.width,
                           height: miniOffset.value.height + dragOffset.height))
            // 下へ運ぶと薄れて閉じる予告（横・上では薄れない。本家方式）
            .opacity(miniDragOpacity)
            // miniRevealedの変化イベントだけに頼ると、フェード
            // 最小化では中身の生成時点で既にtrueになっており
            // 下敷きが出なかった。現在の表示状態でタスクを
            // 張り替え、通常遷移の着地時とフェード終了後の
            // どちらでもフレーム準備まで下敷きを保持する。フェード中は
            // fadeThumbnailUnderlayActiveで直接表示しつつ、
            // showThumbnailUnderlayも先に立てておく。立てないと
            // フェード完了の瞬間に直接表示が切れ、タスクが
            // 立てるまでの1フレーム下敷きが抜けて点滅する
            .task(id: thumbnailUnderlayTaskID) {
                guard session.miniRevealed else { return }
                showThumbnailUnderlay = true
                thumbnailUnderlayOpacity = 1
                guard !transitionFlags.isFadeTransition,
                      controller.playbackStarted else {
                    return
                }
                // 固定0.5秒で外すと、停止中などフレーム未着の
                // 時にサムネイルが黒へ溶けて点滅していた。
                // 初回フレーム準備まで保持し（最大2秒）、
                // その後に溶かす
                let completed = await waitForThumbnailFrameReady {
                    miniPlayerLayer
                }
                guard completed, !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    thumbnailUnderlayOpacity = 0
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                showThumbnailUnderlay = false
                thumbnailUnderlayOpacity = 1
            }
            // ドラッグは自由移動（四隅スナップ）。動画ページへは
            // タップでのみ拡大する。閉じるのは公式同様、画面下部
            // （タブバー付近）まで運んだ時だけ。上の方に置いた状態で
            // 少し下げても閉じない
            // 追従開始は0pt（凌指示）。minimumDistance: 0 のドラッグは
            // 通常の .gesture だとタップ（動画ページへ拡大）を奪うため
            // simultaneousGesture にして、動かさないタップは拡大、
            // 動かしたらドラッグとして両立させる
            // ドラッグは排他ジェスチャーにする。simultaneousだと
            // 下のスクロールも一緒に動いて貫通し、特に映像
            // レイヤーの無い注意文動画で目立っていた。
            // タップ拡大判定はドラッグonEnded側のまま
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($miniTouchActive) { _, state, _ in
                        state = true
                    }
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
                        let leftX = leftSnapX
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
                        let leftX = leftSnapX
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
            // キャンセルでonEndedが来ない場合の補完。
            // 通常終了ではdragOffsetが戻っているか、
            // 閉じるフェード中（miniClosing）なので何もしない
            .onChange(of: miniTouchActive) { _, active in
                guard !active, dragOffset != .zero,
                      !session.miniClosing else { return }
                miniTouchEnded = true
                withAnimation(.spring(response: 0.35,
                                      dampingFraction: 0.8)) {
                    dragOffset = .zero
                }
            }
            // 曲・動画が切り替わったら前のドラッグ量を残さない
            .onChange(of: session.currentVideo?.id) { _, _ in
                dragOffset = .zero
                miniTouchEnded = true
            }
            .onDisappear {
                dragOffset = .zero
                miniTouchEnded = true
            }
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
            // Music画面と同じく寸法指定を512pxへ寄せる
            // （生URLの小さい正方形指定＋埋め草のままだと
            // 黒帯＋低解像度になる）
            return video.thumbnailURL.map {
                MusicArtworkURL.transform($0, size: 512)
            }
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

    /// 左隅スナップ時のXオフセット（右下の定位置が原点）。
    /// 定位置は右セーフエリア＋10pt、左隅は左セーフエリア
    /// ＋10ptに置く。画面全幅で計算すると横画面で左右の
    /// セーフエリア分だけ左へ行き過ぎ、画面外へはみ出す
    private var leftSnapX: CGFloat {
        let screen = UIScreen.main.bounds
        let safe = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
        return -(screen.width - safe.left - safe.right - 240 - 20)
    }

    /// 上隅スナップ時のYオフセット（右下の定位置が原点）。
    /// 上端はセーフエリア内（ダイナミックアイランドの下）＋10ptに置く。
    /// 定位置の上端は画面下端セーフエリアから58pt上（RootView）
    private var topSnapY: CGFloat {
        let screen = UIScreen.main.bounds
        let safe = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
        // 横画面は上セーフエリア（0）基準。縦画面の値を
        // 使うとその分だけ下に浮いて止まる
        let safeTop = screen.width > screen.height
            ? safe.top
            : (session.portraitSafeTop > 0
               ? session.portraitSafeTop : safe.top)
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


/// HLSプレイリスト取得を URLSession 経由に差し替えるローダー。
/// VP9絞り込み・HDR variant除外でマスター書き換えが要る
/// 候補だけが経由し、セグメントはhttpsへリダイレクトして
/// AVPlayerに直接取らせる。プレイリストはAPIと同じ経路・
/// 同じUAで取得して書き換えてから渡す。

/// 動画ページ詳細のスナップショット（間引き用）
struct VideoDetailSnapshot {
    var videoID: String
    var fetchedAt: Date
    var detail: VideoItem?
    var channel: ChannelItem?
    var comments: [CommentItem]
    var upNext: [VideoItem]
    var commentsNextToken: String?
    var isSubscribed: Bool
    var likeState: Int
    var timedToken: String?
    var commentsToken: String?
    var commentsSortTokens: CommentSortTokens?
    var createCommentParams: String?
    var liveChatContinuation: String?
    var liveChatTopContinuation: String?
    var liveChatAllContinuation: String?
    var liveChatStartsWithTop: Bool?
    var liveChatIsReplay: Bool
    var liveChatSendParams: String?
    /// コメント取得まで完了したか。失敗回は詳細・概要だけ
    /// 保持し、戻った時にコメントだけ取り直す
    var commentsFetched: Bool = true
}

/// 動画ページのUI状態（ミニ⇄ページで保持する分）
struct VideoPageUIState {
    var videoID: String
    var showDescription = false
    var showCommentsSheet = false
    var showLiveChatSheet = false
    var chatReplayShown = false
    var scrollOffset: CGFloat = 0
}
