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

            if session.showsMiniPlayer {
                MiniPlayerView(session: session)
                    .padding(.trailing, 10)
                    .padding(.bottom, 58) // タブバーの上
                    // 右下からふわっと現れる（公式のフローティング出現）
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.6, anchor: .bottomTrailing)
                            .combined(with: .opacity)
                            .combined(with: .offset(y: 24)),
                        removal: .scale(scale: 0.85, anchor: .bottomTrailing)
                            .combined(with: .opacity)))
            }

            // 動画ページは全面オーバーレイ（fullScreenCoverの既定遷移より
            // ミニプレーヤーとの拡大/縮小が自然につながる）
            if let video = session.presentedVideo {
                VideoPageContainer(video: video)
                    .environmentObject(session)
                    .background(YTColor.background)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom)
                            .combined(with: .opacity),
                        // 縮小時は右下のミニプレーヤー位置へ吸い込まれる
                        removal: .scale(scale: 0.18, anchor: .bottomTrailing)
                            .combined(with: .opacity)
                            .combined(with: .offset(x: -10, y: -58))))
                    .zIndex(10)
            }
        }
        .background(YTColor.background)
        .environmentObject(session)
        .animation(.spring(response: 0.42, dampingFraction: 0.88),
                   value: session.showsMiniPlayer)
        .animation(.spring(response: 0.42, dampingFraction: 0.88),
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
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            VideoView(video: video, path: $path)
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
