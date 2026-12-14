import SwiftUI

/// チャンネルページ：バナー＋アイコン＋名前＋登録者数＋タブ（ホーム/動画/ショート/ライブ/再生リスト）
struct ChannelView: View {
    let channelID: String
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession

    @State private var channel: ChannelItem?
    @State private var selectedTab: ChannelTab = .videos
    @State private var videos: [VideoItem] = []
    @State private var playlists: [PlaylistItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isSubscribed = false
    @State private var actionBusy = false
    @State private var alertMessage: String?

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var isLoadingMore = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let channel {
                    header(channel)
                    tabContent
                } else if isLoading {
                    ProgressView().tint(YTColor.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load(tab: selectedTab) }
                    }
                    .padding(.top, 80)
                }
            }
        }
        .background(YTColor.background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await load(tab: .videos) }
        .alert("YTLite", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func header(_ channel: ChannelItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // バナー
            AsyncImage(url: channel.bannerURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Rectangle().fill(YTColor.placeholder)
                }
            }
            .frame(height: 90)
            .frame(maxWidth: .infinity)
            .clipped()

            HStack(alignment: .top, spacing: 14) {
                AvatarView(url: channel.avatarURL, size: 72)

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.title)
                        .font(.title3.bold())
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(2)
                    if let handle = channel.customURL {
                        Text(handle.hasPrefix("@") ? handle : "@" + handle)
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    HStack(spacing: 6) {
                        if let subs = Format.normalizeCountText(channel.subscriberText)
                            ?? Format.subscriberText(channel.subscriberCount) {
                            Text(subs)
                        }
                        if let countText = channel.videoCountText {
                            Text("• \(countText)")
                        } else if let count = channel.videoCount {
                            Text("• \(Format.compactCount(count)) 本の動画")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)

            if !channel.descriptionText.isEmpty {
                Text(channel.descriptionText)
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            SubscribeButton(isSubscribed: isSubscribed,
                            isBusy: actionBusy,
                            fullWidth: true) {
                Task { await toggleSubscribe() }
            }
            .padding(.horizontal, 12)

            // タブ（公式の ホーム/動画/ショート/ライブ/再生リスト）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(ChannelTab.allCases, id: \.self) { tab in
                        Button {
                            guard tab != selectedTab else { return }
                            selectedTab = tab
                            Task { await load(tab: tab) }
                        } label: {
                            Text(tab.rawValue)
                                .font(.subheadline.bold())
                                .foregroundColor(tab == selectedTab
                                                 ? .white : YTColor.secondaryText)
                                .padding(.bottom, 8)
                                .overlay(alignment: .bottom) {
                                    if tab == selectedTab {
                                        Rectangle().fill(YTColor.primaryText).frame(height: 2)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.top, 8)

            Divider().background(YTColor.divider)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if isLoading && videos.isEmpty && playlists.isEmpty {
            ProgressView().tint(YTColor.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else if selectedTab == .playlists {
            if playlists.isEmpty {
                emptyText("再生リストがありません")
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(playlists) { playlist in
                        PlaylistRowView(playlist: playlist)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                path.append(.playlist(id: playlist.id,
                                                      title: playlist.title))
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
        } else if selectedTab == .shorts {
            if videos.isEmpty {
                emptyText("ショートがありません")
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4),
                                         count: 3),
                          spacing: 4) {
                    ForEach(videos) { short in
                        ZStack(alignment: .bottomLeading) {
                            AsyncImage(url: short.thumbnailURL) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().aspectRatio(contentMode: .fill)
                                default:
                                    Rectangle().fill(YTColor.placeholder)
                                }
                            }
                            .aspectRatio(9.0 / 16.0, contentMode: .fit)
                            .clipped()
                            .cornerRadius(8)
                            if let views = Format.normalizeViewCountText(short.viewCountText) {
                                Text(views)
                                    .font(.caption2.bold())
                                    .foregroundColor(YTColor.primaryText)
                                    .shadow(color: .black, radius: 2)
                                    .padding(6)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { session.open(short) }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        } else {
            if videos.isEmpty {
                emptyText("動画がありません")
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(videos) { video in
                        VideoCardView(video: video)
                            .contentShape(Rectangle())
                            .onTapGesture { session.open(video) }
                            .onAppear {
                                if video.id == videos.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText).padding(.vertical, 12)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(YTColor.secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
    }

    private func toggleSubscribe() async {
        guard Settings.isLoggedIn else {
            alertMessage = "この操作にはログインが必要です。マイページからログインしてください。"
            return
        }
        guard !actionBusy else { return }
        actionBusy = true
        let target = !isSubscribed
        if await api.setSubscribed(channelID: channelID, subscribed: target) {
            isSubscribed = target
        } else {
            alertMessage = "操作に失敗しました。ログイン状態を確認してください。"
        }
        actionBusy = false
    }

    private func load(tab: ChannelTab) async {
        // 不正なIDでbrowseすると400になるため、ここで止める
        guard ITParse.isValidChannelID(channelID) else {
            isLoading = false
            errorMessage = "チャンネル情報を取得できませんでした。"
            return
        }
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page: ChannelPage
            if tab == .videos && channel == nil {
                // 初回は既存経路（動画タブ→トップ再試行フォールバック付き）
                page = try await api.channel(id: channelID)
            } else {
                page = try await api.channel(id: channelID, tab: tab)
            }
            if let fetched = page.channel {
                channel = fetched
            }
            videos = page.videos
            playlists = page.playlists
            continuation = page.continuation
            if channel == nil {
                errorMessage = "チャンネル情報を取得できませんでした。"
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await api.channel(id: channelID, tab: selectedTab,
                                             continuation: token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

/// 再生リスト行
struct PlaylistRowView: View {
    let playlist: PlaylistItem

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                AsyncImage(url: playlist.thumbnailURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fill)
                    default:
                        Rectangle().fill(YTColor.placeholder)
                    }
                }
                .frame(width: 160, height: 90)
                .clipped()
                .cornerRadius(8)
                Image(systemName: "list.bullet.rectangle.fill")
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .padding(5)
                    .background(Color.black.opacity(0.7))
                    .cornerRadius(4)
                    .padding(4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.title)
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(2)
                if let count = playlist.videoCountText {
                    Text(count)
                        .font(.caption2)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
