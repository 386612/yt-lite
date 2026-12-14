import SwiftUI

/// 公式アプリと同じ5タブ構成。動画ページは全面表示し、
/// 閉じるとフローティングミニプレーヤーになる。
struct RootView: View {
    @StateObject private var session = PlaybackSession()
    @State private var selectedTab = 0
    @State private var previousTab = 0
    @State private var showCreateSheet = false
    /// 現在タブ再タップで増える信号（各タブが最上部へスクロール）
    @State private var scrollTopSignals = [0, 0, 0, 0, 0]
    @Namespace private var playerNamespace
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

            // ミニプレーヤーは動画ページ表示中も階層に残す（matched geometry の
            // 起点として映像だけが連続拡大/縮小する。表示中は透明＋操作無効）
            if session.currentVideo != nil {
                MiniPlayerView(session: session, namespace: playerNamespace)
                    .padding(.trailing, 10)
                    .padding(.bottom, 58) // タブバーの上
                    .opacity(session.showsMiniPlayer ? 1 : 0)
                    .allowsHitTesting(session.showsMiniPlayer)
                    .transition(.identity)
            }

            // 動画ページは全面オーバーレイ（fullScreenCoverの既定遷移より
            // ミニプレーヤーとの拡大/縮小が自然につながる）
            if let video = session.presentedVideo {
                VideoPageContainer(video: video, namespace: playerNamespace)
                    .environmentObject(session)
                    .background(YTColor.background
                        .opacity(1.0 - session.pageDragProgress * 0.85))
                    // ページ全体はスケールしない。映像は matched geometry で
                    // ミニプレーヤーと連続し、タイトル等はフェードで出入りする
                    .transition(.opacity)
                    .zIndex(10)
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
        .onChange(of: scenePhase) { _, phase in
            // ホームに戻ったら再生中動画をPiPへ（公式方式）
            if phase == .background {
                session.startPiPIfPlaying()
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSheetView()
                .presentationDetents([.height(280)])
                .presentationDragIndicator(.visible)
        }
    }
}

/// 動画ページのコンテナ（自前のNavigationStackでチャンネル等へ遷移）
struct VideoPageContainer: View {
    let video: VideoItem
    var namespace: Namespace.ID? = nil
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            VideoView(video: video, path: $path, namespace: namespace)
                .id(video.id)
                .navigationDestination(for: Route.self) { route in
                    RouteDestination(route: route, path: $path)
                }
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
