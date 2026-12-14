import SwiftUI
import AVFoundation
import AVKit
import UIKit
import UniformTypeIdentifiers

/// AVPlayer の薄いラッパー。再生URL解決（InnerTube）から再生まで。
@MainActor
final class PlayerController: ObservableObject {
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    /// バッファ済み割合 0〜1（公式のグレーのバッファバー用）
    @Published var bufferedFraction: Double = 0
    @Published var errorMessage: String?
    @Published var rate: Float = 1.0
    @Published var qualities: [InnerTube.QualityOption] = []
    @Published var selectedQualityHeight: Int? = nil // nil=自動
    @Published var captionTracks: [InnerTube.CaptionTrackInfo] = []
    @Published var selectedCaptionID: String? = nil // nil=字幕OFF
    @Published var currentCaption: String? = nil
    @Published var chapters: [Chapter] = []
    @Published var ended = false
    @Published var premiereDate: Date? = nil
    @Published var isUpcoming = false
    private var captionCues: [InnerTube.CaptionCue] = []

    let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var candidates: [InnerTube.StreamCandidate] = []
    private var attempts: [(candidate: InnerTube.StreamCandidate, proxied: Bool)] = []
    private var streamLoader: StreamProxyLoader?
    private var lastLoaderStatus: String = ""
    private var candidateIndex = 0
    private var loadGeneration = 0
    @Published private(set) var currentVideoID: String?
    /// 終端で頭に戻して再生し直す（ショート用）
    var loopEnabled = false
    /// 先読み済みストリーム候補（ショートの次動画用）
    private var prefetchedCandidates: [String: [InnerTube.StreamCandidate]] = [:]
    private var prefetching = Set<String>()

    /// 次に再生する動画のストリーム候補を事前解決しておく
    func prefetch(videoID: String) {
        guard prefetchedCandidates[videoID] == nil,
              !prefetching.contains(videoID),
              currentVideoID != videoID else { return }
        prefetching.insert(videoID)
        Task {
            let urls = try? await InnerTube.resolveStreamURLs(videoID: videoID)
            prefetching.remove(videoID)
            if let urls, !urls.isEmpty {
                if prefetchedCandidates.count > 8 {
                    prefetchedCandidates.removeAll()
                }
                prefetchedCandidates[videoID] = urls
            }
        }
    }
    private var endObserver: NSObjectProtocol?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let item = self.player.currentItem {
                    let d = item.duration.seconds
                    self.duration = d.isFinite ? d : 0
                    if self.duration > 0,
                       let range = item.loadedTimeRanges.last?.timeRangeValue {
                        let bufferedEnd = range.start.seconds + range.duration.seconds
                        self.bufferedFraction = min(max(bufferedEnd / self.duration, 0), 1)
                    }
                }
                self.isPlaying = self.player.rate > 0
                self.updateCaption(at: self.currentTime)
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
                    self.player.seek(to: .zero)
                    self.player.play()
                    self.applyRate()
                } else {
                    self.ended = true
                    self.isPlaying = false
                }
            }
        }
    }

    func load(videoID: String, autoplay: Bool = true) {
        guard currentVideoID != videoID else {
            if autoplay && player.rate == 0 { play() }
            return
        }
        currentVideoID = videoID
        isLoading = true
        errorMessage = nil
        currentTime = 0
        duration = 0
        ended = false
        chapters = []
        qualities = []
        captionTracks = []
        selectedCaptionID = nil
        captionCues = []
        currentCaption = nil
        premiereDate = nil
        isUpcoming = false
        Task {
            if let info = await InnerTube.playbackInfo(videoID: videoID),
               currentVideoID == videoID {
                qualities = info.qualities
                captionTracks = info.captionTracks
                premiereDate = info.premiereDate
                isUpcoming = info.isUpcoming
            }
        }
        candidates = []
        candidateIndex = 0
        loadGeneration += 1
        let generation = loadGeneration
        Task {
            do {
                let urls: [InnerTube.StreamCandidate]
                if let cached = prefetchedCandidates.removeValue(forKey: videoID) {
                    urls = cached
                } else {
                    urls = try await InnerTube.resolveStreamURLs(videoID: videoID)
                }
                guard generation == loadGeneration, currentVideoID == videoID else { return }
                candidates = urls
                // プロキシ経由を全部試してから、直fetchも試す
                attempts = urls.map { ($0, true) } + urls.map { ($0, false) }
                startCandidate(autoplay: autoplay, generation: generation)
            } catch {
                guard generation == loadGeneration, currentVideoID == videoID else { return }
                isLoading = false
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    /// 候補URLで再生開始。アイテムが失敗したら次の候補へ自動で切り替える。
    private func startCandidate(autoplay: Bool, generation: Int) {
        guard candidateIndex < attempts.count else {
            isLoading = false
            if errorMessage == nil {
                errorMessage = "再生できませんでした（ストリーム取得は成功、再生開始に失敗）"
            }
            return
        }
        let attempt = attempts[candidateIndex]
        let asset: AVURLAsset
        if attempt.proxied {
            // AVPlayer 直fetchだと googlevideo に弾かれるため、
            // URLSession 経由のプロキシローダーで取得する（APIと同じ経路・UA）。
            let loader = StreamProxyLoader()
            loader.userAgent = attempt.candidate.userAgent
            loader.onStatus = { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.lastLoaderStatus = status
                }
            }
            streamLoader = loader
            asset = AVURLAsset(url: StreamProxyLoader.proxied(attempt.candidate.url))
            asset.resourceLoader.setDelegate(loader, queue: StreamProxyLoader.queue)
        } else {
            streamLoader = nil
            asset = AVURLAsset(url: attempt.candidate.url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": [
                    "User-Agent": attempt.candidate.userAgent,
                ],
            ])
        }
        let item = AVPlayerItem(asset: asset)
        applyQuality(to: item)
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, generation == self.loadGeneration,
                      item === self.player.currentItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.isLoading = false
                    self.errorMessage = nil
                case .failed:
                    self.candidateIndex += 1
                    if self.candidateIndex < self.attempts.count {
                        self.startCandidate(autoplay: autoplay, generation: generation)
                    } else {
                        self.isLoading = false
                        let nsError = item.error as NSError?
                        self.errorMessage = "再生エラー: "
                            + (item.error?.localizedDescription ?? "不明")
                            + (nsError.map { " (\($0.domain) \($0.code))" } ?? "")
                            + (self.lastLoaderStatus.isEmpty
                               ? "" : " / 取得: \(self.lastLoaderStatus)")
                    }
                default:
                    break
                }
            }
        }
        player.replaceCurrentItem(with: item)
        if autoplay { play() }
        // 一定時間 readyToPlay にならなければ次の候補を試す
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard generation == loadGeneration,
                  item === player.currentItem,
                  item.status != .readyToPlay,
                  candidateIndex + 1 < attempts.count else { return }
            candidateIndex += 1
            startCandidate(autoplay: autoplay, generation: generation)
        }
    }

    func setQuality(height: Int?) {
        selectedQualityHeight = height
        if let item = player.currentItem {
            applyQuality(to: item)
        }
    }

    private func applyQuality(to item: AVPlayerItem) {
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
            item.preferredMaximumResolution = .zero
            item.preferredPeakBitRate = 0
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
        let cue = captionCues.last { $0.start <= time && time < $0.end }
        if cue?.text != currentCaption {
            currentCaption = cue?.text
        }
    }

    var currentChapter: Chapter? {
        chapters.last { $0.start <= currentTime }
    }

    /// ダウンロード済みファイルのオフライン再生
    func loadFile(url: URL, videoID: String) {
        loadGeneration += 1
        currentVideoID = videoID
        isLoading = false
        errorMessage = nil
        ended = false
        currentTime = 0
        duration = 0
        let item = AVPlayerItem(url: url)
        applyQuality(to: item)
        player.replaceCurrentItem(with: item)
        play()
    }

    func play() {
        if ended {
            ended = false
            player.seek(to: .zero)
        }
        player.play()
        applyRate()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func togglePlayPause() {
        if player.rate > 0 { pause() } else { play() }
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if player.rate > 0 { applyRate() }
    }

    private func applyRate() {
        if rate != 1.0 {
            player.rate = rate
        }
    }

    func seek(to seconds: Double) {
        ended = false
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    func seekBy(_ delta: Double) {
        let target = min(max(currentTime + delta, 0),
                         duration > 0 ? duration : currentTime + delta)
        seek(to: target)
    }

    func stop() {
        loadGeneration += 1
        statusObservation?.invalidate()
        statusObservation = nil
        candidates = []
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoID = nil
        isPlaying = false
        errorMessage = nil
    }
}

/// アプリ全体で共有する再生セッション（ミニプレーヤーの要）。
/// 動画ページは全面表示、閉じるとフローティングミニプレーヤーになる（公式方式）。
@MainActor
final class PlaybackSession: NSObject, ObservableObject,
                             AVPictureInPictureControllerDelegate {
    let player = PlayerController()
    /// 現在再生中（ミニプレーヤー含む）の動画
    @Published var currentVideo: VideoItem?
    /// 全面表示中の動画ページ（nil ならミニプレーヤー表示）
    @Published var presentedVideo: VideoItem?
    /// 最小化ドラッグの進行度 0=動画ページ 1=ミニプレーヤー（指追従遷移用）
    @Published var pageDragProgress: CGFloat = 0

    private var pipController: AVPictureInPictureController?
    private weak var pipPlayerLayer: AVPlayerLayer?
    /// PiPから戻る時に動画ページを開き直すか
    private var restorePresentedOnPiPStop = false

    override init() {
        super.init()
    }

    func open(_ video: VideoItem) {
        LocalWatchHistory.record(video)
        if currentVideo?.id != video.id {
            currentVideo = video
            player.load(videoID: video.id)
        } else if player.currentVideoID == nil {
            player.load(videoID: video.id)
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            presentedVideo = video
        }
    }

    /// ダウンロード済みファイルを開く
    func openLocal(video: VideoItem, fileURL: URL) {
        currentVideo = video
        player.loadFile(url: fileURL, videoID: video.id)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            presentedVideo = video
        }
    }

    /// 動画ページを閉じてミニプレーヤーへ
    func minimize() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            presentedVideo = nil
            pageDragProgress = 0
        }
    }

    /// ミニプレーヤーを閉じて再生終了
    func close() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            presentedVideo = nil
            currentVideo = nil
        }
        player.stop()
    }

    var showsMiniPlayer: Bool {
        currentVideo != nil && presentedVideo == nil
    }

    // MARK: PiP

    /// 表示中のプレーヤーレイヤーを登録（ボタン開始・自動PiPの起点）。
    /// レイヤーが差し替わったらコントローラを作り直す。
    func registerPiPLayer(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipPlayerLayer === layer, pipController != nil { return }
        pipPlayerLayer = layer
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        // ホームに戻った時に自動でPiPへ（公式方式、iOS 14.2+）
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
    }

    func startPiP(playerLayer: AVPlayerLayer) {
        registerPiPLayer(playerLayer)
        startPiP()
    }

    func startPiP() {
        guard let pipController,
              !pipController.isPictureInPictureActive,
              player.currentVideoID != nil else { return }
        restorePresentedOnPiPStop = presentedVideo != nil
        pipController.startPictureInPicture()
    }

    /// アプリがバックグラウンドへ移る時、再生中ならPiP開始（公式方式）
    func startPiPIfPlaying() {
        guard player.isPlaying else { return }
        startPiP()
    }

    var isPiPActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            if restorePresentedOnPiPStop, let video = currentVideo {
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
        view.playerLayer.videoGravity = zoomed ? .resizeAspectFill : .resizeAspect
        view.backgroundColor = .black
        onLayerReady?(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
        uiView.playerLayer.videoGravity = zoomed ? .resizeAspectFill : .resizeAspect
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
    var onToggleControls: () -> Void
    /// 縦ドラッグ追従（translation.height をそのまま渡す）
    var onVerticalDragChanged: ((CGFloat) -> Void)? = nil
    /// 縦ドラッグ終了（最終translationと予測translation）
    var onVerticalDragEnded: ((CGFloat, CGFloat) -> Void)? = nil

    @State private var accumulatedSeek: Double = 0
    @State private var seekResetTask: Task<Void, Never>? = nil
    @State private var boostTask: Task<Void, Never>? = nil
    @State private var pinchBaseZoomed = false
    /// 横スライドシーク開始時の再生位置（公式のスライドスクラブ用）
    @State private var slideScrubStart: Double? = nil

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            // ダブルタップ ±10秒（連続で累積、公式方式）/ シングルで表示切替
            .gesture(
                SpatialTapGesture(count: 2)
                    .onEnded { value in
                        let width = UIScreen.main.bounds.width
                        let delta: Double = value.location.x < width / 2 ? -10 : 10
                        if (accumulatedSeek > 0) != (delta > 0) {
                            accumulatedSeek = 0
                        }
                        accumulatedSeek += delta
                        seekIndicatorRight = delta > 0
                        controller.seekBy(delta)
                        seekIndicator = "\(abs(Int(accumulatedSeek)))秒"
                        seekResetTask?.cancel()
                        seekResetTask = Task {
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            guard !Task.isCancelled else { return }
                            accumulatedSeek = 0
                            seekIndicator = nil
                        }
                    }
                    .exclusively(before: SpatialTapGesture(count: 1).onEnded { _ in
                        onToggleControls()
                    })
            )
            // 長押しで2倍速（離すと戻る）。シーク中・移動したら無効
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if abs(value.translation.width) > 12
                            || abs(value.translation.height) > 12 {
                            boostTask?.cancel()
                            boostTask = nil
                            return
                        }
                        guard boostTask == nil, !isBoosting, !isScrubbing else { return }
                        boostTask = Task {
                            try? await Task.sleep(nanoseconds: 400_000_000)
                            guard !Task.isCancelled, !isScrubbing else { return }
                            isBoosting = true
                            controller.player.rate = 2.0
                        }
                    }
                    .onEnded { _ in
                        boostTask?.cancel()
                        boostTask = nil
                        if isBoosting {
                            isBoosting = false
                            if controller.isPlaying {
                                controller.player.rate = controller.rate
                            }
                        }
                    }
            )
            // 縦ドラッグで指追従遷移（上=全画面 / 下=最小化・全画面解除、公式方式）
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard abs(value.translation.height)
                                > abs(value.translation.width) else { return }
                        onVerticalDragChanged?(value.translation.height)
                    }
                    .onEnded { value in
                        onVerticalDragEnded?(
                            value.translation.height,
                            value.predictedEndTranslation.height)
                    }
            )
            // 横スライドでシーク（公式方式: 指を滑らせて再生位置を移動）
            .simultaneousGesture(
                DragGesture(minimumDistance: 32)
                    .onChanged { value in
                        guard abs(value.translation.width)
                                > abs(value.translation.height) * 1.5,
                              controller.duration > 0 else { return }
                        if slideScrubStart == nil {
                            slideScrubStart = controller.currentTime
                        }
                        guard let start = slideScrubStart else { return }
                        let width = max(UIScreen.main.bounds.width, 1)
                        let target = min(max(
                            start + Double(value.translation.width / width)
                                * controller.duration, 0), controller.duration)
                        controller.seek(to: target)
                        seekIndicatorRight = value.translation.width > 0
                        seekIndicator = Format.timeLabel(target)
                    }
                    .onEnded { _ in
                        slideScrubStart = nil
                        seekResetTask?.cancel()
                        seekResetTask = Task {
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            guard !Task.isCancelled else { return }
                            seekIndicator = nil
                        }
                    }
            )
            // ピンチでズーム（画面いっぱいに拡大 / 戻す、公式方式）
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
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
    var onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let shown = isScrubbing ? scrubValue : currentTime
            let fraction = duration > 0
                ? min(max(shown / duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.35))
                    .frame(height: isScrubbing ? 5 : 3)
                // バッファ済み（公式の明るいグレー部分）
                Capsule()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: width * min(max(bufferedFraction, fraction), 1),
                           height: isScrubbing ? 5 : 3)
                Capsule()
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
                        .offset(x: min(max(width * fraction - 7, 0),
                                       width - 14))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        isScrubbing = true
                        let ratio = min(max(value.location.x / width, 0), 1)
                        scrubValue = ratio * duration
                    }
                    .onEnded { _ in
                        guard duration > 0 else {
                            isScrubbing = false
                            return
                        }
                        isScrubbing = false
                        onSeek(scrubValue)
                    }
            )
            .animation(.easeOut(duration: 0.15), value: isScrubbing)
        }
        .frame(height: 28)
    }
}

/// ダブルタップ±10秒の表示（公式方式: タップした側に半円の波紋＋秒数）
struct SeekRippleView: View {
    let text: String
    let rightSide: Bool

    var body: some View {
        HStack(spacing: 0) {
            if rightSide { Spacer() }
            ZStack {
                // 画面端から広がる半円
                Circle()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 340, height: 340)
                    .offset(x: rightSide ? 150 : -150)
                VStack(spacing: 4) {
                    Image(systemName: rightSide
                          ? "forward.fill" : "backward.fill")
                        .font(.title3)
                    Text(text)
                        .font(.subheadline.bold())
                }
                .foregroundColor(.white)
            }
            .frame(width: 150)
            .clipped()
            if !rightSide { Spacer() }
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
        .background(Color.black.opacity(0.65))
        .clipShape(Capsule())
        .allowsHitTesting(false)
    }
}

/// 16:9 プレーヤー＋コントロール（公式寄せ：中央再生、右上設定、下部シーク＋全画面）
struct PlayerView: View {
    @ObservedObject var controller: PlayerController
    var onMinimize: (() -> Void)? = nil
    var nextVideo: VideoItem? = nil
    var onOpenNext: ((VideoItem) -> Void)? = nil
    var danmakuEnabled: Binding<Bool>? = nil
    var danmakuOverlay: AnyView? = nil

    // 再生開始時はコントロールを出さない（公式方式。タップで表示）
    @State private var showControls = false
    @State private var controlsHideTask: Task<Void, Never>? = nil
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showFullscreen = false
    /// 全画面プルの進行度 0〜1（指追従）
    @State private var fullscreenPull: CGFloat = 0
    @State private var showSettings = false
    @State private var seekIndicator: String? = nil
    @State private var seekIndicatorRight = true
    @State private var isBoosting = false
    @State private var zoomed = false
    @State private var playerLayer: AVPlayerLayer?
    @EnvironmentObject private var session: PlaybackSession

    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ZStack {
            Color.black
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
                onToggleControls: { toggleControls() },
                onVerticalDragChanged: { height in
                    if height > 0 {
                        // 下ドラッグ: ミニプレーヤーへ指追従で縮小
                        fullscreenPull = 0
                        session.pageDragProgress = min(height / 320, 1)
                    } else {
                        // 上プル: 全画面へ指追従で拡大
                        session.pageDragProgress = 0
                        fullscreenPull = min(-height / 220, 1)
                    }
                },
                onVerticalDragEnded: { height, predicted in
                    if height > 0 {
                        if height > 110 || predicted > 320 {
                            onMinimize?()
                        } else {
                            withAnimation(.spring(response: 0.38,
                                                  dampingFraction: 0.86)) {
                                session.pageDragProgress = 0
                            }
                        }
                    } else if height < 0 {
                        if height < -80 || predicted < -300 {
                            fullscreenPull = 0
                            showFullscreen = true
                        } else {
                            withAnimation(.spring(response: 0.38,
                                                  dampingFraction: 0.86)) {
                                fullscreenPull = 0
                            }
                        }
                    }
                }
            )

            if let danmakuOverlay {
                danmakuOverlay
                    .allowsHitTesting(false)
            }

            if controller.isLoading {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
            }

            // 字幕
            if let caption = controller.currentCaption {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.75))
                        .cornerRadius(4)
                        .padding(.horizontal, 16)
                        .padding(.bottom, showControls ? 44 : 12)
                }
                .allowsHitTesting(false)
            }

            // プレミア待機画面
            if controller.isUpcoming {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.largeTitle)
                    Text("プレミア公開はまだ始まっていません")
                        .font(.subheadline.bold())
                    if let date = controller.premiereDate {
                        Text("開始予定: \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote)
                    }
                }
                .foregroundColor(.white)
                .padding()
            }

            // 終了画面（次の動画カード、公式風）
            if controller.ended, let nextVideo {
                ZStack {
                    Color.black.opacity(0.65)
                    HStack(spacing: 16) {
                        Button {
                            controller.play()
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.title)
                                Text("もう一度見る")
                                    .font(.caption)
                            }
                            .foregroundColor(.white)
                        }
                        Button {
                            onOpenNext?(nextVideo)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CachedImage(url: nextVideo.thumbnailURL)
                                    .frame(width: 168, height: 94)
                                    .clipped()
                                    .cornerRadius(8)
                                Text(nextVideo.title)
                                    .font(.caption.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text("次の動画")
                                    .font(.caption2)
                                    .foregroundColor(.gray)
                            }
                            .frame(width: 168)
                        }
                    }
                    .padding()
                }
            }

            if let error = controller.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                    Text(error)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundColor(.white)
                .padding()
            }

            if isScrubbing {
                VStack {
                    Spacer()
                    VStack(spacing: 2) {
                        Text(Format.timeLabel(scrubValue)
                             + " / " + Format.timeLabel(controller.duration))
                            .font(.headline.monospacedDigit().bold())
                            .foregroundColor(.white)
                        if let chapter = controller.chapters.last(
                            where: { $0.start <= scrubValue }) {
                            Text(chapter.title)
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(10)
                    .padding(.bottom, 52)
                }
                .allowsHitTesting(false)
            }

            if showControls && controller.errorMessage == nil {
                controlsOverlay
                    .transition(.opacity)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .contentShape(Rectangle())
        // 指追従遷移: 下ドラッグで縮小して下がり、上プルで拡大して上がる
        .scaleEffect(playerScale, anchor: .top)
        .offset(y: playerOffsetY)
        .clipShape(RoundedRectangle(cornerRadius: session.pageDragProgress * 16))
        .overlay(alignment: .top) {
            if isBoosting {
                BoostPillView()
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: isBoosting)
        .overlay {
            if let seekIndicator {
                SeekRippleView(text: seekIndicator,
                               rightSide: seekIndicatorRight)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: seekIndicator)
        .fullScreenCover(isPresented: $showFullscreen) {
            FullscreenPlayerView(controller: controller)
        }
        .sheet(isPresented: $showSettings) {
            PlayerSettingsSheet(controller: controller,
                                danmakuEnabled: danmakuEnabled)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var playerScale: CGFloat {
        let minimize = CGFloat(1.0) - session.pageDragProgress * 0.38
        let fullscreen = 1 + fullscreenPull * 0.12
        return minimize * fullscreen
    }

    private var playerOffsetY: CGFloat {
        session.pageDragProgress * 300 - fullscreenPull * 60
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
        scheduleControlsHide()
    }

    /// 表示中コントロールは再生中なら3秒で自動非表示（公式方式）
    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard showControls else { return }
        controlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, controller.isPlaying,
                  !isScrubbing, !showSettings else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                showControls = false
            }
        }
    }

    private var controlsOverlay: some View {
        ZStack {
            // 背景はタップを通す（下のジェスチャーレイヤーが受ける）
            Color.black.opacity(0.3)
                .allowsHitTesting(false)

            // 中央: 再生・一時停止のみ（公式方式。±10秒はダブルタップ）
            Button {
                controller.togglePlayPause()
                scheduleControlsHide()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.white)
                    .frame(width: 80, height: 80)
                    .contentShape(Rectangle())
            }

            VStack {
                HStack(spacing: 18) {
                    if let onMinimize {
                        Button(action: onMinimize) {
                            Image(systemName: "chevron.down")
                                .foregroundColor(.white)
                        }
                    }
                    Spacer()
                    if AVPictureInPictureController.isPictureInPictureSupported() {
                        Button {
                            if let playerLayer {
                                session.startPiP(playerLayer: playerLayer)
                            }
                        } label: {
                            Image(systemName: "pip.enter")
                                .foregroundColor(.white)
                        }
                    }
                    settingsMenu
                }
                .font(.title3)
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()

                if let chapter = controller.currentChapter {
                    HStack {
                        Text(chapter.title)
                            .font(.caption.bold())
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                }
                HStack(spacing: 8) {
                    // 公式方式: 現在位置 / 全体 を左にまとめて表示
                    Text(Format.timeLabel(isScrubbing ? scrubValue : controller.currentTime)
                         + " / " + Format.timeLabel(controller.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
                    SeekBarView(scrubValue: $scrubValue,
                                isScrubbing: $isScrubbing,
                                currentTime: controller.currentTime,
                                duration: controller.duration,
                                bufferedFraction: controller.bufferedFraction,
                                chapters: controller.chapters) { target in
                        controller.seek(to: target)
                        scheduleControlsHide()
                    }
                    Button {
                        showFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .foregroundColor(.white)
                            .font(.footnote)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }
        }
    }

    // Menu は再生位置の定期更新で再描画され点滅するため、
    // 公式同様ボトムシートで設定を開く
    private var settingsMenu: some View {
        Button {
            showSettings = true
        } label: {
            Image(systemName: "gearshape")
                .foregroundColor(.white)
        }
    }

    private func speedLabel(_ speed: Float) -> String {
        speed == 1.0 ? "標準" : String(format: "%g倍", speed)
    }
}

/// 横向き全画面プレーヤー
struct FullscreenPlayerView: View {
    @ObservedObject var controller: PlayerController
    @Environment(\.dismiss) private var dismiss
    @State private var showControls = false
    @State private var controlsHideTask: Task<Void, Never>? = nil
    /// 下プル解除の進行度 0〜1（指追従）
    @State private var dismissPull: CGFloat = 0
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var seekIndicator: String? = nil
    @State private var seekIndicatorRight = true
    @State private var isBoosting = false
    @State private var zoomed = false
    @State private var showSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerLayerView(player: controller.player, zoomed: zoomed)
                .ignoresSafeArea()

            PlayerGestureLayer(
                controller: controller,
                isScrubbing: isScrubbing,
                zoomed: $zoomed,
                seekIndicator: $seekIndicator,
                seekIndicatorRight: $seekIndicatorRight,
                isBoosting: $isBoosting,
                onToggleControls: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                    scheduleControlsHide()
                },
                onVerticalDragChanged: { height in
                    dismissPull = min(max(height, 0) / 260, 1)
                },
                onVerticalDragEnded: { height, predicted in
                    if height > 90 || predicted > 320 {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.38,
                                              dampingFraction: 0.86)) {
                            dismissPull = 0
                        }
                    }
                }
            )
            .ignoresSafeArea()

            if isBoosting {
                VStack {
                    BoostPillView()
                    Spacer()
                }
                .padding(.top, 16)
                .allowsHitTesting(false)
            }

            if let seekIndicator {
                SeekRippleView(text: seekIndicator,
                               rightSide: seekIndicatorRight)
            }

            if isScrubbing {
                VStack {
                    Spacer()
                    Text(Format.timeLabel(scrubValue)
                         + " / " + Format.timeLabel(controller.duration))
                        .font(.headline.monospacedDigit().bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.6))
                        .cornerRadius(10)
                        .padding(.bottom, 64)
                }
                .allowsHitTesting(false)
            }

            if controller.isLoading {
                ProgressView().tint(.white).scaleEffect(1.4)
            }

            if let caption = controller.currentCaption {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(.headline.bold())
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.75))
                        .cornerRadius(4)
                        .padding(.horizontal, 32)
                        .padding(.bottom, showControls ? 56 : 16)
                }
                .allowsHitTesting(false)
            }

            if showControls {
                ZStack {
                    Color.black.opacity(0.3)
                        .allowsHitTesting(false)
                    Button {
                        controller.togglePlayPause()
                        scheduleControlsHide()
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 56))
                            .foregroundColor(.white)
                            .frame(width: 88, height: 88)
                            .contentShape(Rectangle())
                    }
                    VStack {
                        HStack {
                            Button { dismiss() } label: {
                                Image(systemName: "chevron.down")
                                    .foregroundColor(.white)
                                    .font(.title3)
                            }
                            Spacer()
                            Button { showSettings = true } label: {
                                Image(systemName: "gearshape")
                                    .foregroundColor(.white)
                                    .font(.title3)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        Spacer()
                        HStack(spacing: 8) {
                            Text(Format.timeLabel(isScrubbing ? scrubValue : controller.currentTime)
                                 + " / " + Format.timeLabel(controller.duration))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white)
                            SeekBarView(scrubValue: $scrubValue,
                                        isScrubbing: $isScrubbing,
                                        currentTime: controller.currentTime,
                                        duration: controller.duration,
                                        bufferedFraction: controller.bufferedFraction,
                                        chapters: controller.chapters) { target in
                                controller.seek(to: target)
                                scheduleControlsHide()
                            }
                            Button { dismiss() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .foregroundColor(.white)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showControls)
        // 下プルで指に追従して縮小・下降（離すと解除、戻すとキャンセル）
        .scaleEffect(CGFloat(1.0 - dismissPull * 0.18))
        .offset(y: dismissPull * 220)
        .opacity(1.0 - dismissPull * 0.25)
        .sheet(isPresented: $showSettings) {
            PlayerSettingsSheet(controller: controller)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onAppear { requestOrientation(.landscape) }
        .onDisappear { requestOrientation(.portrait) }
        .statusBarHidden(true)
    }

    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard showControls else { return }
        controlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, controller.isPlaying,
                  !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                showControls = false
            }
        }
    }

    private func requestOrientation(_ orientations: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive })
            as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
    }
}

/// ミニプレーヤー⇔動画ページで映像部分だけを連続させる matched geometry。
/// タイトル等の下部コンテンツはスケールさせず、ページ側のフェードで処理する。
struct PlayerMatchedGeometry: ViewModifier {
    var namespace: Namespace.ID?
    /// 両方が階層に残るため、表示中の側だけを source にする
    /// （両方 source だと遷移が跳ぶ）
    var isSource: Bool = true

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(id: "ytlite-player",
                                          in: namespace,
                                          isSource: isSource)
        } else {
            content
        }
    }
}

/// フローティングミニプレーヤー（公式現行方式：左上再生/一時停止、右上閉じる、下端赤プログレス）
struct MiniPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var controller: PlayerController
    var namespace: Namespace.ID? = nil
    /// スナップ済み位置（右下基準のオフセット）。四隅に吸着する
    @State private var baseOffset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero

    init(session: PlaybackSession, namespace: Namespace.ID? = nil) {
        _controller = ObservedObject(wrappedValue: session.player)
        self.namespace = namespace
    }

    var body: some View {
        if let video = session.currentVideo {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    PlayerLayerView(player: controller.player) { layer in
                        session.registerPiPLayer(layer)
                    }
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .background(Color.black)

                    HStack {
                        Button { controller.togglePlayPause() } label: {
                            Image(systemName: controller.isPlaying
                                  ? "pause.fill" : "play.fill")
                                .font(.footnote)
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                        Spacer()
                        Button { session.close() } label: {
                            Image(systemName: "xmark")
                                .font(.footnote.bold())
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                    }
                    .padding(6)

                    if controller.isLoading {
                        ProgressView().tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { session.open(video) }
                .modifier(PlayerMatchedGeometry(namespace: namespace,
                                              isSource: session.showsMiniPlayer))

                // 赤プログレスライン
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color(white: 0.35))
                        Rectangle().fill(YTColor.red)
                            .frame(width: geo.size.width * progress)
                    }
                }
                .frame(height: 2.5)

            }
            .frame(width: 240)
            .cornerRadius(12)
            .shadow(color: .black.opacity(0.6), radius: 12, y: 4)
            .clipped()
            .offset(CGSize(width: baseOffset.width + dragOffset.width,
                           height: baseOffset.height + dragOffset.height))
            // 指追従: 上へドラッグで拡大（動画ページへ）、下/横で薄れて閉じる予告
            .scaleEffect(miniDragScale, anchor: .bottomTrailing)
            .opacity(miniDragOpacity)
            // ドラッグで移動（四隅スナップ）/ 勢いよく払うと閉じる /
            // 上へフリックで拡大（公式方式）
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        dragOffset = value.translation
                    }
                    .onEnded { value in
                        let predicted = value.predictedEndTranslation
                        let flickDown = predicted.height > 260
                            && value.translation.height > 60
                        let flickSide = abs(predicted.width) > 320
                            && abs(value.translation.width) > 90
                        let flickUp = predicted.height < -260
                            && value.translation.height < -50
                            && abs(value.translation.width) < 80
                        if flickDown || flickSide {
                            session.close()
                            dragOffset = .zero
                            return
                        }
                        if flickUp {
                            dragOffset = .zero
                            session.open(video)
                            return
                        }
                        // 四隅スナップ（右下が原点）
                        let screen = UIScreen.main.bounds
                        let miniWidth: CGFloat = 240
                        let miniHeight: CGFloat = 240 * 9 / 16 + 2.5
                        let leftX = -(screen.width - miniWidth - 20)
                        let topY = -(screen.height - miniHeight - 58 - 70)
                        let targetX = baseOffset.width + value.translation.width
                        let targetY = baseOffset.height + value.translation.height
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                            baseOffset = CGSize(
                                width: targetX < leftX / 2 ? leftX : 0,
                                height: targetY < topY / 2 ? topY : 0)
                            dragOffset = .zero
                        }
                    }
            )
        }
    }

    private var progress: CGFloat {
        guard controller.duration > 0 else { return 0 }
        return min(max(CGFloat(controller.currentTime / controller.duration), 0), 1)
    }

    private var miniDragScale: CGFloat {
        let up = min(max(-dragOffset.height, 0) / 260, 1)
        return 1 + up * 0.55
    }

    private var miniDragOpacity: Double {
        let down = min(max(dragOffset.height, 0) / 240, 1)
        let side = min(max(abs(dragOffset.width) - 40, 0) / 240, 1)
        return 1 - max(down, side) * 0.6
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
    var userAgent = "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"

    /// 進行中リクエスト。プレイリストだけ書き換えのため全体を溜め、
    /// セグメント/プログレッシブは受け取りながら渡す（メモリピークと開始遅延を削減）。
    private struct Pending {
        let loadingRequest: AVAssetResourceLoadingRequest
        let url: URL
        var playlistData: Data? // nil=逐次方式 / 非nil=プレイリスト蓄積中
    }
    private var pending: [Int: Pending] = [:]
    private lazy var session: URLSession = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.underlyingQueue = Self.queue
        return URLSession(configuration: .default, delegate: self,
                          delegateQueue: queue)
    }()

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
              let url = Self.original(requestURL) else { return false }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let dataRequest = loadingRequest.dataRequest {
            let start = dataRequest.requestedOffset
            if dataRequest.requestsAllDataToEndOfResource {
                request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
            } else {
                let end = start + Int64(dataRequest.requestedLength) - 1
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            }
        }
        let task = session.dataTask(with: request)
        pending[task.taskIdentifier] = Pending(loadingRequest: loadingRequest,
                                               url: url, playlistData: nil)
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        for (id, entry) in pending where entry.loadingRequest === loadingRequest {
            pending[id] = nil
            session.getAllTasks { tasks in
                tasks.first { $0.taskIdentifier == id }?.cancel()
            }
        }
    }

    // MARK: URLSessionDataDelegate（逐次方式）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard var entry = pending[dataTask.taskIdentifier],
              let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        onStatus?("HTTP \(http.statusCode) \(entry.url.host ?? "")")
        if http.statusCode >= 400 {
            pending[dataTask.taskIdentifier] = nil
            entry.loadingRequest.finishLoading(
                with: NSError(domain: "YTLiteStream", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
            completionHandler(.cancel)
            return
        }
        let isPlaylist = entry.url.path.contains("manifest")
            || (http.mimeType?.contains("mpegurl") ?? false)
        if isPlaylist { entry.playlistData = Data() }
        pending[dataTask.taskIdentifier] = entry
        if let info = entry.loadingRequest.contentInformationRequest {
            if let mime = http.mimeType,
               let uti = UTType(mimeType: mime)?.identifier {
                info.contentType = uti
            }
            info.isByteRangeAccessSupported = true
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let total = range.split(separator: "/").last,
               let length = Int64(total) {
                info.contentLength = length
            } else if http.expectedContentLength > 0, !isPlaylist {
                info.contentLength = http.expectedContentLength
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard var entry = pending[dataTask.taskIdentifier] else { return }
        if entry.playlistData != nil {
            entry.playlistData?.append(data)
            pending[dataTask.taskIdentifier] = entry
        } else {
            entry.loadingRequest.dataRequest?.respond(with: data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let entry = pending.removeValue(forKey: task.taskIdentifier) else { return }
        if let error {
            onStatus?("通信エラー \(error.localizedDescription)")
            entry.loadingRequest.finishLoading(with: error)
            return
        }
        if let playlist = entry.playlistData {
            // HLS プレイリスト内の URL もプロキシ経由に書き換える
            var payload = playlist
            if let text = String(data: playlist, encoding: .utf8) {
                let rewritten = text
                    .replacingOccurrences(of: "https://manifest.googlevideo.com",
                                          with: "\(Self.scheme)://manifest.googlevideo.com")
                    .replacingOccurrences(of: "https://rr", with: "\(Self.scheme)://rr")
                if let rewrittenData = rewritten.data(using: .utf8) {
                    payload = rewrittenData
                }
            }
            entry.loadingRequest.contentInformationRequest?.contentLength = Int64(payload.count)
            entry.loadingRequest.dataRequest?.respond(with: payload)
        }
        entry.loadingRequest.finishLoading()
    }
}

/// プレーヤー設定シート（公式のボトムシート方式）
struct PlayerSettingsSheet: View {
    @ObservedObject var controller: PlayerController
    var danmakuEnabled: Binding<Bool>? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .main

    private enum Page { case main, quality, speed, captions, chapters }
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
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var title: String {
        switch page {
        case .main: return "設定"
        case .quality: return "画質"
        case .speed: return "再生速度"
        case .captions: return "字幕"
        case .chapters: return "チャプター"
        }
    }

    // 公式方式: アイコン＋項目名＋現在値＋› のリスト
    private var mainList: some View {
        List {
            menuRow(icon: "slider.horizontal.3", label: "画質",
                    value: qualityValue) { page = .quality }
            menuRow(icon: "gauge.with.dots.needle.50percent", label: "再生速度",
                    value: speedLabel(controller.rate)) { page = .speed }
            if !controller.captionTracks.isEmpty {
                menuRow(icon: "captions.bubble", label: "字幕",
                        value: captionValue) { page = .captions }
            }
            if !controller.chapters.isEmpty {
                menuRow(icon: "list.bullet", label: "チャプター",
                        value: "") { page = .chapters }
            }
            if let danmakuEnabled {
                Toggle(isOn: danmakuEnabled) {
                    Label {
                        Text("弾幕コメント")
                    } icon: {
                        Image(systemName: "text.bubble")
                            .foregroundColor(.primary)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private var qualityValue: String {
        if let height = controller.selectedQualityHeight {
            return controller.qualities.first { $0.height == height }?.label
                ?? "\(height)p"
        }
        return "自動"
    }

    private var captionValue: String {
        controller.captionTracks.first { $0.id == controller.selectedCaptionID }?.label
            ?? "オフ"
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

    private var qualityList: some View {
        List {
            row(label: "自動", selected: controller.selectedQualityHeight == nil) {
                controller.setQuality(height: nil)
                dismiss()
            }
            ForEach(controller.qualities) { quality in
                row(label: quality.label,
                    selected: controller.selectedQualityHeight == quality.height) {
                    controller.setQuality(height: quality.height)
                    dismiss()
                }
            }
        }
        .listStyle(.plain)
    }

    private var speedList: some View {
        List {
            ForEach(speeds, id: \.self) { speed in
                row(label: speedLabel(speed),
                    selected: controller.rate == speed) {
                    controller.setRate(speed)
                    dismiss()
                }
            }
        }
        .listStyle(.plain)
    }

    private var captionList: some View {
        List {
            row(label: "オフ", selected: controller.selectedCaptionID == nil) {
                controller.selectCaption(nil)
                dismiss()
            }
            ForEach(controller.captionTracks) { track in
                row(label: track.label,
                    selected: controller.selectedCaptionID == track.id) {
                    controller.selectCaption(track)
                    dismiss()
                }
            }
        }
        .listStyle(.plain)
    }

    private var chapterList: some View {
        List {
            ForEach(controller.chapters) { chapter in
                Button {
                    controller.seek(to: chapter.start)
                    dismiss()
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

    private func row(label: String, selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundColor(.primary)
                Spacer()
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
        speed == 1.0 ? "標準" : String(format: "%g倍", speed)
    }
}
