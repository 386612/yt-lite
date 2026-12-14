import SwiftUI

/// 動画ページ：上部プレーヤー固定＋下スクロール（公式の構成）
struct VideoView: View {
    let video: VideoItem
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession

    @State private var detail: VideoItem?
    @State private var channel: ChannelItem?
    @State private var comments: [CommentItem] = []
    @State private var upNext: [VideoItem] = []
    @State private var showDescription = false
    @State private var showCommentsSheet = false

    @State private var isSubscribed = false
    @State private var likeState = 0 // 0=なし 1=いいね 2=低評価
    @State private var actionBusy = false
    @State private var alertMessage: String?

    @StateObject private var danmaku = DanmakuController()
    @State private var danmakuOn = Settings.danmakuEnabled
    @State private var timedToken: String?
    @State private var commentsToken: String?

    private let api = InnerTubeData()
    private var current: VideoItem { detail ?? video }

    var body: some View {
        VStack(spacing: 0) {
            PlayerView(
                controller: session.player,
                onMinimize: { session.minimize() },
                nextVideo: upNext.first,
                onOpenNext: { session.open($0) },
                danmakuEnabled: $danmakuOn,
                danmakuOverlay: danmakuOn
                    ? AnyView(DanmakuOverlayView(danmaku: danmaku,
                                                 player: session.player))
                    : nil
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    titleBlock
                    channelRow
                    actionRow
                    descriptionBlock
                    commentsBlock
                    upNextBlock
                }
                .padding(.bottom, 24)
            }
        }
        .background(YTColor.background)
        .navigationBarHidden(true)
        .task {
            await loadDetails()
        }
        .onChange(of: danmakuOn) { _, on in
            Settings.danmakuEnabled = on
            if on {
                Task {
                    await danmaku.load(videoID: video.id,
                                       timedToken: timedToken,
                                       fallbackToken: commentsToken)
                }
            }
        }
        .sheet(isPresented: $showCommentsSheet) {
            CommentsSheetView(comments: comments,
                              countText: current.commentCount.map {
                                  Format.compactCount($0)
                              })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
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

    // MARK: - 各ブロック

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(current.title)
                .font(.headline)
                .foregroundColor(.white)
                .lineLimit(2)
            HStack(spacing: 4) {
                Text(metaLine)
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(1)
                if !current.descriptionText.isEmpty {
                    Text("…続きを読む")
                        .font(.caption.bold())
                        .foregroundColor(.white)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation { showDescription.toggle() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private var metaLine: String {
        var parts: [String] = []
        if let views = current.viewCountText ?? Format.viewCountText(current.viewCount) { parts.append(views) }
        if let age = current.publishedText ?? Format.relativeTime(current.publishedAt) { parts.append(age) }
        return parts.joined(separator: " • ")
    }

    private var channelRow: some View {
        HStack(spacing: 10) {
            Button {
                if !current.channelID.isEmpty {
                    path.append(.channel(current.channelID))
                }
            } label: {
                HStack(spacing: 10) {
                    AvatarView(url: channel?.avatarURL ?? current.channelAvatarURL,
                               size: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(current.channelTitle)
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if let subs = channel?.subscriberText ?? Format.subscriberText(channel?.subscriberCount) {
                            Text(subs)
                                .font(.caption2)
                                .foregroundColor(YTColor.secondaryText)
                        }
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            SubscribeButton(isSubscribed: isSubscribed, isBusy: actionBusy) {
                Task { await toggleSubscribe() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var actionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // いいね/低評価は公式と同じ連結ピル
                HStack(spacing: 0) {
                    Button {
                        Task { await toggleLike(1) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: likeState == 1
                                  ? "hand.thumbsup.fill" : "hand.thumbsup")
                            Text(current.likeCountText
                                 ?? current.likeCount.map { Format.compactCount($0) }
                                 ?? "いいね")
                                .font(.footnote.bold())
                        }
                        .foregroundColor(.white)
                        .padding(.leading, 14)
                        .padding(.trailing, 10)
                        .padding(.vertical, 8)
                    }
                    Rectangle()
                        .fill(Color(white: 0.35))
                        .frame(width: 1, height: 18)
                    Button {
                        Task { await toggleLike(2) }
                    } label: {
                        Image(systemName: likeState == 2
                              ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                }
                .background(YTColor.surface)
                .cornerRadius(18)

                if let url = URL(string: "https://www.youtube.com/watch?v=\(current.id)") {
                    ShareLink(item: url) {
                        pillLabel(icon: "arrowshape.turn.up.right", label: "共有")
                    }
                }
                Button {
                    Task { await saveWatchLater() }
                } label: {
                    pillLabel(icon: "bookmark", label: "保存")
                }
                Button {
                    alertMessage = "オフライン保存は未対応です。"
                } label: {
                    pillLabel(icon: "arrow.down.to.line", label: "オフライン")
                }
                Button {
                    alertMessage = "報告は未対応です。"
                } label: {
                    pillLabel(icon: "flag", label: "報告")
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 6)
    }

    private func pillLabel(icon: String, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(label).font(.footnote.bold())
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(YTColor.surface)
        .cornerRadius(18)
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if showDescription && !current.descriptionText.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(current.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                Text(metaLine)
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                Text(current.descriptionText)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(YTColor.surfaceDim)
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var commentsBlock: some View {
        if !comments.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("コメント")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                    if let count = current.commentCount {
                        Text(Format.compactCount(count))
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                        .foregroundColor(YTColor.secondaryText)
                }
                // 公式はプレビュー1件＋タップでシート
                CommentRowView(comment: comments[0], preview: true)
            }
            .padding(12)
            .background(YTColor.surfaceDim)
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { showCommentsSheet = true }
        }
    }

    @ViewBuilder
    private var upNextBlock: some View {
        if !upNext.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(upNext) { next in
                    VideoRowView(video: next)
                        .contentShape(Rectangle())
                        .onTapGesture { session.open(next) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
        }
    }

    // MARK: - 操作

    private func requireLogin() -> Bool {
        if Settings.isLoggedIn { return true }
        alertMessage = "この操作にはログインが必要です。マイページからログインしてください。"
        return false
    }

    private func toggleLike(_ target: Int) async {
        guard requireLogin(), !actionBusy else { return }
        actionBusy = true
        let newState = (likeState == target) ? 0 : target
        let action: InnerTubeData.RateAction =
            newState == 0 ? .remove : (newState == 1 ? .like : .dislike)
        if await api.rate(videoID: current.id, action: action) {
            likeState = newState
        } else {
            alertMessage = "操作に失敗しました。ログイン状態を確認してください。"
        }
        actionBusy = false
    }

    private func toggleSubscribe() async {
        guard requireLogin(), !actionBusy else { return }
        guard !current.channelID.isEmpty else { return }
        actionBusy = true
        let target = !isSubscribed
        if await api.setSubscribed(channelID: current.channelID, subscribed: target) {
            isSubscribed = target
        } else {
            alertMessage = "操作に失敗しました。ログイン状態を確認してください。"
        }
        actionBusy = false
    }

    private func saveWatchLater() async {
        guard requireLogin(), !actionBusy else { return }
        actionBusy = true
        if await api.saveToWatchLater(videoID: current.id) {
            alertMessage = "「後で見る」に保存しました。"
        } else {
            alertMessage = "保存に失敗しました。"
        }
        actionBusy = false
    }

    // MARK: - 読み込み

    private func loadDetails() async {
        guard let page = try? await api.watch(videoID: video.id) else { return }
        if let fetched = page.video {
            var merged = fetched
            if merged.thumbnailURL == nil { merged.thumbnailURL = video.thumbnailURL }
            if merged.channelAvatarURL == nil { merged.channelAvatarURL = video.channelAvatarURL }
            if merged.channelID.isEmpty { merged.channelID = video.channelID }
            if merged.channelTitle.isEmpty { merged.channelTitle = video.channelTitle }
            if merged.title.isEmpty { merged.title = video.title }
            detail = merged
            // ミニプレーヤーの表示も最新化
            if session.currentVideo?.id == video.id {
                session.currentVideo = merged
            }
        }
        if let fetchedChannel = page.channel {
            channel = fetchedChannel
        }
        upNext = page.upNext
        // チャプター（概要欄タイムスタンプ）
        let description = page.video?.descriptionText ?? video.descriptionText
        if session.player.currentVideoID == video.id {
            session.player.chapters = Chapter.parse(from: description)
        }
        isSubscribed = page.isSubscribed
        likeState = page.likeState
        commentsToken = page.commentsContinuation
        timedToken = page.commentsTimedContinuation
        if let token = page.commentsContinuation,
           let fetched = try? await api.comments(continuation: token) {
            comments = fetched
        }
        if danmakuOn {
            await danmaku.load(videoID: video.id,
                               timedToken: timedToken,
                               fallbackToken: commentsToken)
        }
    }
}

/// コメント1件の行
struct CommentRowView: View {
    let comment: CommentItem
    var preview: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(url: comment.authorAvatarURL, size: preview ? 24 : 32)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(comment.authorName)
                        .font(.caption.bold())
                        .foregroundColor(YTColor.secondaryText)
                        .lineLimit(1)
                    if let age = comment.publishedText ?? Format.relativeTime(comment.publishedAt) {
                        Text(age)
                            .font(.caption2)
                            .foregroundColor(YTColor.secondaryText)
                    }
                }
                Text(comment.text)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .lineLimit(preview ? 2 : nil)
                if !preview {
                    HStack(spacing: 18) {
                        Label(comment.likeCountText
                                  ?? comment.likeCount.map { Format.compactCount($0) }
                                  ?? "0",
                              systemImage: "hand.thumbsup")
                        Image(systemName: "hand.thumbsdown")
                        Image(systemName: "text.bubble")
                        if let replyText = comment.replyCountText {
                            Text(replyText)
                        } else if comment.replyCount > 0 {
                            Text("返信 \(comment.replyCount) 件")
                        }
                    }
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// コメントシート（公式の下から出るコメント欄）
struct CommentsSheetView: View {
    let comments: [CommentItem]
    var countText: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("コメント")
                    .font(.headline)
                    .foregroundColor(.white)
                if let countText {
                    Text(countText)
                        .font(.subheadline)
                        .foregroundColor(YTColor.secondaryText)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().background(YTColor.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(comments) { comment in
                        CommentRowView(comment: comment)
                    }
                }
                .padding(16)
            }
        }
        .background(YTColor.background)
        .preferredColorScheme(.dark)
    }
}
