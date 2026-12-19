import SwiftUI

/// 公式アプリの動画カード（サムネイル16:9＋下に情報行）
struct VideoCardView: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    @AppStorage(Settings.feedDensityKey) private var feedDensity = "standard"
    @AppStorage(Settings.showViewCountKey) private var showViewCount = true
    @AppStorage(Settings.showPublishedDateKey) private var showPublishedDate = true
    private var compact: Bool { feedDensity == "compact" }
    var onVideoTap: (() -> Void)? = nil
    var onChannelTap: ((String) -> Void)? = nil
    // ストア全体を購読すると1件届くたび全カードが再描画されるため、
    // 自分の分だけを個別に待って @State に持つ
    @State private var dearrowTitle: String?
    @State private var dearrowThumbnail: URL?
    @State private var resolvedChannelID: String
    @State private var avatarURL: URL?
    @State private var showSaveSheet = false

    init(video: VideoItem, onVideoTap: (() -> Void)? = nil,
         onChannelTap: ((String) -> Void)? = nil) {
        self.video = video
        self.onVideoTap = onVideoTap
        self.onChannelTap = onChannelTap
        _dearrowTitle = State(initialValue: DeArrowStore.shared.title(for: video.id))
        _dearrowThumbnail = State(
            initialValue: DeArrowStore.shared.thumbnailURL(for: video.id))
        let resolved = AvatarStore.shared.resolvedChannelID(
            videoID: video.id, channelID: video.channelID)
        _resolvedChannelID = State(initialValue: resolved)
        _avatarURL = State(initialValue: video.channelAvatarURL
                           ?? AvatarStore.shared.avatarURL(for: resolved))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // カード全体へ onTapGesture を付けると中の「…」メニューが
            // 反応しなくなるため、開く操作はサムネイルと情報行の
            // ボタンに分け、メニューはその外に置く
            Button {
                onVideoTap?()
            } label: {
                thumbnail
            }
            .buttonStyle(.plain)
            infoRow
        }
        .sheet(isPresented: $showSaveSheet) {
            SaveToPlaylistSheet(video: video)
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .task(id: video.id) {
            async let dearrowEntry = DeArrowStore.shared.entry(for: video.id)
            // アバターもIDも揃っているカードは解決取得をしない
            if avatarURL == nil || !ITParse.isValidChannelID(resolvedChannelID),
               let channel = await AvatarStore.shared.resolveChannel(
                   videoID: video.id, channelID: video.channelID) {
                resolvedChannelID = channel.channelID
                if avatarURL == nil { avatarURL = channel.avatarURL }
            }
            if await dearrowEntry != nil {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
                dearrowThumbnail = DeArrowStore.shared.thumbnailURL(for: video.id)
            }
        }
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle()
                .fill(YTColor.placeholder)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    CachedImage(url: dearrowThumbnail ?? video.thumbnailURL)
                }
                .clipped()
                .background(ThumbnailFrameReporter(videoID: video.id))

            if video.isLive {
                Text(verbatim: L("ライブ"))
                    .font(.caption2.bold())
                    .foregroundColor(YTColor.primaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red)
                    .cornerRadius(4)
                    .padding(6)
            } else if let duration = video.durationText ?? Format.duration(video.durationSeconds) {
                Text(duration)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(YTColor.primaryText)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.8))
                    .cornerRadius(4)
                    .padding(6)
            }
        }
        // 16:9でないサムネイル（sddefault/hqdefaultの4:3等）は
        // fill表示で画像の実フレームが枠より縦に大きくなり、
        // clipped()で見た目は切れても当たり判定が上下の黒い
        // 余白へはみ出していた。判定を表示枠（16:9）に一致させる
        .clipped()
        .contentShape(Rectangle())
    }

    private var infoRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                // 不正なIDで遷移すると400になるため、有効な場合のみ
                if ITParse.isValidChannelID(resolvedChannelID) {
                    onChannelTap?(resolvedChannelID)
                }
            } label: {
                AvatarView(
                    url: avatarURL,
                    size: compact ? 28 : 36,
                    initial: video.channelTitle,
                    isLive: video.isLive
                )
            }
            .buttonStyle(.plain)
            .disabled(onChannelTap == nil)

            Button {
                onVideoTap?()
            } label: {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dearrowTitle ?? video.title)
                            .font(.subheadline)
                            .foregroundColor(YTColor.primaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(metaLine)
                            .font(.caption)
                            .foregroundColor(YTColor.secondaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    Task { _ = await InnerTubeData().saveToWatchLater(videoID: video.id) }
                } label: {
                    Label(L("後で見るに保存"), systemImage: "clock")
                }
                Button {
                    showSaveSheet = true
                } label: {
                    Label(L("再生リストに保存"),
                          systemImage: "list.bullet.rectangle")
                }
                if let url = URL(string: "https://www.youtube.com/watch?v=\(video.id)") {
                    ShareLink(item: url) {
                        Label(L("共有"), systemImage: "arrowshape.turn.up.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .frame(width: 36, height: 36, alignment: .top)
                    .padding(.top, 4)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 6 : 10)
    }

    private var metaLine: String {
        var parts = [video.channelTitle]
        if showViewCount,
           let views = Format.viewCountDisplay(text: video.viewCountText, value: video.viewCount) { parts.append(views) }
        if showPublishedDate,
           let age = Format.normalizePublishedText(video.publishedText) ?? Format.relativeTime(video.publishedAt) { parts.append(age) }
        return parts.joined(separator: " • ")
    }
}

/// 一覧の横型カード（検索結果・関連動画用）
struct VideoRowView: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    @AppStorage(Settings.showViewCountKey) private var showViewCount = true
    @AppStorage(Settings.showPublishedDateKey) private var showPublishedDate = true
    @State private var dearrowTitle: String?
    @State private var dearrowThumbnail: URL?

    init(video: VideoItem) {
        self.video = video
        _dearrowTitle = State(initialValue: DeArrowStore.shared.title(for: video.id))
        _dearrowThumbnail = State(
            initialValue: DeArrowStore.shared.thumbnailURL(for: video.id))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Rectangle().fill(YTColor.placeholder)
                    .overlay {
                        CachedImage(url: dearrowThumbnail ?? video.thumbnailURL,
                                        maxPixelSize: 480)
                    }
                    .frame(width: 160, height: 90)
                .clipped()
                .cornerRadius(8)
                .background(ThumbnailFrameReporter(videoID: video.id))

                if video.isLive {
                    Text(verbatim: L("ライブ"))
                        .font(.caption2.bold())
                        .foregroundColor(YTColor.primaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.red)
                        .cornerRadius(4)
                        .padding(4)
                } else if let duration = video.durationText ?? Format.duration(video.durationSeconds) {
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
            // 大カードと同じく、fillではみ出した画像の当たり判定を
            // 表示枠（160x90）に一致させる
            .clipped()
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 3) {
                Text(dearrowTitle ?? video.title)
                    .font(.footnote)
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Text(metaLine)
                    .font(.caption2)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .task(id: video.id) {
            if await DeArrowStore.shared.entry(for: video.id) != nil {
                dearrowTitle = DeArrowStore.shared.title(for: video.id)
                dearrowThumbnail = DeArrowStore.shared.thumbnailURL(for: video.id)
            }
        }
    }

    private var metaLine: String {
        var parts = [video.channelTitle]
        if showViewCount,
           let views = Format.viewCountDisplay(text: video.viewCountText, value: video.viewCount) { parts.append(views) }
        if showPublishedDate,
           let age = Format.normalizePublishedText(video.publishedText) ?? Format.relativeTime(video.publishedAt) { parts.append(age) }
        return parts.joined(separator: " • ")
    }
}


/// サムネイルの画面上の位置をセッションへ記録する。
/// タップ時にその位置から動画ページのプレーヤーへ拡大するため。
struct ThumbnailFrameReporter: View {
    let videoID: String
    @EnvironmentObject private var session: PlaybackSession

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { session.thumbnailFrames[videoID] = geo.frame(in: .global) }
                .onChange(of: geo.frame(in: .global)) { _, frame in
                    session.thumbnailFrames[videoID] = frame
                }
        }
    }
}
