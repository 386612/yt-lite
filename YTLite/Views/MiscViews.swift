import SwiftUI
import UIKit

// MARK: - 作成シート（＋ボタン、公式方式）

struct CreateSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var alertMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("作成")
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)

            createRow(icon: "bolt.fill", label: "ショート動画を作成")
            createRow(icon: "arrow.up.circle", label: "動画をアップロード")
            createRow(icon: "dot.radiowaves.left.and.right", label: "ライブ配信を開始")
            createRow(icon: "square.and.pencil", label: "投稿を作成")
            createRow(icon: "list.bullet.rectangle", label: "再生リストを作成")
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YTColor.background)
        .alert("YTLite", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func createRow(icon: String, label: String) -> some View {
        Button {
            alertMessage = "「\(label)」は未対応です。"
        } label: {
            HStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 28)
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 登録チャンネル

struct SubscriptionsView: View {
    @Binding var selectedTab: Int
    var scrollTopSignal: Int = 0
    @EnvironmentObject private var session: PlaybackSession
    @State private var videos: [VideoItem] = FeedCache.load("subscriptions")
    @State private var continuation: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var path: [Route] = []
    @State private var selectedFilter = "すべて"
    @State private var selectedChannelID: String? = nil
    @ObservedObject private var avatarStore = AvatarStore.shared

    private let api = InnerTubeData()
    private let filters = ["すべて", "動画", "ライブ"]

    private var filteredVideos: [VideoItem] {
        var result = videos
        if let selectedChannelID {
            result = result.filter { $0.channelID == selectedChannelID }
        }
        switch selectedFilter {
        case "ライブ": return result.filter(\.isLive)
        case "動画": return result.filter { !$0.isLive }
        default: return result
        }
    }

    /// フィードに現れるチャンネル（公式の上部アバター行用、出現順）
    private var feedChannels: [(id: String, title: String, avatar: URL?)] {
        var seen = Set<String>()
        var result: [(id: String, title: String, avatar: URL?)] = []
        for video in videos where !video.channelID.isEmpty && !seen.contains(video.channelID) {
            seen.insert(video.channelID)
            result.append((video.channelID, video.channelTitle, video.channelAvatarURL))
        }
        return result
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                HStack {
                    Text("登録チャンネル")
                        .font(.title3.bold())
                        .foregroundColor(YTColor.primaryText)
                    Spacer()
                    Button("すべて表示") {
                        path.append(.subscribedChannels)
                    }
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    Button {
                        path.append(.notifications)
                    } label: {
                        Image(systemName: "bell")
                            .foregroundColor(YTColor.primaryText)
                            .font(.title3)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                content
            }
            .background(YTColor.background)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(route: route, path: $path)
            }
            .task {
                if Settings.isLoggedIn && videos.isEmpty { await load() }
            }
            .onChange(of: selectedTab) { _, tab in
                if tab == 3 && Settings.isLoggedIn && videos.isEmpty {
                    Task { await load() }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !Settings.isLoggedIn {
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.stack")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                Text("登録チャンネルの新着")
                    .font(.headline)
                    .foregroundColor(YTColor.primaryText)
                Text("ログインすると、登録チャンネルの新着動画がここに表示されます。\nマイページからログインしてください。")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Button("マイページで設定する") { selectedTab = 4 }
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.background)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(YTColor.primaryText)
                    .cornerRadius(20)
            }
            Spacer()
        } else if isLoading && videos.isEmpty {
            Spacer()
            ProgressView().tint(YTColor.primaryText)
            Spacer()
        } else if videos.isEmpty && !isLoading {
            Spacer()
            ErrorStateView(message: errorMessage ?? "登録チャンネルの動画を取得できませんでした。") {
                Task { await load() }
            }
            Spacer()
        } else {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    Color.clear.frame(height: 1).id("subs-top")
                    channelAvatarRow
                    filterChipsRow
                    ForEach(filteredVideos) { video in
                        VideoCardView(video: video) { channelID in
                            path.append(.channel(channelID))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { session.open(video) }
                        .onAppear {
                            if let index = videos.firstIndex(where: { $0.id == video.id }),
                               index >= videos.count - 5 {
                                Task { await loadMore() }
                            }
                        }
                    }
                    if filteredVideos.isEmpty {
                        Text("該当する動画がありません")
                            .font(.footnote)
                            .foregroundColor(YTColor.secondaryText)
                            .padding(.vertical, 32)
                    }
                    if isLoadingMore {
                        ProgressView().tint(YTColor.primaryText).padding(.vertical, 12)
                    }
                }
                .padding(.bottom, 16)
            }
            .refreshable { await load() }
            .onChange(of: scrollTopSignal) { _, _ in
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("subs-top", anchor: .top)
                }
            }
            }
        }
    }

    /// 公式方式：上部に登録チャンネルのアバター横スクロール
    private var channelAvatarRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                ForEach(feedChannels, id: \.id) { channel in
                    Button {
                        // 公式方式：タップでそのチャンネルの動画だけに絞り込む
                        selectedChannelID = selectedChannelID == channel.id ? nil : channel.id
                    } label: {
                        VStack(spacing: 4) {
                            AvatarView(
                                url: channel.avatar
                                    ?? avatarStore.avatarURL(for: channel.id),
                                size: 56,
                                initial: channel.title
                            )
                            .onAppear { avatarStore.request(channel.id) }
                            .overlay {
                                if selectedChannelID == channel.id {
                                    Circle().stroke(YTColor.primaryText, lineWidth: 2)
                                }
                            }
                            Text(channel.title)
                                .font(.caption2)
                                .foregroundColor(YTColor.primaryText)
                                .lineLimit(1)
                                .frame(width: 64)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    /// 公式方式：絞り込みチップ
    private var filterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(filters, id: \.self) { filter in
                    Button {
                        selectedFilter = filter
                    } label: {
                        Text(filter)
                            .font(.subheadline.bold())
                            .foregroundColor(selectedFilter == filter ? YTColor.background : YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(selectedFilter == filter
                                        ? YTColor.primaryText : YTColor.surfaceDim)
                            .cornerRadius(8)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await api.subscriptions()
            withAnimation(.easeOut(duration: 0.3)) {
                videos = page.videos
            }
            FeedCache.save("subscriptions", page.videos)
            continuation = page.continuation
            avatarStore.requestAll(feedChannels.map(\.id))
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await api.subscriptions(continuation: token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

// MARK: - 動画リスト画面（履歴・再生リスト共通）

struct VideoListView: View {
    let title: String
    @Binding var path: [Route]
    var fetch: (String?) async throws -> FeedPage

    @EnvironmentObject private var session: PlaybackSession
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && videos.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if videos.isEmpty {
                Text("動画がありません")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(videos) { video in
                            VideoRowView(video: video)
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
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .refreshable { await load() }
            }
        }
        .background(YTColor.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await fetch(nil)
            videos = page.videos
            continuation = page.continuation
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await fetch(token) {
            let known = Set(videos.map(\.id))
            videos += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

struct HistoryView: View {
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession
    private let api = InnerTubeData()
    @State private var paused = Settings.historyPaused
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var kindFilter = "すべて"

    private let kinds = ["すべて", "動画", "ショート", "ライブ"]

    private func kind(of video: VideoItem) -> String {
        if video.isLive { return "ライブ" }
        if let record = LocalWatchHistory.records.first(
            where: { $0.video.id == video.id }), record.isShort {
            return "ショート"
        }
        if let duration = video.durationSeconds, duration > 0, duration <= 60 {
            return "ショート"
        }
        return "動画"
    }

    private var filtered: [VideoItem] {
        kindFilter == "すべて" ? videos
            : videos.filter { kind(of: $0) == kindFilter }
    }

    /// 公式方式の日付グループ。視聴日時はローカル記録から引く
    /// （サーバー履歴は日時を返さないため、記録が無い分は「それ以前」）。
    private var groups: [(title: String, videos: [VideoItem])] {
        let calendar = Calendar.current
        let now = Date()
        func bucket(_ date: Date?) -> String {
            guard let date else { return "それ以前" }
            if calendar.isDateInToday(date) { return "今日" }
            if calendar.isDateInYesterday(date) { return "昨日" }
            if let weekAgo = calendar.date(byAdding: .day, value: -7, to: now),
               date >= weekAgo { return "今週" }
            if let monthAgo = calendar.date(byAdding: .month, value: -1, to: now),
               date >= monthAgo { return "今月" }
            return "それ以前"
        }
        let order = ["今日", "昨日", "今週", "今月", "それ以前"]
        var grouped: [String: [VideoItem]] = [:]
        for video in filtered {
            grouped[bucket(LocalWatchHistory.watchedAt(for: video.id)),
                    default: []].append(video)
        }
        return order.compactMap { title in
            grouped[title].map { (title, $0) }
        }
    }

    var body: some View {
        Group {
            if paused {
                VStack(spacing: 14) {
                    Image(systemName: "pause.circle")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text("履歴は一時停止中です")
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    Text("このアプリでは履歴を表示しません。")
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading && videos.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    kindChips
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14,
                                   pinnedViews: [.sectionHeaders]) {
                            ForEach(groups, id: \.title) { group in
                                Section {
                                    ForEach(group.videos) { video in
                                        VideoRowView(video: video)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                session.open(video)
                                            }
                                            .onAppear {
                                                if video.id == videos.last?.id {
                                                    Task { await loadMore() }
                                                }
                                            }
                                    }
                                } header: {
                                    Text(group.title)
                                        .font(.headline)
                                        .foregroundColor(YTColor.primaryText)
                                        .frame(maxWidth: .infinity,
                                               alignment: .leading)
                                        .padding(.vertical, 6)
                                        .background(YTColor.background)
                                }
                            }
                            if filtered.isEmpty {
                                Text("該当する履歴がありません")
                                    .font(.footnote)
                                    .foregroundColor(YTColor.secondaryText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 32)
                            }
                            if isLoadingMore {
                                ProgressView()
                                    .tint(YTColor.primaryText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                    .refreshable { await load() }
                }
            }
        }
        .background(YTColor.background)
        .navigationTitle("履歴")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task {
            if !paused { await load() }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(paused ? "履歴を再開" : "履歴を一時停止") {
                        paused.toggle()
                        Settings.historyPaused = paused
                        if !paused { Task { await load() } }
                    }
                    Button("表示中の履歴をすべて非表示", role: .destructive) {
                        for video in videos {
                            Settings.hideHistoryItem(video.id)
                        }
                        videos = []
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundColor(YTColor.primaryText)
                }
            }
        }
    }

    /// 公式方式の種類フィルタチップ
    private var kindChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(kinds, id: \.self) { kind in
                    Button {
                        kindFilter = kind
                    } label: {
                        Text(kind)
                            .font(.subheadline.bold())
                            .foregroundColor(kindFilter == kind
                                             ? YTColor.background
                                             : YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(kindFilter == kind
                                        ? YTColor.primaryText
                                        : YTColor.surfaceDim)
                            .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func merged(serverVideos: [VideoItem]) -> [VideoItem] {
        // ローカル記録分を先頭に統合（サーバー履歴に無い分も日付付きで出す）
        let hidden = Set(Settings.hiddenHistoryIDs)
        var seen = Set<String>()
        var result: [VideoItem] = []
        for record in LocalWatchHistory.records
        where !hidden.contains(record.video.id) {
            if seen.insert(record.video.id).inserted {
                result.append(record.video)
            }
        }
        for video in serverVideos where !hidden.contains(video.id) {
            if seen.insert(video.id).inserted {
                result.append(video)
            }
        }
        return result
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        // ローカル分は即表示、サーバー履歴で裏更新
        videos = merged(serverVideos: [])
        do {
            let page = try await api.history()
            videos = merged(serverVideos: page.videos)
            continuation = page.continuation
        } catch {
            if videos.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
        isLoading = false
    }

    private func loadMore() async {
        guard let token = continuation, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        if let page = try? await api.history(continuation: token) {
            let known = Set(videos.map(\.id))
            let hidden = Set(Settings.hiddenHistoryIDs)
            videos += page.videos.filter {
                !known.contains($0.id) && !hidden.contains($0.id)
            }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}

/// ダウンロード一覧（オフライン）
struct DownloadsView: View {
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var downloads = DownloadManager.shared

    var body: some View {
        Group {
            if downloads.items.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text("ダウンロードした動画はありません")
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(downloads.items) { item in
                        HStack(spacing: 12) {
                            CachedImage(url: item.thumbnailURL)
                                .frame(width: 120, height: 68)
                                .clipped()
                                .cornerRadius(8)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.subheadline)
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                Text(item.channelTitle)
                                    .font(.caption)
                                    .foregroundColor(YTColor.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let video = VideoItem(
                                id: item.id, title: item.title,
                                channelID: "", channelTitle: item.channelTitle,
                                thumbnailURL: item.thumbnailURL)
                            session.openLocal(video: video,
                                              fileURL: downloads.fileURL(for: item))
                        }
                        .swipeActions {
                            Button("削除", role: .destructive) {
                                downloads.delete(item)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(YTColor.background)
        .navigationTitle("オフライン")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
    }
}

/// 登録チャンネル全一覧（公式の「すべて表示」）
struct SubscribedChannelsView: View {
    @Binding var path: [Route]
    @State private var channels: [ChannelItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    private let api = InnerTubeData()

    var body: some View {
        Group {
            if isLoading && channels.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, channels.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if channels.isEmpty {
                Text("登録チャンネルを取得できませんでした")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(channels) { channel in
                            HStack(spacing: 14) {
                                AvatarView(url: channel.avatarURL, size: 48,
                                           initial: channel.title)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(channel.title)
                                        .font(.subheadline.bold())
                                        .foregroundColor(YTColor.primaryText)
                                        .lineLimit(1)
                                    if let subs = Format.normalizeCountText(channel.subscriberText) {
                                        Text(subs)
                                            .font(.caption)
                                            .foregroundColor(YTColor.secondaryText)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                             .onTapGesture {
                                if ITParse.isValidChannelID(channel.id) {
                                    path.append(.channel(channel.id))
                                }
                            }
                        }
                    }
                }
                .refreshable { await load() }
            }
        }
        .background(YTColor.background)
        .navigationTitle("登録チャンネル")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            channels = try await api.subscribedChannels()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }
}

struct PlaylistView: View {
    let playlistID: String
    let title: String
    @Binding var path: [Route]
    private let api = InnerTubeData()

    var body: some View {
        VideoListView(title: title, path: $path) { continuation in
            try await api.playlist(id: playlistID, continuation: continuation)
        }
    }
}

// MARK: - 通知

struct NotificationsView: View {
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession
    @State private var notifications: [NotificationItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    private let api = InnerTubeData()

    var body: some View {
        Group {
            if !Settings.isLoggedIn {
                VStack(spacing: 14) {
                    Image(systemName: "bell")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text("通知")
                        .font(.headline)
                        .foregroundColor(YTColor.primaryText)
                    Text("ログインすると通知がここに表示されます。\nマイページからログインしてください。")
                        .font(.footnote)
                        .foregroundColor(YTColor.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading && notifications.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, notifications.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if notifications.isEmpty {
                Text("通知はありません")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(notifications) { notification in
                            notificationRow(notification)
                            Divider().background(YTColor.divider)
                                .padding(.leading, 16)
                        }
                    }
                }
                .refreshable { await load() }
            }
        }
        .background(YTColor.background)
        .navigationTitle("通知")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(YTColor.background, for: .navigationBar)
        .task { await load() }
    }

    private func notificationRow(_ notification: NotificationItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(notification.isUnread ? Color.blue : Color.clear)
                .frame(width: 6, height: 6)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(notification.message)
                    .font(.footnote)
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(3)
                if let time = notification.timeText {
                    Text(time)
                        .font(.caption2)
                        .foregroundColor(YTColor.secondaryText)
                }
            }
            Spacer(minLength: 0)
            AsyncImage(url: notification.thumbnailURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Rectangle().fill(YTColor.placeholder)
                }
            }
            .frame(width: 86, height: 48)
            .clipped()
            .cornerRadius(6)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            if let videoID = notification.videoID {
                session.open(VideoItem(id: videoID, title: "",
                                       channelID: notification.channelID ?? "",
                                       channelTitle: ""))
            } else if let channelID = notification.channelID,
                      ITParse.isValidChannelID(channelID) {
                path.append(.channel(channelID))
            }
        }
    }

    private func load() async {
        guard Settings.isLoggedIn else {
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            notifications = try await api.notifications()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }
}

// MARK: - マイページ（公式レイアウト寄せ）

struct MyPageView: View {
    var scrollTopSignal: Int = 0
    @EnvironmentObject private var session: PlaybackSession
    @State private var path: [Route] = []
    @State private var account: AccountInfo?
    @State private var historyPreview: [VideoItem] = []
    @State private var showSettings = false
    @State private var alertMessage: String?

    private let api = InnerTubeData()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 1).id("mypage-top")
                    accountHeader
                    if Settings.isLoggedIn {
                        historySection
                        librarySection
                    } else {
                        loginPrompt
                    }
                    settingsSection
                }
                .padding(.bottom, 24)
            }
            .onChange(of: scrollTopSignal) { _, _ in
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("mypage-top", anchor: .top)
                }
            }
            }
            .background(YTColor.background)
            .navigationBarHidden(true)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(route: route, path: $path)
            }
            .task { await loadAccount() }
            .sheet(isPresented: $showSettings) {
                SettingsSheetView {
                    Task { await loadAccount() }
                }
            }
            .alert("YTLite", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 14) {
            AvatarView(url: account?.avatarURL, size: 64, initial: account?.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(account?.name
                     ?? (OAuth.isLoggedIn ? "ログイン中（Googleアカウント）"
                         : Settings.hasCookies ? "ログイン中（Cookie）" : "ゲスト"))
                    .font(.title3.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(1)
                if let handle = account?.handle {
                    Text(handle)
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
                Text(Settings.isLoggedIn
                     ? "チャンネルを表示"
                     : "ログインすると登録チャンネル・履歴が使えます")
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            Spacer()
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private var loginPrompt: some View {
        VStack(spacing: 12) {
            Text("ログインすると、登録チャンネル・履歴・通知が使えます。")
                .font(.footnote)
                .foregroundColor(YTColor.secondaryText)
                .multilineTextAlignment(.center)
            Button("ログインする") { showSettings = true }
                .font(.subheadline.bold())
                .foregroundColor(YTColor.background)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(YTColor.primaryText)
                .cornerRadius(20)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("履歴")
                    .font(.headline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
                Button("すべて表示") { path.append(.history) }
                    .font(.footnote.bold())
                    .foregroundColor(YTColor.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(YTColor.surface)
                    .cornerRadius(16)
            }
            .padding(.horizontal, 16)

            if historyPreview.isEmpty {
                Text("履歴がありません")
                    .font(.footnote)
                    .foregroundColor(YTColor.secondaryText)
                    .padding(.horizontal, 16)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(historyPreview) { video in
                            VStack(alignment: .leading, spacing: 4) {
                                ZStack(alignment: .bottomTrailing) {
                                    AsyncImage(url: video.thumbnailURL) { phase in
                                        switch phase {
                                        case .success(let image):
                                            image.resizable()
                                                .aspectRatio(contentMode: .fill)
                                        default:
                                            Rectangle().fill(YTColor.placeholder)
                                        }
                                    }
                                    .frame(width: 160, height: 90)
                                    .clipped()
                                    .cornerRadius(8)
                                    if let duration = video.durationText
                                        ?? Format.duration(video.durationSeconds) {
                                        Text(duration)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(YTColor.primaryText)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.black.opacity(0.8))
                                            .cornerRadius(4)
                                            .padding(4)
                                    }
                                }
                                Text(video.title)
                                    .font(.caption)
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                    .frame(width: 160, alignment: .leading)
                                Text(video.channelTitle)
                                    .font(.caption2)
                                    .foregroundColor(YTColor.secondaryText)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { session.open(video) }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.vertical, 12)
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("再生リスト")
                .font(.headline)
                .foregroundColor(YTColor.primaryText)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)

            libraryRow(icon: "clock", label: "後で見る") {
                path.append(.playlist(id: "WL", title: "後で見る"))
            }
            libraryRow(icon: "hand.thumbsup", label: "高く評価した動画") {
                path.append(.playlist(id: "LL", title: "高く評価した動画"))
            }
            libraryRow(icon: "arrow.down.to.line", label: "オフライン") {
                path.append(.downloads)
            }
            libraryRow(icon: "rectangle.stack", label: "登録チャンネル") {
                path.append(.subscribedChannels)
            }
            libraryRow(icon: "play.rectangle", label: "自分の動画") {
                alertMessage = "未対応です。"
            }
        }
    }

    private func libraryRow(icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 28)
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().background(YTColor.divider)
                .padding(.vertical, 8)
            libraryRow(icon: "gearshape", label: "設定") {
                showSettings = true
            }
            Text("YTLite 0.3.0 — データ取得・再生ともInnerTube（非公式）の軽量クライアント。個人利用向け。")
                .font(.caption2)
                .foregroundColor(YTColor.secondaryText)
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    private func loadAccount() async {
        account = await api.account()
        if Settings.isLoggedIn {
            if let page = try? await api.history() {
                historyPreview = Array(page.videos.prefix(10))
            }
        } else {
            historyPreview = []
        }
    }
}

// MARK: - 設定シート（ログイン管理）

struct SettingsSheetView: View {
    var onChange: () -> Void

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var cookieInput = Settings.cookies
    @State private var savedMessage: String?
    @State private var oauthLoggedIn = OAuth.isLoggedIn
    @State private var deviceCode: OAuth.DeviceCode?
    @State private var loginError: String?
    @State private var loginTask: Task<Void, Never>?
    @AppStorage(Settings.themeModeKey) private var themeMode = "dark"

    var body: some View {
        NavigationStack {
            Form {
                oauthSection

                Section("ログイン（Cookie・予備）") {
                    TextField("Cookie文字列を貼り付け", text: $cookieInput, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存") {
                        Settings.cookies = cookieInput
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        savedMessage = Settings.hasCookies
                            ? "保存しました。"
                            : "Cookieを削除しました。"
                        onChange()
                    }
                    if Settings.hasCookies {
                        Button("ログアウト（Cookie削除）", role: .destructive) {
                            Settings.cookies = ""
                            cookieInput = ""
                            savedMessage = "Cookieを削除しました。"
                            onChange()
                        }
                    }
                    if let savedMessage {
                        Text(savedMessage)
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    Text("PCブラウザでYouTubeにログインし、開発者ツールのNetworkタブ等からCookie文字列をコピーして貼ってください（手順はREADME）。Cookieは端末内のみに保存されます。")
                        .font(.caption)
                        .foregroundColor(.gray)
                    Text("⚠️ これは非公式なログイン方式です。YouTube側の仕様変更で使えなくなる場合があり、アカウントへの警告等のリスクは自己責任です。メインアカウントでの利用は推奨しません。")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                Section("外観") {
                    Picker("テーマ", selection: $themeMode) {
                        Text("ダーク").tag("dark")
                        Text("ライト").tag("light")
                        Text("システム").tag("system")
                    }
                }

                Section("DeArrow") {
                    Toggle("釣りサムネイルを置き換える",
                           isOn: Binding(
                               get: { Settings.dearrowThumbnailEnabled },
                               set: { Settings.dearrowThumbnailEnabled = $0 }
                           ))
                    Toggle("釣りタイトルを置き換える",
                           isOn: Binding(
                               get: { Settings.dearrowTitleEnabled },
                               set: { Settings.dearrowTitleEnabled = $0 }
                           ))
                    Text("DeArrow（SponsorBlock）の候補がある動画で、サムネイルを動画フレームに、タイトルを内容に合ったものに差し替えます。")
                        .font(.caption)
                        .foregroundColor(.gray)
                }

                Section("再生") {
                    Toggle("弾幕コメントをデフォルトで表示",
                           isOn: Binding(
                               get: { Settings.danmakuEnabled },
                               set: { Settings.danmakuEnabled = $0 }
                           ))
                }

                Section("このアプリについて") {
                    LabeledContent("バージョン", value: appVersion)
                    if !Settings.homeDebug.isEmpty {
                        Text("ホーム取得診断: \(Settings.homeDebug)")
                            .font(.caption2)
                            .foregroundColor(.gray)
                    }
                    if !Settings.accountDebug.isEmpty {
                        Text("アカウント取得診断: \(Settings.accountDebug)")
                            .font(.caption2)
                            .foregroundColor(.gray)
                    }
                    Text("データ取得・再生ともInnerTube（非公式）を使う軽量クライアントです。APIキーは不要です。個人利用向け。")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            }
            .scrollContentBackground(.hidden)
            .background(YTColor.background)
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(YTColor.background, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完了") { dismiss() }
                        .foregroundColor(YTColor.primaryText)
                }
            }
        }
        .onDisappear {
            loginTask?.cancel()
            loginTask = nil
        }
    }

    // MARK: Googleアカウントログイン（デバイスコード方式）

    @ViewBuilder
    private var oauthSection: some View {
        Section("ログイン（Googleアカウント）") {
            if oauthLoggedIn {
                Label("ログイン済み", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Button("ログアウト", role: .destructive) {
                    OAuth.logout()
                    oauthLoggedIn = false
                    onChange()
                }
            } else if let deviceCode {
                Text("テレビアプリ方式のログインです。ブラウザで \(deviceCode.verificationURL) を開き、下のコードを入力してください。")
                    .font(.caption)
                    .foregroundColor(.gray)
                Text(deviceCode.userCode)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .textSelection(.enabled)
                Button("コードをコピー") {
                    UIPasteboard.general.string = deviceCode.userCode
                }
                Button("ブラウザで開く") {
                    if let url = URL(string: deviceCode.verificationURL) {
                        openURL(url)
                    }
                }
                HStack(spacing: 10) {
                    ProgressView()
                    Text("入力を待っています…")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
                Button("キャンセル", role: .destructive) {
                    loginTask?.cancel()
                    loginTask = nil
                    self.deviceCode = nil
                }
            } else {
                Button("Googleアカウントでログイン") {
                    startDeviceLogin()
                }
                Text("テレビアプリ方式のログインです。表示されたコードを google.com/device で入力してください。トークンは自動更新されるため、貼り直しは不要です。")
                    .font(.caption)
                    .foregroundColor(.gray)
            }
            if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
    }

    private func startDeviceLogin() {
        loginError = nil
        loginTask = Task {
            do {
                let code = try await OAuth.requestDeviceCode()
                deviceCode = code
                try await OAuth.pollForToken(code)
                deviceCode = nil
                oauthLoggedIn = true
                onChange()
            } catch is CancellationError {
                deviceCode = nil
            } catch {
                deviceCode = nil
                if !Task.isCancelled {
                    loginError = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                }
            }
            loginTask = nil
        }
    }
}
