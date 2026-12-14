import SwiftUI
import AVFoundation

/// AVPlayer の薄いラッパー。再生URL解決（InnerTube）から再生まで。
@MainActor
final class PlayerController: ObservableObject {
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var errorMessage: String?

    let player = AVPlayer()
    private var timeObserver: Any?
    private var currentVideoID: String?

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
    }

    func load(videoID: String) {
        guard currentVideoID != videoID else { return }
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
                player.play()
                isLoading = false
            } catch {
                guard currentVideoID == videoID else { return }
                isLoading = false
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    func togglePlayPause() {
        if player.rate > 0 {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoID = nil
        isPlaying = false
    }
}

/// AVPlayerLayer を載せるだけのビュー
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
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

/// 16:9 プレーヤー＋最小コントロール（タップで表示切替）
struct PlayerView: View {
    @ObservedObject var controller: PlayerController
    @State private var showControls = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: controller.player)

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
    }

    private var controlsOverlay: some View {
        ZStack {
            Color.black.opacity(0.35)

            Button {
                controller.togglePlayPause()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44))
                    .foregroundColor(.white)
                    .frame(width: 72, height: 72)
            }

            VStack {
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
                    .tint(.red)
                    Text(Format.timeLabel(controller.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }
        }
    }
}
