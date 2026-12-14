import SwiftUI

/// チャンネルページ：バナー＋アイコン＋名前＋登録者数＋アップロード一覧
struct ChannelView: View {
    let channelID: String
    @Binding var path: [Route]

    @State private var channel: ChannelItem?
    @State private var uploads: [VideoItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    private let api = InnerTubeData()
    @State private var continuation: String?
    @State private var isLoadingMore = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let channel {
                    header(channel)
                    uploadsList
                } else if isLoading {
                    ProgressView().tint(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load() }
                    }
                    .padding(.top, 80)
                }
            }
        }
        .background(Color.black)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black, for: .navigationBar)
        .task { await load() }
    }

    private func header(_ channel: ChannelItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // バナー
            AsyncImage(url: channel.bannerURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Rectangle().fill(Color(white: 0.15))
                }
            }
            .frame(height: 90)
            .frame(maxWidth: .infinity)
            .clipped()

            HStack(alignment: .top, spacing: 14) {
                AsyncImage(url: channel.avatarURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fill)
                    default:
                        Circle().fill(Color(white: 0.25))
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.title)
                        .font(.title3.bold())
                        .foregroundColor(.white)
                        .lineLimit(2)
                    if let handle = channel.customURL {
                        Text(handle.hasPrefix("@") ? handle : "@" + handle)
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    HStack(spacing: 6) {
                        if let subs = channel.subscriberText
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
                    .foregroundColor(.gray)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)

            if !channel.descriptionText.isEmpty {
                Text(channel.descriptionText)
                    .font(.footnote)
                    .foregroundColor(.gray)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            // 登録操作は未実装。今は見た目のみ。
            Text("チャンネル登録")
                .font(.subheadline.bold())
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.white)
                .cornerRadius(20)
                .padding(.horizontal, 12)

            // タブ見出し（公式の ホーム/動画/ショート/ライブ/再生リスト のうち動画のみ実装）
            HStack(spacing: 20) {
                Text("ホーム").foregroundColor(.gray)
                Text("動画").foregroundColor(.white)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color.white).frame(height: 2).offset(y: 6)
                    }
                Text("ショート").foregroundColor(.gray)
                Text("ライブ").foregroundColor(.gray)
                Text("再生リスト").foregroundColor(.gray)
            }
            .font(.subheadline.bold())
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 12)

            Divider().background(Color(white: 0.2))
        }
    }

    private var uploadsList: some View {
        LazyVStack(spacing: 6) {
            ForEach(uploads) { video in
                VideoCardView(video: video)
                    .contentShape(Rectangle())
                    .onTapGesture { path.append(.video(video)) }
                    .onAppear {
                        if video.id == uploads.last?.id {
                            Task { await loadMore() }
                        }
                    }
            }
            if isLoadingMore {
                ProgressView().tint(.white).padding(.vertical, 12)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 16)
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        continuation = nil
        do {
            let page = try await api.channel(id: channelID)
            channel = page.channel
            uploads = page.videos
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
        if let page = try? await api.channel(id: channelID, continuation: token) {
            let known = Set(uploads.map(\.id))
            uploads += page.videos.filter { !known.contains($0.id) }
            continuation = page.continuation
        } else {
            continuation = nil
        }
        isLoadingMore = false
    }
}
