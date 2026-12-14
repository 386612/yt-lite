import SwiftUI
import UIKit

/// 公式アプリと同じ5タブ構成。動画ページは全面表示し、
/// 閉じるとフローティングミニプレーヤーになる。
struct RootView: View {
    @StateObject private var session = PlaybackSession()
    @State private var selectedTab = 0
    @State private var previousTab = 0
    @State private var showCreateSheet = false
    /// 現在タブ再タップで増える信号（各タブが最上部へスクロール）
    @State private var scrollTopSignals = [0, 0, 0, 0, 0]
    @Environment(\.scenePhase) private var scenePhase

    private var tabSelection: Binding<Int> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if newValue == selectedTab, newValue != 2 {
                    scrollTopSignals[newValue] += 1
                } else {
                    selectedTab = newValue
                }
            }
        )
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            TabView(selection: tabSelection) {
                HomeView(selectedTab: $selectedTab, scrollTopSignal: scrollTopSignals[0])
                    .tabItem { Label("ホーム", systemImage: "house") }
                    .tag(0)

                ShortsView(isActive: selectedTab == 1)
                    .tabItem { Label("ショート", systemImage: "bolt.square") }
                    .tag(1)

                Color.clear
                    .tabItem { Label("", systemImage: "plus.circle") }
                    .tag(2)

                SubscriptionsView(selectedTab: $selectedTab, scrollTopSignal: scrollTopSignals[3])
                    .tabItem { Label("登録チャンネル", systemImage: "rectangle.stack") }
                    .tag(3)

                MyPageView(scrollTopSignal: scrollTopSignals[4])
                    .tabItem { Label("マイページ", systemImage: "person.crop.circle") }
                    .tag(4)
            }
            .tint(YTColor.primaryText)
            // 映像が透けて茶色っぽくなるのを防ぐ（公式は不透明）
            .toolbarBackground(YTColor.background, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)

            // ミニプレーヤーは動画ページ表示中も階層に残す（表示中は
            // 透明＋操作無効）。最小化・拡大は動画ページ側プレーヤー自体が
            // 進行度補間で実位置まで移動し、着地でこちらへ差し替わる。
            // 動画ページ（zIndex 10）より手前に置く：差し替えの
            // クロスフェード中にフェードアウト側へ被って隠れないため
            if session.currentVideo != nil {
                MiniPlayerView(session: session)
                    .padding(.trailing, 10)
                    .padding(.bottom, 58) // タブバーの上
                    // 差し替え直前（miniRevealed）から先に表示して
                    // 動画ページ側プレーヤーに重ねる。差し替えと同時に
                    // 出すと初回フレーム待ちで黒く点滅する。
                    // opacity変化にアニメーションを付けない
                    // （親の.animationが効くとフェードインして
                    // 明滅して見える）
                    .opacity(session.showsMiniPlayer || session.miniRevealed
                             ? 1 : 0)
                    .animation(nil, value: session.showsMiniPlayer)
                    .animation(nil, value: session.miniRevealed)
                    .allowsHitTesting(session.showsMiniPlayer)
                    .transition(.identity)
                    .zIndex(20)
            }

            // 最小化遷移中のタッチ吸収。遷移中に触ると動画ページ側の
            // ドラッグ判定が進行度を0へ戻し、急に動画ページが
            // 再表示されてしまうため、完了までタッチを受け付けない
            if session.isMinimizing {
                Color.clear
                    .contentShape(Rectangle())
                    .zIndex(15)
            }

            // 動画ページは全面オーバーレイ（fullScreenCoverの既定遷移より
            // ミニプレーヤーとの拡大/縮小が自然につながる）
            if let video = session.presentedVideo {
                VideoPageContainer(video: video)
                    .environmentObject(session)
                    // 背景はVideoView側の1枚だけ（ここにも重ねると
                    // フェードしても黒が残り、裏のフィードが透けない）
                    .modifier(OpenFromThumbnail(session: session))
                    .transition(.opacity)
                    .zIndex(10)
            }

        }
        // 全画面は同一階層のオーバーレイ。インターフェース自体が
        // 横向きに回転し、解除時は縦に戻る（公式方式。
        // fullScreenCoverのジャンプは使わない）
        .overlay {
            if session.isFullscreen {
                GeometryReader { geo in
                    fullscreenOverlay(size: geo.size,
                                      safeTop: geo.safeAreaInsets.top)
                }
                .ignoresSafeArea()
            }
        }
        .statusBarHidden(session.isFullscreen)
        // インターフェースが実際に横向きかを実寸でセッションへ伝える
        // （ジェスチャー座標変換と全画面解除の完了判定に使う）
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        session.interfaceIsLandscape =
                            geo.size.width > geo.size.height
                    }
                    .onChange(of: geo.size) { _, size in
                        let landscape = size.width > size.height
                        if session.interfaceIsLandscape != landscape {
                            session.interfaceIsLandscape = landscape
                        }
                    }
            }
        }
        .background(YTColor.background)
        .environmentObject(session)
        .animation(.spring(response: 0.45, dampingFraction: 0.86),
                   value: session.presentedVideo?.id)
        .onChange(of: selectedTab) { _, tab in
            if tab == 2 {
                // ＋はタブ遷移ではなく作成シート（公式方式）
                selectedTab = previousTab
                showCreateSheet = true
            } else {
                previousTab = tab
            }
        }
        .onAppear {
            // 端末の物理的な向きの変化を受け取る（手動全画面中に
            // 横→縦と回した時の自動解除と、手動解除の抑止解除に使う）
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIDevice.orientationDidChangeNotification)) { _ in
            session.handleDeviceOrientation()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            if !Settings.backgroundPlayback {
                // バックグラウンド再生OFFなら一時停止
                session.player.pause()
            } else if Settings.autoPiP {
                // ホームに戻ったら再生中動画をPiPへ（公式方式）
                session.startPiPIfPlaying()
            }
            // バックグラウンド再生ON・自動PiP OFFなら音声だけ継続
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSheetView()
                .presentationDetents([.height(280)])
                .presentationDragIndicator(.visible)
        }
    }
}

extension RootView {
    /// 全画面プレーヤー。インターフェース自体が横向きに回転する。
    /// 実寸が横向きの間は回転なしで画面いっぱいに表示する。
    /// 実寸が縦の間（回転アニメーション中・回転が効かない環境）は
    /// 従来の手動回転・拡大補間で繋ぐ：
    /// progress 0: インラインのプレーヤー枠に重なる位置・倍率・回転0
    /// progress 1: 90度回転して画面いっぱいの横全画面
    @ViewBuilder
    func fullscreenOverlay(size: CGSize, safeTop: CGFloat) -> some View {
        let screenW = size.width
        let screenH = size.height
        let portrait = screenH >= screenW
        let progress = session.fullscreenProgress
        // 横向きコンテナの寸法（縦画面では縦横を入れ替えた大きさで置き、回して使う）
        let containerW = portrait ? screenH : screenW
        let containerH = portrait ? screenW : screenH
        // インライン枠に合わせる開始倍率。コンテナ高さ×倍率＝インライン映像高さ
        // にすると、映像自体の大きさが開始時点でインラインと一致する
        // （上プル分だけ大きく・上から始める）。
        // 横向き実寸の間は進捗に応じた拡大だけにする
        // （回転が先に終わっても跳ばずに広がり切る）
        let pull = session.fullscreenStartPull
        let inlineHeight = screenW * 9.0 / 16.0
        let startScale = portrait
            ? (inlineHeight / containerH) * (1 + pull * 0.12)
            : 0.55
        let scale = startScale + (1 - startScale) * progress
        // インライン枠の上端はウィンドウのセーフエリア基準
        // （PlayerViewの最小化オフセットと同じ定義に揃える）。
        // GeometryReader側の値はignoresSafeAreaやステータスバー非表示で
        // 小さくなることがあり、その分だけ着地が上にずれていた
        let windowSafeTop = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.top ?? safeTop
        let inlineTop = max(safeTop, windowSafeTop)
        let inlineCenterY = inlineTop + inlineHeight / 2 - pull * 60
        let centerY = portrait
            ? inlineCenterY + (screenH / 2 - inlineCenterY) * progress
            : screenH / 2
        let rotation = portrait
            ? session.fullscreenRotationSign * 90.0 * Double(progress)
            : 0
        // 上下プル中は回転させず垂直にだけずらす（公式方式）。
        // offsetは回転前に掛けるので、横向き座標の下方向へ動く
        let dragOffset = session.fullscreenDragOffset
        let dragAmount = min(abs(dragOffset) / 500, 1)
        let dragScale = 1 - dragAmount * 0.08

        ZStack {
            // 背景は進行に応じて黒へ（インライン側はこの下に隠れる）。
            // プル中は少し透けて裏の動画ページが見える
            Color.black
                .opacity(Double(min(progress * 1.6, 1))
                         * (1 - Double(dragAmount) * 0.55))
            FullscreenPlayerView(controller: session.player,
                                 interfaceLandscape: !portrait)
                .environmentObject(session)
                .frame(width: containerW, height: containerH)
                .offset(y: dragOffset)
                .rotationEffect(.degrees(rotation))
                .scaleEffect(scale * dragScale)
                .position(x: screenW / 2, y: centerY)
        }
        .frame(width: screenW, height: screenH)
    }
}

/// 動画ページのコンテナ（チャンネル等への遷移は自前スタック）。
/// NavigationStackで包むと、push遷移で下が透けないようSwiftUIが
/// 各画面のホスティングビューに不透明背景を敷くため、下ドラッグで
/// ページ背景を透明化しても黒が残り、裏のフィードが透けなかった。
/// 自前スタックなら動画ページの下にフィードがそのまま存在し続ける。
struct VideoPageContainer: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    @State private var path: [Route] = []

    var body: some View {
        ZStack {
            VideoView(video: video, path: $path)
                .id(video.id)

            ForEach(Array(path.enumerated()), id: \.offset) { index, route in
                RoutePage(route: route, path: $path)
                    .zIndex(Double(index + 1))
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: path.count)
        // チャンネル等のページ上で動画を選んだら、スタックを閉じて
        // 動画ページを見せる。閉じないと open() で下の動画が差し替わるだけで
        // チャンネルページが覆い続け、タップが無反応に見える
        .onChange(of: session.openCounter) { _, _ in
            if !path.isEmpty { path = [] }
        }
    }
}

/// 自前スタックで開くページ（戻るボタン＋タイトルバー付き、不透明背景）
struct RoutePage: View {
    let route: Route
    @Binding var path: [Route]

    private var title: String {
        switch route {
        case .channel: return ""
        case .notifications: return "通知"
        case .playlist(_, let title): return title
        case .history: return "履歴"
        case .downloads: return "オフライン"
        case .subscribedChannels: return "登録チャンネル"
        }
    }

    private var isChannel: Bool {
        if case .channel = route { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isChannel {
                HStack(spacing: 12) {
                    backButton
                    Text(title)
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 48)
                .background(YTColor.background)
            }
            RouteDestination(route: route, path: $path)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(YTColor.background)
        .overlay(alignment: .topLeading) {
            // チャンネルページは公式同様バナー上に丸い戻るボタン
            if isChannel {
                backButton
                    .padding(12)
                    .background(Circle().fill(Color.black.opacity(0.55)))
                    .padding(.leading, 8)
                    .padding(.top, 8)
            }
        }
    }

    private var backButton: some View {
        Button {
            if !path.isEmpty { path.removeLast() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.body.bold())
                .foregroundColor(isChannel ? .white : YTColor.primaryText)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
    }
}

/// Route の遷移先を共通化
struct RouteDestination: View {
    let route: Route
    @Binding var path: [Route]

    var body: some View {
        switch route {
        case .channel(let channelID):
            ChannelView(channelID: channelID, path: $path)
        case .notifications:
            NotificationsView(path: $path)
        case .playlist(let id, let title):
            PlaylistView(playlistID: id, title: title, path: $path)
        case .history:
            HistoryView(path: $path)
        case .downloads:
            DownloadsView()
        case .subscribedChannels:
            SubscribedChannelsView(path: $path)
        }
    }
}

/// カードのサムネイル位置・大きさから動画ページへ拡大する遷移（公式方式）。
/// ページ上端のプレーヤーがサムネイルに重なる姿から始め、
/// 下部コンテンツはVideoView側でフェードインする。
struct OpenFromThumbnail: ViewModifier {
    @ObservedObject var session: PlaybackSession

    func body(content: Content) -> some View {
        if let frame = session.openSourceFrame, session.openProgress < 1 {
            let screen = UIScreen.main.bounds
            let progress = session.openProgress
            // サムネイル幅＝ページ幅×倍率になる倍率から1へ
            let startScale = frame.width / screen.width
            let scale = startScale + (1 - startScale) * progress
            // 縮小したページ上端がサムネイル上端に来るオフセットから0へ
            let startOffsetX = frame.midX - screen.width / 2
            let startOffsetY = frame.minY - (screen.height - screen.height * startScale) / 2
            content
                // 拡大中はサムネイル画像をプレーヤー位置に重ね、
                // 進行に応じて映像へ溶け込ませる（公式のモーフィング）
                .overlay(alignment: .top) {
                    CachedImage(url: session.currentVideo?.thumbnailURL)
                        .frame(width: screen.width,
                               height: screen.width * 9.0 / 16.0)
                        .clipped()
                        .opacity(Double(1.0 - progress))
                        .allowsHitTesting(false)
                }
                .scaleEffect(scale)
                .offset(x: startOffsetX * (1 - progress),
                        y: startOffsetY * (1 - progress))
        } else {
            content
        }
    }
}
