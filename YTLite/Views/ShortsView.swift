import SwiftUI

/// ショートタブ：縦スワイプの全画面フィード（公式方式）
struct ShortsView: View {
    var isActive: Bool
    @EnvironmentObject private var session: PlaybackSession

    @State private var shorts: [VideoItem] = []
    @State private var currentID: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var continuation: String?
    @StateObject private var player = PlayerController()

    private let api = InnerTubeData()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isLoading && shorts.isEmpty {
                ProgressView().tint(.white)
            } else if let errorMessage, shorts.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
            } else if shorts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "bolt.square")
                        .font(.largeTitle)
                        .foregroundColor(.gray)
                    Text("ショートを取得できませんでした")
                        .font(.headline)
                        .foregroundColor(.white)
                    Button("再試行") { Task { await load() } }
                        .font(.subheadline.bold())
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Color.white)
                        .cornerRadius(20)
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(shorts) { short in
                            ShortPageView(short: short,
                                          player: player,
                                          isCurrent: short.id == currentID)
                                .containerRelativeFrame([.horizontal, .vertical])
                                .id(short.id)
                                .onAppear {
                                    // 末尾3件で先読みしてスワイプを止めない
                                    if let index = shorts.firstIndex(where: { $0.id == short.id }),
                                       index >= shorts.count - 3 {
                                        Task { await loadMore() }
                                    }
                                }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $currentID)
                .ignoresSafeArea(edges: .top)
            }

            // 左上ロゴ（公式のショート画面）
            VStack {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .foregroundColor(.red)
                    Text("ショート")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.white)
                        .font(.title3)
                    Image(systemName: "camera")
                        .foregroundColor(.white)
                        .font(.title3)
                }
                .padding(.horizontal, 14)
                .padding(.top, 54)
                Spacer()
            }
        }
        .task {
            player.loopEnabled = true
            if shorts.isEmpty { await load() }
        }
        .onChange(of: currentID) { _, id in
            guard isActive, let id else { return }
            player.load(videoID: id)
            prefetchNext(after: id)
        }
        .onChange(of: isActive) { _, active in
            if active {
                session.player.pause()
                if let id = currentID ?? shorts.first?.id {
                    currentID = id
                    player.load(videoID: id)
                }
            } else {
                player.pause()
            }
        }
        .onDisappear { player.pause() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await api.shorts()
            shorts = page.videos
            continuation = page.continuation
            if currentID == nil { currentID = shorts.first?.id }
            if isActive, let id = currentID {
                player.load(videoID: id)
                prefetchNext(after: id)
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false
    }

    /// 次の4件のストリーム＋サムネイルを事前解決して
    /// スワイプ直後に再生開始できるようにする
    private func prefetchNext(after id: String) {
        guard let index = shorts.firstIndex(where: { $0.id == id }) else { return }
        for next in shorts.dropFirst(index + 1).prefix(4) {
            player.prefetch(videoID: next.id)
            if let url = next.thumbnailURL {
                Task { _ = await ImageCache.shared.image(for: url) }
            }
        }
    }

    private func loadMore() async {
        guard let token = continuation else { return }
        continuation = nil
        if let page = try? await api.shorts(continuation: token) {
            let known = Set(shorts.map(\.id))
            shorts += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        }
    }
}

/// ショート1ページ
private struct ShortPageView: View {
    let short: VideoItem
    @ObservedObject var player: PlayerController
    var isCurrent: Bool

    @State private var likeState = 0
    @State private var alertMessage: String?
    @State private var showComments = false
    @State private var shortComments: [CommentItem] = []
    @State private var shortCreateParams: String?
    private let api = InnerTubeData()

    var body: some View {
        ZStack {
            Color.black

            // サムネイルを常時下に敷き、この動画の再生が始まるまで
            // 前の動画のフレームが見えないようにする
            GeometryReader { geo in
                ZStack {
                    CachedImage(url: short.thumbnailURL)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    if isCurrent, player.currentVideoID == short.id, !player.isLoading {
                        PlayerLayerView(player: player.player)
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .ignoresSafeArea()
            if isCurrent, player.isLoading {
                ProgressView().tint(.white)
            }
            if isCurrent, let error = player.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }

            // 下部グラデーション＋チャンネル/タイトル
            VStack {
                Spacer()
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !short.channelTitle.isEmpty {
                            HStack(spacing: 8) {
                                AvatarView(url: short.channelAvatarURL, size: 32)
                                Text(short.channelTitle)
                                    .font(.subheadline.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                            }
                        }
                        Text(short.title)
                            .font(.subheadline)
                            .foregroundColor(.white)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    actionRail
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 92) // タブバーの上（公式はタブバー直上）
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom)
                )
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isCurrent { player.togglePlayPause() }
        }
        .sheet(isPresented: $showComments) {
            CommentsSheetView(comments: shortComments,
                              createCommentParams: shortCreateParams)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .task(id: showComments) {
            guard showComments, shortComments.isEmpty else { return }
            if let page = try? await api.watch(videoID: short.id) {
                shortCreateParams = page.createCommentParams
                if let token = page.commentsContinuation,
                   let fetched = try? await api.comments(continuation: token) {
                    shortComments = fetched
                }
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

    private var actionRail: some View {
        VStack(spacing: 20) {
            railButton(icon: likeState == 1 ? "hand.thumbsup.fill" : "hand.thumbsup",
                       label: Format.normalizeCountText(short.likeCountText) ?? "いいね") {
                Task { await toggleLike(1) }
            }
            railButton(icon: likeState == 2 ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                       label: "低評価") {
                Task { await toggleLike(2) }
            }
            railButton(icon: "text.bubble.fill", label: "コメント") {
                showComments = true
            }
            if let url = URL(string: "https://www.youtube.com/shorts/\(short.id)") {
                ShareLink(item: url) {
                    railLabel(icon: "arrowshape.turn.up.right.fill", label: "共有")
                }
            }
            railButton(icon: "ellipsis", label: "") {
                alertMessage = "この操作は未対応です。"
            }
        }
    }

    private func railButton(icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            railLabel(icon: icon, label: label)
        }
        .buttonStyle(.plain)
    }

    private func railLabel(icon: String, label: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .background(Color.black.opacity(0.45))
                .clipShape(Circle())
            if !label.isEmpty {
                Text(label)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
        }
    }

    private func toggleLike(_ target: Int) async {
        guard Settings.isLoggedIn else {
            alertMessage = "この操作にはログインが必要です。マイページからログインしてください。"
            return
        }
        let newState = (likeState == target) ? 0 : target
        let action: InnerTubeData.RateAction =
            newState == 0 ? .remove : (newState == 1 ? .like : .dislike)
        if await api.rate(videoID: short.id, action: action) {
            likeState = newState
        } else {
            alertMessage = "操作に失敗しました。"
        }
    }
}
