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
    @Published var errorMessage: String?
    @Published var rate: Float = 1.0

    let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var candidates: [InnerTube.StreamCandidate] = []
    private var attempts: [(candidate: InnerTube.StreamCandidate, proxied: Bool)] = []
    private var streamLoader: StreamProxyLoader?
    private var lastLoaderStatus: String = ""
    private var candidateIndex = 0
    private var loadGeneration = 0
    private(set) var currentVideoID: String?
    /// 終端で頭に戻して再生し直す（ショート用）
    var loopEnabled = false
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
                }
                self.isPlaying = self.player.rate > 0
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self, self.loopEnabled,
                      let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.player.seek(to: .zero)
                self.player.play()
                self.applyRate()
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
        candidates = []
        candidateIndex = 0
        loadGeneration += 1
        let generation = loadGeneration
        Task {
            do {
                let urls = try await InnerTube.resolveStreamURLs(videoID: videoID)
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

    func play() {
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
final class PlaybackSession: ObservableObject {
    let player = PlayerController()
    /// 現在再生中（ミニプレーヤー含む）の動画
    @Published var currentVideo: VideoItem?
    /// 全面表示中の動画ページ（nil ならミニプレーヤー表示）
    @Published var presentedVideo: VideoItem?

    private var pipController: AVPictureInPictureController?

    func open(_ video: VideoItem) {
        if currentVideo?.id != video.id {
            currentVideo = video
            player.load(videoID: video.id)
        } else if player.currentVideoID == nil {
            player.load(videoID: video.id)
        }
        presentedVideo = video
    }

    /// 動画ページを閉じてミニプレーヤーへ
    func minimize() {
        presentedVideo = nil
    }

    /// ミニプレーヤーを閉じて再生終了
    func close() {
        presentedVideo = nil
        currentVideo = nil
        player.stop()
    }

    var showsMiniPlayer: Bool {
        currentVideo != nil && presentedVideo == nil
    }

    // MARK: PiP

    func startPiP(playerLayer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController == nil {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
        }
        pipController?.startPictureInPicture()
    }
}

/// AVPlayerLayer を載せるだけのビュー。レイヤーを外に渡せる（PiP用）。
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var onLayerReady: ((AVPlayerLayer) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        onLayerReady?(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// 16:9 プレーヤー＋コントロール（公式寄せ：中央再生、右上設定、下部シーク＋全画面）
struct PlayerView: View {
    @ObservedObject var controller: PlayerController
    var onMinimize: (() -> Void)? = nil
    var danmakuEnabled: Binding<Bool>? = nil
    var danmakuOverlay: AnyView? = nil

    @State private var showControls = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showFullscreen = false
    @State private var seekIndicator: String? = nil
    @State private var isBoosting = false
    @State private var boostTask: Task<Void, Never>? = nil
    @State private var playerLayer: AVPlayerLayer?
    @EnvironmentObject private var session: PlaybackSession

    private let speeds: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: controller.player) { layer in
                playerLayer = layer
            }

            if let danmakuOverlay {
                danmakuOverlay
                    .allowsHitTesting(false)
            }

            if controller.isLoading {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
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

            if showControls && controller.errorMessage == nil {
                controlsOverlay
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .contentShape(Rectangle())
        .overlay(alignment: .top) {
            if isBoosting {
                Text("2倍速")
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(12)
                    .padding(.top, 8)
            }
        }
        .overlay {
            if let seekIndicator {
                Text(seekIndicator)
                    .font(.headline.bold())
                    .foregroundColor(.white)
                    .padding(14)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Circle())
            }
        }
        // ダブルタップ ±10秒 / シングルタップでコントロール表示切替（公式方式）
        .gesture(
            SpatialTapGesture(count: 2)
                .onEnded { value in
                    let width = UIScreen.main.bounds.width
                    let delta: Double = value.location.x < width / 2 ? -10 : 10
                    controller.seekBy(delta)
                    seekIndicator = delta < 0 ? "-10秒" : "+10秒"
                    Task {
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        seekIndicator = nil
                    }
                }
                .exclusively(before: SpatialTapGesture(count: 1).onEnded { _ in
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                })
        )
        // 長押しで2倍速（離すと戻る、公式方式）
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard boostTask == nil, !isBoosting else { return }
                    boostTask = Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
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
        // 下スワイプでミニプレーヤーへ（公式方式）
        .simultaneousGesture(
            DragGesture(minimumDistance: 40)
                .onEnded { value in
                    if value.translation.height > 70,
                       abs(value.translation.height) > abs(value.translation.width) * 1.5 {
                        onMinimize?()
                    }
                }
        )
        .fullScreenCover(isPresented: $showFullscreen) {
            FullscreenPlayerView(controller: controller)
        }
    }

    private var controlsOverlay: some View {
        ZStack {
            Color.black.opacity(0.3)

            // 中央: 戻し / 再生・一時停止 / 送り
            HStack(spacing: 48) {
                Button { controller.seekBy(-10) } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 30))
                        .foregroundColor(.white)
                }
                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.white)
                        .frame(width: 72, height: 72)
                }
                Button { controller.seekBy(10) } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 30))
                        .foregroundColor(.white)
                }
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

                HStack(spacing: 8) {
                    Text(Format.timeLabel(isScrubbing ? scrubValue : controller.currentTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
                    Slider(
                        value: Binding(
                            get: {
                                let raw = isScrubbing ? scrubValue : controller.currentTime
                                return min(max(raw, 0), max(controller.duration, 1))
                            },
                            set: { scrubValue = $0 }
                        ),
                        in: 0...max(controller.duration, 1),
                        onEditingChanged: { editing in
                            isScrubbing = editing
                            if !editing {
                                controller.seek(to: scrubValue)
                            }
                        }
                    )
                    .tint(YTColor.red)
                    Text(Format.timeLabel(controller.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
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

    private var settingsMenu: some View {
        Menu {
            Menu {
                ForEach(speeds, id: \.self) { speed in
                    Button {
                        controller.setRate(speed)
                    } label: {
                        if controller.rate == speed {
                            Label(speedLabel(speed), systemImage: "checkmark")
                        } else {
                            Text(speedLabel(speed))
                        }
                    }
                }
            } label: {
                Label("再生速度（\(speedLabel(controller.rate))）",
                      systemImage: "gauge.with.dots.needle.50percent")
            }
            Label("画質: 自動（HLS）", systemImage: "slider.horizontal.3")
            if let danmakuEnabled {
                Toggle(isOn: danmakuEnabled) {
                    Label("弾幕コメント", systemImage: "text.bubble")
                }
            }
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
    @State private var showControls = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerLayerView(player: controller.player)
                .ignoresSafeArea()

            if controller.isLoading {
                ProgressView().tint(.white).scaleEffect(1.4)
            }

            if showControls {
                ZStack {
                    Color.black.opacity(0.3)
                    HStack(spacing: 64) {
                        Button { controller.seekBy(-10) } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 34))
                                .foregroundColor(.white)
                        }
                        Button { controller.togglePlayPause() } label: {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 52))
                                .foregroundColor(.white)
                                .frame(width: 84, height: 84)
                        }
                        Button { controller.seekBy(10) } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 34))
                                .foregroundColor(.white)
                        }
                    }
                    VStack {
                        HStack {
                            Button { dismiss() } label: {
                                Image(systemName: "chevron.down")
                                    .foregroundColor(.white)
                                    .font(.title3)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        Spacer()
                        HStack(spacing: 8) {
                            Text(Format.timeLabel(isScrubbing ? scrubValue : controller.currentTime))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white)
                            Slider(
                                value: Binding(
                                    get: {
                                        let raw = isScrubbing ? scrubValue : controller.currentTime
                                        return min(max(raw, 0), max(controller.duration, 1))
                                    },
                                    set: { scrubValue = $0 }
                                ),
                                in: 0...max(controller.duration, 1),
                                onEditingChanged: { editing in
                                    isScrubbing = editing
                                    if !editing { controller.seek(to: scrubValue) }
                                }
                            )
                            .tint(YTColor.red)
                            Text(Format.timeLabel(controller.duration))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white)
                            Button { dismiss() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .foregroundColor(.white)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        }
        .onAppear { requestOrientation(.landscape) }
        .onDisappear { requestOrientation(.portrait) }
        .statusBarHidden(true)
    }

    private func requestOrientation(_ orientations: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive })
            as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
    }
}

/// フローティングミニプレーヤー（公式現行方式：左上再生/一時停止、右上閉じる、下端赤プログレス）
struct MiniPlayerView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var controller: PlayerController
    @State private var dragOffset: CGSize = .zero

    init(session: PlaybackSession) {
        _controller = ObservedObject(wrappedValue: session.player)
    }

    var body: some View {
        if let video = session.currentVideo {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    PlayerLayerView(player: controller.player)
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

                // 赤プログレスライン
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color(white: 0.35))
                        Rectangle().fill(YTColor.red)
                            .frame(width: geo.size.width * progress)
                    }
                }
                .frame(height: 2.5)

                VStack(alignment: .leading, spacing: 1) {
                    Text(video.title)
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if !video.channelTitle.isEmpty {
                        Text(video.channelTitle)
                            .font(.caption2)
                            .foregroundColor(YTColor.secondaryText)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YTColor.surfaceDim)
                .contentShape(Rectangle())
                .onTapGesture { session.open(video) }
            }
            .frame(width: 240)
            .cornerRadius(12)
            .shadow(color: .black.opacity(0.6), radius: 12, y: 4)
            .clipped()
            .offset(dragOffset)
            .opacity(1.0 - min(max(dragOffset.height, 0) / 220.0, 0.7))
            // スワイプで閉じる（下方向 or 横方向、公式方式）
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        dragOffset = CGSize(
                            width: value.translation.width,
                            height: max(value.translation.height, 0))
                    }
                    .onEnded { value in
                        if value.translation.height > 60
                            || abs(value.translation.width) > 90 {
                            session.close()
                        }
                        withAnimation(.easeOut(duration: 0.2)) {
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
}


/// googlevideo のメディア取得を URLSession 経由に差し替えるローダー。
/// AVPlayer の直fetchは IP/UA の不一致で 403 になることがあるため、
/// API と同じ経路・同じ UA で取得して AVPlayer に渡す。
final class StreamProxyLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let queue = DispatchQueue(label: "ytlite.stream-proxy")
    static let scheme = "ytproxy"
    private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]
    var onStatus: ((String) -> Void)?
    var userAgent = "com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)"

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
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                self?.tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))
                if let error {
                    self?.onStatus?("通信エラー \(error.localizedDescription)")
                    loadingRequest.finishLoading(with: error)
                    return
                }
                guard let data, let http = response as? HTTPURLResponse else {
                    loadingRequest.finishLoading(with: URLError(.badServerResponse))
                    return
                }
                self?.onStatus?("HTTP \(http.statusCode) \(url.host ?? "")")
                if http.statusCode >= 400 {
                    loadingRequest.finishLoading(
                        with: NSError(domain: "YTLiteStream", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
                    return
                }
                if let info = loadingRequest.contentInformationRequest {
                    if let mime = http.mimeType,
                       let uti = UTType(mimeType: mime)?.identifier {
                        info.contentType = uti
                    }
                    info.isByteRangeAccessSupported = true
                    if let range = http.value(forHTTPHeaderField: "Content-Range"),
                       let total = range.split(separator: "/").last,
                       let length = Int64(total) {
                        info.contentLength = length
                    } else if http.expectedContentLength > 0 {
                        info.contentLength = http.expectedContentLength
                    }
                }
                var payload = data
                // HLS プレイリスト内の URL もプロキシ経由に書き換える
                if url.path.contains("manifest") || (http.mimeType?.contains("mpegurl") ?? false),
                   let text = String(data: data, encoding: .utf8) {
                    let rewritten = text
                        .replacingOccurrences(of: "https://manifest.googlevideo.com",
                                              with: "\(Self.scheme)://manifest.googlevideo.com")
                        .replacingOccurrences(of: "https://rr", with: "\(Self.scheme)://rr")
                    if let rewrittenData = rewritten.data(using: .utf8) {
                        payload = rewrittenData
                        loadingRequest.contentInformationRequest?.contentLength = Int64(payload.count)
                    }
                }
                loadingRequest.dataRequest?.respond(with: payload)
                loadingRequest.finishLoading()
            }
        }
        tasks[ObjectIdentifier(loadingRequest)] = task
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }
}
