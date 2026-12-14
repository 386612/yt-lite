import SwiftUI
import AVFoundation
import AVKit
import UIKit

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
        Task {
            do {
                let url = try await InnerTube.resolveStreamURL(videoID: videoID)
                guard currentVideoID == videoID else { return }
                let item = AVPlayerItem(url: url)
                player.replaceCurrentItem(with: item)
                if autoplay { play() }
                isLoading = false
            } catch {
                guard currentVideoID == videoID else { return }
                isLoading = false
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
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
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        }
        .onTapGesture(count: 2) { location in
            // ダブルタップで10秒送り/戻し（公式方式）
            let width = UIScreen.main.bounds.width
            controller.seekBy(location.x < width / 2 ? -10 : 10)
        }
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
        }
    }

    private var progress: CGFloat {
        guard controller.duration > 0 else { return 0 }
        return min(max(CGFloat(controller.currentTime / controller.duration), 0), 1)
    }
}
