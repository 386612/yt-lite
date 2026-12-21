import SwiftUI
import UIKit

/// チャンネルページ：バナー＋アイコン＋名前＋登録者数＋タブ（ホーム/動画/ショート/ライブ/再生リスト）
struct ChannelView: View {
    let channelID: String
    @Binding var path: [Route]
    @EnvironmentObject private var session: PlaybackSession
    @Environment(\.ytCustomTabBarBottomInset)
    private var tabBarBottomInset

    @State private var channel: ChannelItem?
    @State private var selectedTab: ChannelTab = .videos
    @State private var videos: [VideoItem] = []
    @State private var playlists: [PlaylistItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var isSubscribed = false
    /// ユーザーが登録ボタンを操作したら、後から届く状態照合で上書きしない
    @State private var subscribeTouched = false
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
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(YTColor.background)
        // 戻るボタンは自前でバナー上に置く。ホーム等から開いた時は
        // システムの戻るボタンになり、iOS 26では既存デザインでも
        // Liquid Glassのまま戻らず、スライドで閉じる（インタラクティブ
        // pop）時にガラスのモーフィングでボタンがガタついていた。
        // 自前ボタンなら既存デザインでは半透明黒円になり、ページと
        // 一緒に滑らかにスライドする。動画ページ側の自前スタック
        // （RoutePage）でも同じボタンが1つだけ出るよう、ここに集約する
        .overlay(alignment: .topLeading) {
            GeometryReader { geo in
                backButton
                    // 他ページの戻るボタン（RoutePage）と中心位置を
                    // 揃える。円は36ptで、中心が左から28pt・
                    // セーフエリア上端から22pt（ナビバー中央）に来る
                    .padding(.leading, 10)
                    // ScrollViewはセーフエリア上端まで広がるため、
                    // その分を足してダイナミックアイランドを避ける。
                    // 自前スタック側ではセーフエリア内なので0になる
                    .padding(.top, geo.safeAreaInsets.top + 4)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        // 戻るボタンを隠すとスライドで閉じるジェスチャーも
        // 無効化されるため、UIKit側で再度有効にする
        .background(InteractivePopEnabler())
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

    /// バナー上の丸い戻るボタン（公式方式）。
    /// ytGlassCircleはデザイン設定に従うため、既存デザインでは
    /// 半透明黒円、Liquid Glass時のみガラスになる。
    /// interactiveの押下モーフィングはスライド中に触れると
    /// ガタつきの元になるため付けない。
    /// 円の大きさは他ページの戻るボタンと同じ36pt。以前は
    /// 32pt枠＋全周12pt余白で56ptの大きな円になり、古く
    /// 見えるうえ中心も下にずれていた
    private var backButton: some View {
        Button {
            if !path.isEmpty { path.removeLast() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 16, weight: .semibold))
                // シェブロンは字形の重心が右寄りのため、
                // 円の中心に合って見えるよう少し左へ寄せる
                .offset(x: -1)
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .ytGlassCircle(interactive: false)
    }

    private func header(_ channel: ChannelItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // バナー（AsyncImageのfillは画像の実寸で横に広がり、
            // ページ全体が画面幅を超えて左右が切れるため固定枠＋オーバーレイ）
            Rectangle()
                .fill(YTColor.placeholder)
                .frame(height: 90)
                .frame(maxWidth: .infinity)
                .overlay {
                    CachedImage(url: channel.bannerURL)
                }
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
                        if let subs = Format.normalizeCountText(channel.subscriberText) {
                            Text(subs)
                        }
                        if let countText = channel.videoCountText {
                            Text("• \(countText)")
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
            // 当たり判定は文字の大きさだけだと押しにくく、真下の
            // 動画を押してしまうため、見た目の間隔は保ったまま
            // 上下左右へ広げる（左右8ptずつ＋間隔6ptで従来の22pt）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ChannelTab.allCases, id: \.self) { tab in
                        Button {
                            guard tab != selectedTab else { return }
                            selectedTab = tab
                            Task { await load(tab: tab) }
                        } label: {
                            Text(verbatim: L(tab.rawValue))
                                .font(.subheadline.bold())
                                .foregroundColor(tab == selectedTab
                                                 ? YTColor.primaryText
                                                 : YTColor.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.top, 12)
                                .padding(.bottom, 8)
                                .contentShape(Rectangle())
                                .overlay(alignment: .bottom) {
                                    if tab == selectedTab {
                                        Rectangle().fill(YTColor.primaryText)
                                            .frame(height: 2)
                                            .padding(.horizontal, 8)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
            }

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
                emptyText(L("再生リストがありません"))
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(playlists) { playlist in
                        PlaylistRowView(playlist: playlist)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                path.append(.playlist(id: playlist.id,
                                                      title: playlist.title,
                                                      removable: false))
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 12 + tabBarBottomInset)
            }
        } else if selectedTab == .shorts {
            if videos.isEmpty {
                emptyText(L("ショートがありません"))
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4),
                                         count: 3),
                          spacing: 4) {
                    ForEach(videos) { short in
                        ZStack(alignment: .bottomLeading) {
                            Rectangle()
                                .fill(YTColor.placeholder)
                                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                                .overlay {
                                    CachedImage(url: short.thumbnailURL, maxPixelSize: 640)
                                }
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
                .padding(.top, 12)
                .padding(.bottom, 8 + tabBarBottomInset)
            }
        } else {
            if videos.isEmpty {
                emptyText(L("動画がありません"))
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(videos) { video in
                        VideoCardView(video: video,
                                      onVideoTap: { session.open(video) })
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
                // タブ直下に動画が張り付くと誤タップするため少し空ける
                .padding(.top, 12)
                .padding(.bottom, 16 + tabBarBottomInset)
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
            alertMessage = L("この操作にはログインが必要です。マイページからログインしてください。")
            return
        }
        guard !actionBusy else { return }
        actionBusy = true
        subscribeTouched = true
        let target = !isSubscribed
        if await api.setSubscribed(channelID: channelID, subscribed: target) {
            isSubscribed = target
        } else {
            alertMessage = L("操作に失敗しました。ログイン状態を確認してください。")
        }
        actionBusy = false
    }

    private func load(tab: ChannelTab) async {
        // 不正なIDでbrowseすると400になるため、ここで止める
        guard ITParse.isValidChannelID(channelID) else {
            isLoading = false
            errorMessage = L("チャンネル情報を取得できませんでした。")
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
            let isInitial = channel == nil
            if let fetched = page.channel {
                channel = fetched
            }
            // 登録状態は初回取得時だけ反映する（タブ切替の再取得で
            // 操作直後の表示を古い応答に戻さないため）
            if isInitial, !subscribeTouched {
                if let state = page.isSubscribed {
                    isSubscribed = state
                }
                if Settings.isLoggedIn, page.isSubscribed != true {
                    // ページ応答の登録状態は、取得経路（Cookie/OAuth）や
                    // 応答形状によって登録済みでも false になることがある。
                    // 登録チャンネル一覧に含まれていれば登録済みとして
                    // 上書きする。逆に一覧で見つからなくても、一覧側が
                    // 途中で切れている可能性があるため、ページ応答の
                    // true は覆さない。ページ応答が不明な場合だけ
                    // 一覧の有無をそのまま使う。表示は待たせない
                    Task {
                        if let state = await api.subscriptionState(
                            channelID: channelID),
                           !subscribeTouched,
                           state || page.isSubscribed == nil {
                            isSubscribed = state
                        }
                    }
                }
            }
            videos = page.videos
            playlists = page.playlists
            continuation = page.continuation
            if channel == nil {
                errorMessage = L("チャンネル情報を取得できませんでした。")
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
