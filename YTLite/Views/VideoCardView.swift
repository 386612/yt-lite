import SwiftUI

/// 公式アプリの動画カード（サムネイル16:9＋下に情報行）
struct VideoCardView: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    var onChannelTap: ((String) -> Void)? = nil
    @ObservedObject private var avatarStore = AvatarStore.shared
    @ObservedObject private var dearrow = DeArrowStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            thumbnail
            infoRow
        }
        .onAppear { dearrow.request(video.id) }
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle()
                .fill(YTColor.placeholder)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    CachedImage(url: dearrow.thumbnailURL(for: video.id)
                                ?? video.thumbnailURL)
                }
                .clipped()
                .background(ThumbnailFrameReporter(videoID: video.id))

            if video.isLive {
                Text("ライブ")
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
    }

    private var infoRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                let resolved = avatarStore.resolvedChannelID(
                    videoID: video.id, channelID: video.channelID)
                // 不正なIDで遷移すると400になるため、有効な場合のみ
                if ITParse.isValidChannelID(resolved) {
                    onChannelTap?(resolved)
                }
            } label: {
                AvatarView(
                    url: video.channelAvatarURL
                        ?? avatarStore.avatarURL(
                            for: avatarStore.resolvedChannelID(
                                videoID: video.id, channelID: video.channelID)),
                    size: 36,
                    initial: video.channelTitle
                )
                .onAppear {
                    if video.channelAvatarURL == nil {
                        avatarStore.request(videoID: video.id,
                                            channelID: video.channelID)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(onChannelTap == nil)

            VStack(alignment: .leading, spacing: 2) {
                Text(dearrow.title(for: video.id) ?? video.title)
                    .font(.subheadline)
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(metaLine)
                    .font(.caption)
                    .foregroundColor(YTColor.secondaryText)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)

            Menu {
                Button {
                    Task { _ = await InnerTubeData().saveToWatchLater(videoID: video.id) }
                } label: {
                    Label("後で見るに保存", systemImage: "clock")
                }
                if let url = URL(string: "https://www.youtube.com/watch?v=\(video.id)") {
                    ShareLink(item: url) {
                        Label("共有", systemImage: "arrowshape.turn.up.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .foregroundColor(YTColor.primaryText)
                    .font(.footnote)
                    .padding(.top, 4)
                    .padding(.leading, 8)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var metaLine: String {
        var parts = [video.channelTitle]
        if let views = Format.viewCountDisplay(text: video.viewCountText, value: video.viewCount) { parts.append(views) }
        if let age = Format.normalizePublishedText(video.publishedText) ?? Format.relativeTime(video.publishedAt) { parts.append(age) }
        return parts.joined(separator: " • ")
    }
}

/// 一覧の横型カード（検索結果・関連動画用）
struct VideoRowView: View {
    let video: VideoItem
    @EnvironmentObject private var session: PlaybackSession
    @ObservedObject private var dearrow = DeArrowStore.shared

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Rectangle().fill(YTColor.placeholder)
                    .overlay {
                        CachedImage(url: dearrow.thumbnailURL(for: video.id)
                                    ?? video.thumbnailURL)
                    }
                    .frame(width: 160, height: 90)
                .clipped()
                .cornerRadius(8)
                .background(ThumbnailFrameReporter(videoID: video.id))

                if video.isLive {
                    Text("ライブ")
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

            VStack(alignment: .leading, spacing: 3) {
                Text(dearrow.title(for: video.id) ?? video.title)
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
        .onAppear { dearrow.request(video.id) }
    }

    private var metaLine: String {
        var parts = [video.channelTitle]
        if let views = Format.viewCountDisplay(text: video.viewCountText, value: video.viewCount) { parts.append(views) }
        if let age = Format.normalizePublishedText(video.publishedText) ?? Format.relativeTime(video.publishedAt) { parts.append(age) }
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
