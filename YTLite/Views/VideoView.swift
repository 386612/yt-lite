import SwiftUI

/// 動画ページ：上部プレーヤー固定＋下スクロール（公式の構成）
struct VideoView: View {
    let video: VideoItem
    @Binding var path: [Route]

    @StateObject private var player = PlayerController()
    @State private var detail: VideoItem?
    @State private var channel: ChannelItem?
    @State private var comments: [CommentItem] = []
    @State private var upNext: [VideoItem] = []
    @State private var showDescription = false
    @State private var showAllComments = false

    private let api = InnerTubeData()
    private var current: VideoItem { detail ?? video }

    var body: some View {
        VStack(spacing: 0) {
            PlayerView(controller: player)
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
        .background(Color.black)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black, for: .navigationBar)
        .task {
            player.load(videoID: video.id)
            await loadDetails()
        }
        .onDisappear {
            player.stop()
        }
    }

    // MARK: - 各ブロック

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(current.title)
                .font(.headline)
                .foregroundColor(.white)
                .lineLimit(2)
            Text(metaLine)
                .font(.caption)
                .foregroundColor(.gray)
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
                path.append(.channel(current.channelID))
            } label: {
                HStack(spacing: 10) {
                    AsyncImage(url: channel?.avatarURL ?? current.channelAvatarURL) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().aspectRatio(contentMode: .fill)
                        default:
                            Circle().fill(Color(white: 0.25))
                        }
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 1) {
                        Text(current.channelTitle)
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if let subs = channel?.subscriberText ?? Format.subscriberText(channel?.subscriberCount) {
                            Text(subs)
                                .font(.caption2)
                                .foregroundColor(.gray)
                        }
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            // 登録操作は未実装。今は見た目のみ。
            Text("チャンネル登録")
                .font(.footnote.bold())
                .foregroundColor(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.white)
                .cornerRadius(18)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var actionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                actionPill(icon: "hand.thumbsup",
                           label: current.likeCountText
                               ?? current.likeCount.map { Format.compactCount($0) }
                               ?? "いいね")
                actionPill(icon: "hand.thumbsdown", label: nil)
                actionPill(icon: "arrowshape.turn.up.right", label: "共有")
                actionPill(icon: "arrow.down.to.line", label: "オフライン")
                actionPill(icon: "bookmark", label: "保存")
                actionPill(icon: "flag", label: "報告")
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 6)
    }

    private func actionPill(icon: String, label: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            if let label {
                Text(label).font(.footnote.bold())
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(white: 0.16))
        .cornerRadius(18)
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if !current.descriptionText.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(current.descriptionText)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .lineLimit(showDescription ? nil : 2)
                Text(showDescription ? "閉じる" : "…続きを読む")
                    .font(.footnote.bold())
                    .foregroundColor(.white)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(white: 0.12))
            .cornerRadius(12)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation { showDescription.toggle() }
            }
        }
    }

    @ViewBuilder
    private var commentsBlock: some View {
        if !comments.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("コメント")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                    if let count = current.commentCount {
                        Text(Format.compactCount(count))
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                }

                ForEach(showAllComments ? comments : Array(comments.prefix(3))) { comment in
                    commentRow(comment)
                }

                if comments.count > 3 {
                    Button(showAllComments ? "コメントを閉じる" : "コメントをすべて表示") {
                        withAnimation { showAllComments.toggle() }
                    }
                    .font(.footnote.bold())
                    .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private func commentRow(_ comment: CommentItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AsyncImage(url: comment.authorAvatarURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Circle().fill(Color(white: 0.25))
                }
            }
            .frame(width: 32, height: 32)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(comment.authorName)
                        .font(.caption.bold())
                        .foregroundColor(.gray)
                        .lineLimit(1)
                    if let age = comment.publishedText ?? Format.relativeTime(comment.publishedAt) {
                        Text(age)
                            .font(.caption2)
                            .foregroundColor(.gray)
                    }
                }
                Text(comment.text)
                    .font(.footnote)
                    .foregroundColor(.white)
                HStack(spacing: 16) {
                    Label(comment.likeCountText
                              ?? comment.likeCount.map { Format.compactCount($0) }
                              ?? "0",
                          systemImage: "hand.thumbsup")
                    Image(systemName: "hand.thumbsdown")
                    if let replyText = comment.replyCountText {
                        Text(replyText)
                    } else if comment.replyCount > 0 {
                        Text("返信 \(comment.replyCount) 件")
                    }
                }
                .font(.caption2)
                .foregroundColor(.gray)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var upNextBlock: some View {
        if !upNext.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("次の動画")
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                ForEach(upNext) { next in
                    VideoRowView(video: next)
                        .contentShape(Rectangle())
                        .onTapGesture { path.append(.video(next)) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    // MARK: - 読み込み

    private func loadDetails() async {
        // next 1回で詳細・チャンネル・関連・コメント用トークンを取得
        guard let page = try? await api.watch(videoID: video.id) else { return }
        if let fetched = page.video {
            // 一覧側で持っていたサムネイル等は保持する
            var merged = fetched
            if merged.thumbnailURL == nil { merged.thumbnailURL = video.thumbnailURL }
            if merged.channelAvatarURL == nil { merged.channelAvatarURL = video.channelAvatarURL }
            if merged.channelID.isEmpty { merged.channelID = video.channelID }
            if merged.channelTitle.isEmpty { merged.channelTitle = video.channelTitle }
            if merged.title.isEmpty { merged.title = video.title }
            detail = merged
        }
        if let fetchedChannel = page.channel {
            channel = fetchedChannel
        }
        upNext = page.upNext
        if let token = page.commentsContinuation,
           let fetched = try? await api.comments(continuation: token) {
            comments = fetched
        }
    }
}
